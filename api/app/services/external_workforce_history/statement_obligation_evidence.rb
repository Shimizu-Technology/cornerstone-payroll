# frozen_string_literal: true

module ExternalWorkforceHistory
  # Read-only retrieval of converted historical statements, batches, receipts,
  # exclusions, late corrections, and open payroll obligations (p3.14, #887).
  # Every payload explicitly carries payment_authority: false and original +
  # recomputed checksums with reconciliation disposition.
  class StatementObligationEvidence
    PER_PAGE = 50

    def index(company:, filters: {})
      stmt_scope = ExternalWorkforceStatementRecord.where(company_id: company.id)
      obl_scope = ExternalWorkforcePayrollObligation.where(company_id: company.id)

      if (snapshot_id = parse_positive_id(filters[:snapshot_id]))
        stmt_scope = stmt_scope.where(external_workforce_snapshot_id: snapshot_id)
        obl_scope = obl_scope.where(external_workforce_snapshot_id: snapshot_id)
      end

      if (employee_id = parse_positive_id(filters[:employee_id]))
        stmt_scope = stmt_scope.where(employee_id: employee_id)
        obl_scope = obl_scope.where(employee_id: employee_id)
      end

      if (pay_period_id = parse_positive_id(filters[:pay_period_id]))
        stmt_scope = stmt_scope.where(pay_period_id: pay_period_id)
        obl_scope = obl_scope.where("pay_period_id = :pp OR target_pay_period_id = :pp", pp: pay_period_id)
      end

      if filters[:record_kind].present?
        kind = filters[:record_kind].to_s
        unless kind.in?(ExternalWorkforceStatementRecord::RECORD_KINDS)
          raise Error.new("record_kind_invalid", "Choose a valid statement evidence record kind.")
        end
        stmt_scope = stmt_scope.where(record_kind: kind)
      end

      if filters[:obligation_kind].present?
        kind = filters[:obligation_kind].to_s
        unless kind.in?(ExternalWorkforcePayrollObligation::OBLIGATION_KINDS)
          raise Error.new("obligation_kind_invalid", "Choose a valid payroll obligation kind.")
        end
        obl_scope = obl_scope.where(obligation_kind: kind)
      end

      if filters[:disposition].present?
        disp = filters[:disposition].to_s
        unless disp.in?(ExternalWorkforceStatementRecord::DISPOSITIONS)
          raise Error.new("disposition_invalid", "Choose a valid reconciliation disposition.")
        end
        stmt_scope = stmt_scope.where(disposition: disp)
        obl_scope = obl_scope.where(disposition: disp)
      end

      if filters[:checksum_status].present?
        cs = filters[:checksum_status].to_s
        unless cs.in?(ExternalWorkforceStatementRecord::CHECKSUM_STATUSES)
          raise Error.new("checksum_status_invalid", "Choose verified or mismatch for checksum_status.")
        end
        stmt_scope = stmt_scope.where(checksum_status: cs)
        obl_scope = obl_scope.where(checksum_status: cs)
      end

      if ActiveModel::Type::Boolean.new.cast(filters[:open_only])
        obl_scope = obl_scope.open_obligations
      end

      page = [ filters[:page].to_i, 1 ].max
      stmt_total = stmt_scope.count
      obl_total = obl_scope.count
      statement_rows = stmt_scope.order(:record_kind, :id).offset((page - 1) * PER_PAGE).limit(PER_PAGE).to_a
      obligation_rows = obl_scope.order(:obligation_kind, :id).offset((page - 1) * PER_PAGE).limit(PER_PAGE).to_a

      imports = ExternalWorkforceStatementImport
        .where(company_id: company.id)
        .order(created_at: :desc, id: :desc)
        .limit(25)
        .to_a

      {
        payment_authority: false,
        read_only_evidence: true,
        page: page,
        per_page: PER_PAGE,
        summary: {
          statement_records_total: stmt_total,
          obligations_total: obl_total,
          open_obligations_total: obl_scope.open_obligations.count,
          pending_review_obligations_total: obl_scope.pending_review_obligations.count,
          statement_records_by_kind: stmt_scope.group(:record_kind).count.sort.to_h,
          obligations_by_kind: obl_scope.group(:obligation_kind).count.sort.to_h,
          statement_records_by_disposition: stmt_scope.group(:disposition).count.sort.to_h,
          obligations_by_disposition: obl_scope.group(:disposition).count.sort.to_h,
          checksum_mismatch_total: stmt_scope.where(checksum_status: "mismatch").count +
            obl_scope.where(checksum_status: "mismatch").count
        },
        imports: imports.map { |imp| serialize_import(imp) },
        statement_records: statement_rows.map { |row| serialize_statement_record(row) },
        obligations: obligation_rows.map { |row| serialize_obligation(row) }
      }
    end

    # Retrieve the original statement, batches, receipts, exclusions, late
    # corrections, and open obligations for one mapped employee-period.
    def employee_period_evidence(company:, employee_id:, pay_period_id: nil, period_start: nil, period_end: nil)
      emp_id = parse_positive_id(employee_id)
      employee = emp_id && Employee.where(company_id: company.id).select(:id, :first_name, :middle_name, :last_name, :status).find_by(id: emp_id)
      raise Error.new("employee_not_found", "Employee not found in this company.", status: :not_found) unless employee

      pay_period = nil
      if pay_period_id.present?
        pp_id = parse_positive_id(pay_period_id)
        pay_period = pp_id && PayPeriod.where(company_id: company.id).select(:id, :start_date, :end_date, :pay_date, :status).find_by(id: pp_id)
        raise Error.new("pay_period_not_found", "Pay period not found in this company.", status: :not_found) unless pay_period
      end

      start_d = parse_date_param(period_start, :period_start) || pay_period&.start_date
      end_d = parse_date_param(period_end, :period_end) || pay_period&.end_date
      if start_d.present? ^ end_d.present?
        raise Error.new("period_invalid", "Provide both period_start and period_end when filtering by date range.")
      end
      if start_d && end_d && end_d < start_d
        raise Error.new("period_invalid", "period_end must be on or after period_start.")
      end

      mapping = ExternalWorkforceIdentityMapping.find_by(
        company_id: company.id,
        employee_id: employee.id,
        disposition: "matched"
      )

      employee_records = ExternalWorkforceStatementRecord
        .where(company_id: company.id)
        .for_employee_period(
          employee_id: employee.id,
          pay_period_id: pay_period&.id,
          period_start: start_d,
          period_end: end_d
        )
        .order(:record_kind, :id)
        .to_a

      # Include parent company-level finalized batch and batch-receipt records
      # linked to the same pay period or batch public IDs referenced by the employee.
      # Require source_worker_id: nil and company-level record types so coworkers'
      # unmapped worker-specific lines can never bleed into another employee's period.
      batch_public_ids = employee_records.filter_map(&:source_batch_public_id).uniq
      shared_scope = ExternalWorkforceStatementRecord
        .where(
          company_id: company.id,
          employee_id: nil,
          source_worker_id: nil,
          record_kind: %w[payroll_batch payroll_receipt late_correction],
          source_record_type: %w[
            payroll_batch
            payroll_batch_processing_event
            payroll_settlement_reconciliation
            payroll_late_hours_retirement
          ]
        )
      shared_records = if pay_period
        if batch_public_ids.any?
          shared_scope.where("pay_period_id = :pp OR source_batch_public_id IN (:batches)", pp: pay_period.id, batches: batch_public_ids)
        else
          shared_scope.where(pay_period_id: pay_period.id)
        end.order(:record_kind, :id).to_a
      elsif batch_public_ids.any?
        shared_scope.where(source_batch_public_id: batch_public_ids).order(:record_kind, :id).to_a
      elsif start_d && end_d
        shared_scope.where("work_period_start <= ? AND work_period_end >= ?", end_d, start_d).order(:record_kind, :id).to_a
      else
        []
      end

      all_statement_records = (employee_records + shared_records).uniq(&:id)
      grouped = all_statement_records.group_by(&:record_kind)

      obligations = ExternalWorkforcePayrollObligation
        .where(company_id: company.id)
        .for_employee_period(
          employee_id: employee.id,
          pay_period_id: pay_period&.id,
          period_start: start_d,
          period_end: end_d
        )
        .order(:obligation_kind, :id)
        .to_a

      open_obligations = obligations.select(&:open_obligation?)
      pending_review_obligations = obligations.select(&:pending_review_obligation?)
      closed_obligations = obligations.select(&:closed_obligation?)
      all_rows = all_statement_records + obligations

      {
        payment_authority: false,
        read_only_evidence: true,
        employee: {
          id: employee.id,
          name: employee.full_name,
          status: employee.status
        },
        pay_period: pay_period && {
          id: pay_period.id,
          start_date: pay_period.start_date.iso8601,
          end_date: pay_period.end_date.iso8601,
          pay_date: pay_period.pay_date.iso8601,
          status: pay_period.status
        },
        filter_period: {
          start_date: start_d&.iso8601,
          end_date: end_d&.iso8601
        },
        identity_mapping: mapping && {
          id: mapping.id,
          source_system: mapping.source_system,
          source_worker_id: mapping.source_worker_id,
          worker_status: mapping.worker_status,
          disposition: mapping.disposition
        },
        original_statements: grouped.fetch("original_statement", []).map { |r| serialize_statement_record(r) },
        batches: grouped.fetch("payroll_batch", []).map { |r| serialize_statement_record(r) },
        receipts: grouped.fetch("payroll_receipt", []).map { |r| serialize_statement_record(r) },
        exclusions: grouped.fetch("batch_exclusion", []).map { |r| serialize_statement_record(r) },
        late_corrections: grouped.fetch("late_correction", []).map { |r| serialize_statement_record(r) },
        open_obligations: open_obligations.map { |o| serialize_obligation(o) },
        pending_review_obligations: pending_review_obligations.map { |o| serialize_obligation(o) },
        closed_obligations: closed_obligations.map { |o| serialize_obligation(o) },
        reconciliation_summary: {
          total_records: all_rows.size,
          by_disposition: all_rows.group_by(&:disposition).transform_values(&:size).sort.to_h,
          checksum_verified: all_rows.count { |r| r.checksum_status == "verified" },
          checksum_mismatch: all_rows.count { |r| r.checksum_status == "mismatch" },
          open_obligation_count: open_obligations.size,
          pending_review_obligation_count: pending_review_obligations.size,
          closed_obligation_count: closed_obligations.size,
          payment_authority: false
        }
      }
    end

    private

    def serialize_import(imp)
      {
        id: imp.id,
        snapshot_id: imp.external_workforce_snapshot_id,
        source_system: imp.source_system,
        status: imp.status,
        payment_authority: imp.payment_authority,
        created_record_count: imp.created_record_count,
        preserved_record_count: imp.preserved_record_count,
        updated_record_count: imp.updated_record_count,
        checksum_verified_count: imp.checksum_verified_count,
        checksum_mismatch_count: imp.checksum_mismatch_count,
        record_counts: imp.record_counts,
        reconciliation_summary: imp.reconciliation_summary,
        started_at: imp.started_at.iso8601,
        completed_at: imp.completed_at.iso8601
      }
    end

    def serialize_statement_record(row)
      {
        id: row.id,
        snapshot_id: row.external_workforce_snapshot_id,
        snapshot_record_id: row.snapshot_record_id,
        source_system: row.source_system,
        record_kind: row.record_kind,
        source_record_type: row.source_record_type,
        source_record_id: row.source_record_id,
        raw_source_id: row.raw_source_id,
        source_worker_id: row.source_worker_id,
        employee_id: row.employee_id,
        pay_period_id: row.pay_period_id,
        work_period_start: row.work_period_start&.iso8601,
        work_period_end: row.work_period_end&.iso8601,
        pay_date: row.pay_date&.iso8601,
        source_batch_public_id: row.source_batch_public_id,
        artifact_reference: row.artifact_reference,
        original_checksum: row.original_checksum,
        source_embedded_checksum: row.source_embedded_checksum,
        recomputed_checksum: row.recomputed_checksum,
        checksum_status: row.checksum_status,
        disposition: row.disposition,
        reconciliation_status: row.reconciliation_status,
        disposition_reason: row.disposition_reason,
        summary_evidence: row.summary_evidence,
        payment_authority: row.payment_authority,
        read_only_evidence: row.read_only_evidence,
        reconciled_at: row.reconciled_at.iso8601
      }
    end

    def serialize_obligation(row)
      {
        id: row.id,
        snapshot_id: row.external_workforce_snapshot_id,
        snapshot_record_id: row.snapshot_record_id,
        source_system: row.source_system,
        obligation_kind: row.obligation_kind,
        obligation_status: row.obligation_status,
        open: row.open_obligation?,
        source_record_type: row.source_record_type,
        source_record_id: row.source_record_id,
        raw_source_id: row.raw_source_id,
        source_worker_id: row.source_worker_id,
        employee_id: row.employee_id,
        pay_period_id: row.pay_period_id,
        target_pay_period_id: row.target_pay_period_id,
        work_period_start: row.work_period_start&.iso8601,
        work_period_end: row.work_period_end&.iso8601,
        original_work_date: row.original_work_date&.iso8601,
        action_due_on: row.action_due_on&.iso8601,
        destination_kind: row.destination_kind,
        hours: row.hours&.to_s("F"),
        amount_cents: row.amount_cents,
        original_checksum: row.original_checksum,
        source_embedded_checksum: row.source_embedded_checksum,
        recomputed_checksum: row.recomputed_checksum,
        checksum_status: row.checksum_status,
        disposition: row.disposition,
        reconciliation_status: row.reconciliation_status,
        disposition_reason: row.disposition_reason,
        evidence_summary: row.evidence_summary,
        payment_authority: row.payment_authority,
        read_only_evidence: row.read_only_evidence,
        reconciled_at: row.reconciled_at.iso8601
      }
    end

    def parse_positive_id(value)
      return nil if value.blank?

      text = value.to_s.strip
      raise Error.new("id_invalid", "Identifier must be a positive integer.") unless text.match?(/\A[1-9]\d{0,18}\z/)

      text.to_i
    end

    def parse_date_param(value, name)
      return nil if value.blank?

      text = value.to_s.strip
      raise Error.new("date_invalid", "#{name} must use YYYY-MM-DD.") unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(text)
    rescue Date::Error
      raise Error.new("date_invalid", "#{name} must be a valid calendar date.")
    end
  end
end
