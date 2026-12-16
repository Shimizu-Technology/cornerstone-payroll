# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Lets an authorized records owner find and open retained workforce
    # evidence once the prior timekeeping service is gone (p5.01, #897): by
    # worker, pay period or work dates, record type, snapshot or source ID.
    #
    # Retrieval returns the original checksummed record with a fresh checksum
    # comparison and its canonical bytes, and the evidence around it: the
    # source revisions of a time entry (or the entry a revision changed), the
    # worker it belongs to, the statements, receipts and obligations
    # converted from it, its conversion items and links, Payroll's own
    # acknowledgements of the same time entry with their payroll items and
    # pay periods, its audit trail, and the holds that cover it. A record
    # whose bytes no longer match its checksum is refused, not served.
    #
    # Every search and retrieval is checked against the records owner rule,
    # read inside the company's own tenant scope, and recorded in the audit
    # log as document access.
    class WorkforceEvidenceSearch
      PER_PAGE = 50
      MAX_LINKED = 200
      MAX_AUDIT = 50
      MAX_HOLDS = 50
      DATE_FORMAT = /\A\d{4}-\d{2}-\d{2}\z/
      # Where a record keeps its worker and its work date. Only these are
      # found by worker or by date; every type is found by type and ID.
      WORKER_RECORDS = {
        "worker" => [ "id", nil ],
        "time_entry" => %w[user_id work_date],
        "time_entry_revision" => %w[source_user_id source_work_date],
        "payroll_batch_entry" => %w[source_user_id work_date],
        "worker_pay_rate" => [ "user_id", nil ]
      }.freeze
      MAPPED = %w[matched former_worker_archive_only].freeze
      STATEMENT_DATE_FALLBACK = "((work_period_start IS NULL OR work_period_end IS NULL) AND pay_date BETWEEN :from AND :through)"
      OBLIGATION_DATE_FALLBACK = "(original_work_date BETWEEN :from AND :through)"

      Error = ExternalWorkforceHistory::Error

      attr_reader :company

      def initialize(company:)
        @company = company
      end

      def search(actor:, filters: {})
        WorkforceEvidenceOwner.require!(actor, company)
        in_company do
          criteria = criteria(filters.to_h.symbolize_keys)
          records = record_scope(criteria)
          total = records.count
          rows = page_of(records.order(:snapshot_id, :record_type, :id), criteria).to_a
          statements = converted_scope(ExternalWorkforceStatementRecord, criteria)
          obligations = converted_scope(ExternalWorkforcePayrollObligation, criteria)
          receipts = acknowledgement_scope(criteria)
          payload = {
            filters: criteria.except(:worker_ids, :page).transform_values { |value| value.is_a?(Date) ? value.iso8601 : value },
            page: criteria[:page],
            per_page: PER_PAGE,
            total_records: total,
            total_statements: statements.count,
            total_obligations: obligations.count,
            total_receipts: receipts.count,
            records: rows.map { |record| record_summary(record) },
            statements: page_of(statements, criteria).map { |row| statement_payload(row) },
            obligations: page_of(obligations, criteria).map { |row| obligation_payload(row) },
            receipts: page_of(receipts, criteria).map { |ack| acknowledgement_payload(ack) },
            payment_authority: false,
            read_only_evidence: true
          }
          audit!(actor, "external_workforce_history#evidence_searched", "Company", company.id,
            payload[:filters].merge(total_records: total))
          payload
        end
      end

      def retrieve(actor:, record_id:)
        WorkforceEvidenceOwner.require!(actor, company)
        in_company do
          record = ExternalWorkforceSnapshotRecord.find_by(id: record_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
          raise Error.new("record_not_found", "Source record not found.", status: :not_found) unless record

          problem = WorkforceEvidenceRestorer.new(company: company).record_problem(record)
          if problem
            audit!(actor, "external_workforce_history#evidence_retrieval_refused", "ExternalWorkforceSnapshotRecord", record.id,
              { record_type: record.record_type, source_id: record.source_id, snapshot_id: record.snapshot_id, problem: problem })
            raise Error.new("evidence_checksum_mismatch", "This record no longer matches its checksum, so it is not served.",
              status: :conflict, details: { problem: problem })
          end

          payload = retrieval_payload(record)
          audit!(actor, "external_workforce_history#evidence_retrieved", "ExternalWorkforceSnapshotRecord", record.id,
            { record_type: record.record_type, source_id: record.source_id, snapshot_id: record.snapshot_id, verified: true })
          payload
        end
      end

      private

      def in_company(&)
        TenantScope.with_company(company.id, &)
      end

      # Every list a search returns pages together, so no row repeats on the
      # next page.
      def page_of(scope, criteria)
        scope.offset((criteria[:page] - 1) * PER_PAGE).limit(PER_PAGE)
      end

      def positive_id(value)
        value.to_s[/\A[1-9]\d{0,18}\z/]&.to_i
      end

      # Normalizes and checks every filter before anything is read. A pay
      # period fills in work dates that weren't given.
      def criteria(filters)
        criteria = { page: [ filters[:page].to_i, 1 ].max }
        if filters[:record_type].present?
          raise Error.new("filter_invalid", "Choose a known record type.") unless
            ExternalWorkforceHistory::Contract::RECORD_TYPES.key?(filters[:record_type].to_s)

          criteria[:record_type] = filters[:record_type].to_s
        end
        criteria[:source_id] = filters[:source_id].to_s.strip if filters[:source_id].present?
        if filters[:snapshot_id].present?
          snapshot = ExternalWorkforceSnapshot.find_by(id: positive_id(filters[:snapshot_id]), company_id: company.id)
          raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot

          criteria[:snapshot_id] = snapshot.id
        end
        if filters[:employee_id].present?
          employee = Employee.find_by(id: positive_id(filters[:employee_id]), company_id: company.id)
          raise Error.new("employee_not_found", "Employee not found.", status: :not_found) unless employee

          criteria[:employee_id] = employee.id
          criteria[:worker_ids] = ExternalWorkforceIdentityMapping.where(company_id: company.id, employee_id: employee.id, disposition: MAPPED)
            .distinct.pluck(:source_worker_id)
        end
        if filters[:pay_period_id].present?
          period = PayPeriod.find_by(id: positive_id(filters[:pay_period_id]), company_id: company.id)
          raise Error.new("pay_period_not_found", "Pay period not found.", status: :not_found) unless period

          criteria[:pay_period_id] = period.id
          filters = { work_from: period.start_date.iso8601, work_through: period.end_date.iso8601 }.merge(filters.compact_blank)
        end
        criteria.merge(work_dates(filters[:work_from], filters[:work_through]))
      end

      def work_dates(from, through)
        return {} if from.blank? && through.blank?

        first = DATE_FORMAT.match?(from.to_s) && Date.iso8601(from.to_s)
        last = DATE_FORMAT.match?(through.to_s) && Date.iso8601(through.to_s)
        raise Error.new("filter_invalid", "Give both work dates as YYYY-MM-DD, the first on or before the last.") unless
          first && last && first <= last

        { work_from: first, work_through: last }
      rescue Date::Error
        raise Error.new("filter_invalid", "Give both work dates as YYYY-MM-DD, the first on or before the last.")
      end

      def record_scope(criteria)
        scope = ExternalWorkforceSnapshotRecord.where(company_id: company.id)
        scope = scope.where(snapshot_id: criteria[:snapshot_id]) if criteria[:snapshot_id]
        scope = scope.where(record_type: criteria[:record_type]) if criteria[:record_type]
        scope = scope.where(source_id: criteria[:source_id]) if criteria[:source_id]
        return scope unless criteria.key?(:employee_id) || criteria.key?(:work_from)
        return scope.none if criteria.key?(:employee_id) && criteria[:worker_ids].empty?

        clauses = WORKER_RECORDS.filter_map do |type, (worker_key, date_key)|
          next if criteria.key?(:work_from) && date_key.nil?

          parts = [ ActiveRecord::Base.sanitize_sql_array([ "record_type = ?", type ]) ]
          if criteria.key?(:employee_id)
            parts << ActiveRecord::Base.sanitize_sql_array([ "(canonical_payload::jsonb ->> ?) IN (?)", worker_key, criteria[:worker_ids] ])
          end
          if criteria.key?(:work_from)
            parts << ActiveRecord::Base.sanitize_sql_array([ "left(canonical_payload::jsonb ->> ?, 10) BETWEEN ? AND ?", date_key,
              criteria[:work_from].iso8601, criteria[:work_through].iso8601 ])
          end
          "(#{parts.join(' AND ')})"
        end
        scope.where(clauses.join(" OR "))
      end

      def converted_scope(model, criteria)
        scope = model.where(company_id: company.id)
        scope = scope.where(external_workforce_snapshot_id: criteria[:snapshot_id]) if criteria[:snapshot_id]
        scope = scope.where(source_record_type: criteria[:record_type]) if criteria[:record_type]
        scope = scope.where(raw_source_id: criteria[:source_id]) if criteria[:source_id]
        if criteria[:employee_id]
          scope = scope.for_employee_period(employee_id: criteria[:employee_id], pay_period_id: criteria[:pay_period_id],
            period_start: criteria[:work_from], period_end: criteria[:work_through])
        elsif criteria[:work_from]
          # The same fallbacks the employee search uses: a statement without a
          # work period by its pay date, an obligation by its original work date.
          fallback = model == ExternalWorkforceStatementRecord ? STATEMENT_DATE_FALLBACK : OBLIGATION_DATE_FALLBACK
          dated = scope.where("(work_period_start <= :through AND work_period_end >= :from) OR #{fallback}", from: criteria[:work_from],
            through: criteria[:work_through])
          scope = criteria[:pay_period_id] ? dated.or(scope.where(pay_period_id: criteria[:pay_period_id])) : dated
        end
        scope.order(:id)
      end

      # Payroll's own acknowledgements of the prior service's time entries:
      # by worker through the payroll item, by pay period or dates through
      # the item's pay period, by time entry ID, and within a snapshot to the
      # time entries it holds. Only asked for when a worker, dates or a time
      # entry are, and never for another record type.
      def acknowledgement_scope(criteria)
        none = AirePayrollEntryAcknowledgement.none
        return none if criteria[:record_type] && criteria[:record_type] != "time_entry"
        return none unless criteria[:employee_id] || criteria[:work_from] || criteria[:source_id]

        items = PayrollItem.where(company_id: company.id)
        items = items.where(employee_id: criteria[:employee_id]) if criteria[:employee_id]
        if criteria[:pay_period_id]
          items = items.where(pay_period_id: criteria[:pay_period_id])
        elsif criteria[:work_from]
          items = items.where(pay_period_id: PayPeriod.where(company_id: company.id)
            .where("start_date <= ? AND end_date >= ?", criteria[:work_through], criteria[:work_from]).select(:id))
        end
        scope = AirePayrollEntryAcknowledgement.where(company_id: company.id, payroll_item_id: items.select(:id))
        scope = scope.where(source_time_entry_id: criteria[:source_id]) if criteria[:source_id]
        if criteria[:snapshot_id]
          entries = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: criteria[:snapshot_id], record_type: "time_entry")
          scope = scope.where(source_time_entry_id: entries.select(:source_id))
        end
        scope.includes(:payroll_item).order(:id)
      end

      def retrieval_payload(record)
        snapshot = record.snapshot
        payload = record.payload
        worker_key, = WORKER_RECORDS[record.record_type]
        {
          record: record_summary(record).merge(
            computed_sha256: record.computed_sha256, payload_bytesize: record.payload_bytesize, chunk_index: record.chunk_index,
            source_system: record.source_system, canonical_payload: record.canonical_payload
          ),
          snapshot: { id: snapshot.id, snapshot_key: snapshot.snapshot_key, status: snapshot.status, bundle_sha256: snapshot.bundle_sha256,
                      completed_at: snapshot.completed_at&.iso8601, verified_at: snapshot.verified_at&.iso8601 },
          source_revisions: source_revisions(record, payload),
          worker: worker_key && worker_payload(snapshot, payload[worker_key]),
          statements: ExternalWorkforceStatementRecord.where(company_id: company.id, snapshot_record_id: record.id).order(:id)
            .limit(MAX_LINKED).map { |row| statement_payload(row) },
          obligations: ExternalWorkforcePayrollObligation.where(company_id: company.id, snapshot_record_id: record.id).order(:id)
            .limit(MAX_LINKED).map { |row| obligation_payload(row) },
          conversion: conversion_payload(record),
          receipts: record_receipts(record, payload),
          audit_trail: audit_trail(record),
          **holds_payload(snapshot),
          payment_authority: false,
          read_only_evidence: true
        }
      end

      # A time entry lists its revisions; a revision names the entry it
      # changed. Both are found in the same snapshot by source ID.
      def source_revisions(record, payload)
        scope = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: record.snapshot_id)
        case record.record_type
        when "time_entry"
          revisions = scope.where(record_type: "time_entry_revision").where("canonical_payload::jsonb ->> 'source_time_entry_id' = ?", record.source_id)
          { revisions: revisions.order(:id).limit(MAX_LINKED).map { |revision| record_summary(revision) }, revisions_total: revisions.count }
        when "time_entry_revision"
          entry = scope.find_by(record_type: "time_entry", source_id: payload["source_time_entry_id"].to_s)
          { time_entry: entry && record_summary(entry), recorded_deletion: payload["deleted"] == true }
        else
          {}
        end
      end

      # The holds over the record's snapshot, the first MAX_HOLDS listed and
      # all of them counted.
      def holds_payload(snapshot)
        holding, total = WorkforceEvidenceRetention.new(company: company).first_covering_holds(snapshot, limit: MAX_HOLDS)
        { holds: holding.map { |hold| { id: hold.id, scope_kind: hold.scope_kind, placed_at: hold.placed_at.iso8601 } }, holds_total: total }
      end

      def worker_payload(snapshot, source_worker_id)
        return if source_worker_id.blank?

        mapping = ExternalWorkforceIdentityMapping.where(company_id: company.id, source_worker_id: source_worker_id.to_s)
          .order(Arel.sql("CASE WHEN snapshot_id = #{snapshot.id.to_i} THEN 0 ELSE 1 END"), id: :desc).first
        { source_worker_id: source_worker_id.to_s, mapping_id: mapping&.id, disposition: mapping&.disposition,
          worker_status: mapping&.worker_status, employee_id: mapping&.employee_id }
      end

      def conversion_payload(record)
        items = ExternalWorkforceConversionItem.where(company_id: company.id, source_record_id: record.id).order(:id).limit(MAX_LINKED).to_a
        links = ExternalWorkforceConversionLink.where(company_id: company.id).where(from_item_id: items.map(&:id))
          .or(ExternalWorkforceConversionLink.where(company_id: company.id, to_item_id: items.map(&:id))).order(:id).limit(MAX_LINKED)
        {
          items: items.map do |item|
            { id: item.id, run_id: item.run_id, disposition: item.disposition, target_type: item.target_type, target_id: item.target_id,
              payload_sha256_matches: item.payload_sha256 == record.payload_sha256 }
          end,
          links: links.map { |link| { id: link.id, run_id: link.run_id, from_item_id: link.from_item_id, to_item_id: link.to_item_id } }
        }
      end

      def record_receipts(record, payload)
        entry_id = case record.record_type
        when "time_entry" then record.source_id
        when "time_entry_revision", "payroll_batch_entry" then payload["source_time_entry_id"].to_s.presence
        end
        return [] unless entry_id

        AirePayrollEntryAcknowledgement.where(company_id: company.id, source_time_entry_id: entry_id).includes(:payroll_item)
          .order(:id).limit(MAX_LINKED).map { |ack| acknowledgement_payload(ack) }
      end

      def audit_trail(record)
        AuditLog.where(company_id: company.id)
          .where("(record_type = 'ExternalWorkforceSnapshotRecord' AND record_id = :record) OR " \
                 "(record_type = 'ExternalWorkforceSnapshot' AND record_id = :snapshot)", record: record.id, snapshot: record.snapshot_id)
          .newest_first.limit(MAX_AUDIT)
          .map { |log| { id: log.id, action: log.action, record_type: log.record_type, record_id: log.record_id, actor: log.actor_name,
                         at: log.created_at.iso8601 } }
      end

      def record_summary(record)
        worker_key, date_key = WORKER_RECORDS[record.record_type]
        payload = (worker_key || date_key) ? record.payload : {}
        {
          id: record.id, snapshot_id: record.snapshot_id, record_type: record.record_type, source_id: record.source_id,
          payload_sha256: record.payload_sha256, verified: record.checksum_verified?,
          source_worker_id: worker_key && payload[worker_key]&.to_s, work_date: date_key && payload[date_key].to_s[0, 10].presence
        }.compact
      end

      def statement_payload(row)
        {
          id: row.id, snapshot_id: row.external_workforce_snapshot_id, snapshot_record_id: row.snapshot_record_id,
          record_kind: row.record_kind, source_record_type: row.source_record_type, source_record_id: row.source_record_id,
          employee_id: row.employee_id, pay_period_id: row.pay_period_id, work_period_start: row.work_period_start&.iso8601,
          work_period_end: row.work_period_end&.iso8601, pay_date: row.pay_date&.iso8601, artifact_reference: row.artifact_reference,
          original_checksum: row.original_checksum, checksum_status: row.checksum_status, disposition: row.disposition,
          payment_authority: false
        }
      end

      def obligation_payload(row)
        {
          id: row.id, snapshot_id: row.external_workforce_snapshot_id, snapshot_record_id: row.snapshot_record_id,
          obligation_kind: row.obligation_kind, obligation_status: row.obligation_status, source_record_id: row.source_record_id,
          employee_id: row.employee_id, pay_period_id: row.pay_period_id, target_pay_period_id: row.target_pay_period_id,
          original_checksum: row.original_checksum, checksum_status: row.checksum_status, disposition: row.disposition,
          payment_authority: false
        }
      end

      def acknowledgement_payload(ack)
        { id: ack.id, status: ack.status, source_time_entry_id: ack.source_time_entry_id, payroll_item_id: ack.payroll_item_id,
          pay_period_id: ack.payroll_item&.pay_period_id, time_tracking_import_id: ack.time_tracking_import_id,
          occurred_at: ack.occurred_at&.iso8601 }
      end

      def audit!(actor, action, record_type, record_id, metadata)
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id, action: action,
          record_type: record_type, record_id: record_id, event_category: "document_access", metadata: metadata
        )
      end
    end
  end
end
