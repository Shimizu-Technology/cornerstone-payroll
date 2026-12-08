# frozen_string_literal: true

require "bigdecimal"

module ExternalWorkforceHistory
  # Converts historical statements, finalized batches, receipts, exclusions,
  # late corrections, and open payroll obligations from a completed/verified
  # ExternalWorkforceSnapshot + its ExternalWorkforceIdentityMapping rows
  # (p3.14, #887).
  #
  # Critical invariants:
  # - Reads strictly from stored snapshot evidence (never calls AIRE).
  # - Reconciles disposition and original SHA-256 + embedded checksums; flags
  #   any discrepancy as checksum_mismatch without overwriting original hashes.
  # - Idempotent on retry: unique constraints + company advisory lock guarantee
  #   zero duplicate records.
  # - Never creates payment authority (never creates or mutates PayrollItem,
  #   PayPeriod, checks, ACH, or disbursements).
  class StatementObligationConverter
    ADVISORY_LOCK_NAMESPACE = 710_887
    SHA256_REGEX = /\A[0-9a-f]{64}\z/

    RELEVANT_RECORD_TYPES = %w[
      worker
      payroll_calendar_period
      payroll_batch
      payroll_batch_entry
      payroll_batch_exclusion
      payroll_batch_processing_event
      payroll_entry_processing_event
      payroll_late_hours_retirement
      payroll_manual_allocation
      payroll_obligation_correction
      payroll_payment_attestation
      payroll_settlement_case
      payroll_settlement_reconciliation
      pay_document_request
      pay_document_delivery
      pay_document_item
      pay_document_download
    ].freeze

    def preview(company:, snapshot_id:)
      snapshot = find_finished_snapshot!(company, snapshot_id)
      plan = build_plan(company, snapshot)
      summarize_plan(snapshot, plan, apply: false)
    end

    def convert!(company:, snapshot_id:, authorize:)
      started_at = Time.current
      snapshot = find_finished_snapshot!(company, snapshot_id)

      Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        lock_company_conversion!(locked_company.id)
        locked_snapshot = ExternalWorkforceSnapshot.lock("FOR SHARE").find_by(id: snapshot.id, company_id: locked_company.id)
        raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless locked_snapshot
        unless locked_snapshot.finished?
          raise Error.new("snapshot_not_complete", "Only a completed or verified snapshot can be converted.", status: :conflict)
        end

        plan = build_plan(locked_company, locked_snapshot)
        reconciled_at = Time.current
        outcomes = persist_plan!(locked_company, locked_snapshot, plan, reconciled_at)

        completed_at = Time.current
        summary = summarize_plan(locked_snapshot, plan, apply: true, outcomes: outcomes)
        import_status = summary[:checksum_summary][:mismatch].positive? ? "completed_with_mismatches" : "completed"

        import_row = ExternalWorkforceStatementImport.create!(
          company_id: locked_company.id,
          external_workforce_snapshot_id: locked_snapshot.id,
          source_system: locked_snapshot.source_system,
          status: import_status,
          payment_authority: false,
          created_record_count: outcomes[:created],
          preserved_record_count: outcomes[:preserved],
          updated_record_count: outcomes[:updated],
          checksum_verified_count: summary[:checksum_summary][:verified],
          checksum_mismatch_count: summary[:checksum_summary][:mismatch],
          record_counts: {
            statement_records_by_kind: summary[:counts][:statement_records_by_kind],
            obligations_by_kind: summary[:counts][:obligations_by_kind],
            by_disposition: summary[:counts][:by_disposition]
          },
          reconciliation_summary: {
            created: outcomes[:created],
            preserved: outcomes[:preserved],
            updated: outcomes[:updated],
            verified_checksums: summary[:checksum_summary][:verified],
            mismatch_checksums: summary[:checksum_summary][:mismatch],
            open_obligations: summary[:counts][:open_obligations],
            payment_authority: false
          },
          converted_by_user_id: actor.id,
          started_at: started_at,
          completed_at: completed_at
        )

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "external_workforce_history#statements_obligations_converted",
          record_type: "ExternalWorkforceStatementImport",
          record_id: import_row.id,
          event_category: "configuration",
          metadata: {
            snapshot_id: locked_snapshot.id,
            snapshot_key: locked_snapshot.snapshot_key,
            import_id: import_row.id,
            status: import_status,
            payment_authority: false,
            counts_by_kind: summary[:counts][:statement_records_by_kind].merge(summary[:counts][:obligations_by_kind]),
            counts_by_disposition: summary[:counts][:by_disposition],
            checksum_reconciliation: summary[:checksum_summary],
            outcomes: outcomes
          }
        )

        summary.merge(
          import_id: import_row.id,
          status: import_status,
          completed_at: completed_at.iso8601
        )
      end
    end

    private

    def find_finished_snapshot!(company, snapshot_id)
      snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
      raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot
      unless snapshot.finished?
        raise Error.new("snapshot_not_complete", "Only a completed or verified snapshot can be converted.", status: :conflict)
      end

      snapshot
    end

    def lock_company_conversion!(company_id)
      key = Integer(company_id) % 2_147_483_647
      ApplicationRecord.connection.execute(
        ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", ADVISORY_LOCK_NAMESPACE, key ])
      )
    end

    def build_plan(company, snapshot)
      context = load_context(company, snapshot)
      statement_candidates = []
      obligation_candidates = []

      build_original_statements(context, statement_candidates, obligation_candidates)
      build_batches_and_entries(context, statement_candidates)
      build_receipts(context, statement_candidates)
      build_exclusions(context, statement_candidates, obligation_candidates)
      build_late_corrections(context, statement_candidates)
      build_obligations(context, obligation_candidates)

      {
        statement_records: statement_candidates,
        obligations: obligation_candidates,
        existing_statements: context[:existing_statements],
        existing_obligations: context[:existing_obligations]
      }
    end

    def load_context(company, snapshot)
      records_by_type = Hash.new { |h, k| h[k] = [] }
      ExternalWorkforceSnapshotRecord
        .where(company_id: company.id, snapshot_id: snapshot.id, record_type: RELEVANT_RECORD_TYPES)
        .order(:record_type, :id)
        .find_each(batch_size: 500) do |record|
          records_by_type[record.record_type] << record
        end

      parsed_by_type = records_by_type.transform_values do |rows|
        rows.map { |rec| parse_snapshot_record(rec) }
      end

      mappings_by_worker_id = ExternalWorkforceIdentityMapping
        .where(company_id: company.id, source_system: snapshot.source_system)
        .index_by(&:source_worker_id)

      worker_id_by_uuid = {}
      parsed_by_type.fetch("worker", []).each do |item|
        uuid = item[:payload]["payroll_integration_uuid"].to_s.strip
        worker_id_by_uuid[uuid] = item[:record].source_id if uuid.present?
      end

      pay_periods = PayPeriod.where(company_id: company.id).select(:id, :start_date, :end_date, :pay_date, :status).to_a
      pay_periods_by_id = pay_periods.index_by { |pp| pp.id.to_s }
      pay_periods_by_dates = pay_periods.index_by { |pp| [ pp.start_date, pp.end_date ] }

      imports_by_batch_id = TimeTrackingImport
        .where(company_id: company.id)
        .where.not(external_batch_id: nil)
        .select(:id, :pay_period_id, :external_batch_id, :external_batch_checksum, :status)
        .index_by(&:external_batch_id)

      calendar_by_id = parsed_by_type.fetch("payroll_calendar_period", []).index_by { |item| item[:record].source_id }
      calendar_by_batch_id = parsed_by_type.fetch("payroll_calendar_period", [])
        .each_with_object({}) do |item, map|
          batch_id = item[:payload]["payroll_batch_id"]
          map[batch_id.to_s] = item if batch_id.present?
        end

      batches_by_id = parsed_by_type.fetch("payroll_batch", []).index_by { |item| item[:record].source_id }
      batch_entries_by_id = parsed_by_type.fetch("payroll_batch_entry", []).index_by { |item| item[:record].source_id }
      deliveries_by_id = parsed_by_type.fetch("pay_document_delivery", []).index_by { |item| item[:record].source_id }
      downloads_by_item_id = parsed_by_type.fetch("pay_document_download", []).group_by { |item| item[:payload]["pay_document_item_id"].to_s }
      items_by_delivery_id = parsed_by_type.fetch("pay_document_item", []).group_by { |item| item[:payload]["pay_document_delivery_id"].to_s }
      settlement_exclusion_ids = parsed_by_type.fetch("payroll_settlement_case", [])
        .filter_map { |item| item[:payload]["origin_payroll_batch_exclusion_id"]&.to_s }.to_set

      payroll_items_by_emp_period = PayrollItem
        .where(company_id: company.id)
        .select(:id, :employee_id, :pay_period_id, :gross_pay, :net_pay, :hours_worked, :overtime_hours, :check_date, :voided)
        .index_by { |item| [ item.employee_id, item.pay_period_id ] }

      existing_statements = ExternalWorkforceStatementRecord
        .where(company_id: company.id, source_system: snapshot.source_system)
        .index_by { |row| [ row.record_kind, row.source_record_id ] }

      existing_obligations = ExternalWorkforcePayrollObligation
        .where(company_id: company.id, source_system: snapshot.source_system)
        .index_by(&:source_record_id)

      {
        company: company,
        snapshot: snapshot,
        parsed: parsed_by_type,
        mappings_by_worker_id: mappings_by_worker_id,
        worker_id_by_uuid: worker_id_by_uuid,
        pay_periods_by_id: pay_periods_by_id,
        pay_periods_by_dates: pay_periods_by_dates,
        imports_by_batch_id: imports_by_batch_id,
        calendar_by_id: calendar_by_id,
        calendar_by_batch_id: calendar_by_batch_id,
        batches_by_id: batches_by_id,
        batch_entries_by_id: batch_entries_by_id,
        deliveries_by_id: deliveries_by_id,
        downloads_by_item_id: downloads_by_item_id,
        items_by_delivery_id: items_by_delivery_id,
        settlement_exclusion_ids: settlement_exclusion_ids,
        payroll_items_by_emp_period: payroll_items_by_emp_period,
        existing_statements: existing_statements,
        existing_obligations: existing_obligations
      }
    end

    def parse_snapshot_record(record)
      payload = record.payload
      recomputed = record.computed_sha256
      reasons = []
      reasons << "snapshot_payload_sha256_mismatch" unless record.checksum_verified?
      begin
        reasons << "snapshot_payload_not_canonical" unless Contract.canonical_json(payload) == record.canonical_payload
      rescue Error
        reasons << "snapshot_payload_not_canonical"
      end
      {
        record: record,
        payload: payload,
        original_checksum: record.payload_sha256,
        recomputed_checksum: recomputed,
        checksum_reasons: reasons
      }
    rescue JSON::ParserError
      {
        record: record,
        payload: {},
        original_checksum: record.payload_sha256,
        recomputed_checksum: record.computed_sha256,
        checksum_reasons: [ "snapshot_payload_invalid_json" ]
      }
    end

    def build_original_statements(ctx, statement_candidates, obligation_candidates)
      ctx[:parsed].fetch("pay_document_item", []).each do |item|
        payload = item[:payload]
        delivery = ctx[:deliveries_by_id][payload["pay_document_delivery_id"].to_s]
        delivery_payload = delivery ? delivery[:payload] : {}
        source_worker_id = extract_id(delivery_payload["user_id"] || payload["user_id"])
        period_start = parse_date(payload["period_start"])
        period_end = parse_date(payload["period_end"])
        pay_date = parse_date(payload["document_date"])
        pay_period = resolve_pay_period(ctx, start_date: period_start, end_date: period_end,
          external_id: payload["external_pay_period_id"])
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        downloads = ctx[:downloads_by_item_id].fetch(item[:record].source_id, [])

        summary = {
          document_kind: payload["kind"] || "pay_statement",
          reference: payload["reference"],
          document_date: pay_date&.iso8601,
          period_start: period_start&.iso8601,
          period_end: period_end&.iso8601,
          delivery_id: delivery_payload["id"]&.to_s,
          delivery_origin: delivery_payload["origin"],
          email_status: delivery_payload["email_status"],
          emailed_at: delivery_payload["emailed_at"],
          recipient_kind: delivery_payload["recipient_kind"],
          former_staff_access: delivery_payload["former_staff_access"],
          download_count: payload["download_count"] || downloads.size,
          recorded_downloads: downloads.size,
          non_payable_provenance: true
        }
        enrich_statement_pay_summary!(ctx, summary, payload: payload, employee_id: employee_id, pay_period: pay_period)

        checksum_reasons = item[:checksum_reasons].dup
        checksum_reasons.concat(delivery[:checksum_reasons]) if delivery && delivery[:checksum_reasons].any?

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "original_statement",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: period_start,
          work_period_end: period_end,
          pay_date: pay_date,
          artifact_reference: payload["reference"]&.to_s,
          checksum_reasons: checksum_reasons,
          summary_evidence: summary.compact
        )
      end

      # Standalone pay_document_delivery rows with no pay_document_item children
      ctx[:parsed].fetch("pay_document_delivery", []).each do |item|
        next if ctx[:items_by_delivery_id][item[:record].source_id].present?

        payload = item[:payload]
        source_worker_id = extract_id(payload["user_id"])
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        summary = {
          document_kind: "pay_statement",
          delivery_origin: payload["origin"],
          email_status: payload["email_status"],
          emailed_at: payload["emailed_at"],
          expires_at: payload["expires_at"],
          revoked_at: payload["revoked_at"],
          recipient_kind: payload["recipient_kind"],
          former_staff_access: payload["former_staff_access"],
          pay_document_request_id: payload["pay_document_request_id"]&.to_s,
          non_payable_provenance: true
        }.compact

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "original_statement",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: nil,
          work_period_start: nil,
          work_period_end: nil,
          pay_date: nil,
          artifact_reference: "delivery:#{item[:record].source_id}",
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: summary
        )
      end

      # pay_document_request rows: open -> open obligation; fulfilled/dismissed -> original_statement provenance
      ctx[:parsed].fetch("pay_document_request", []).each do |item|
        payload = item[:payload]
        status = payload["status"].to_s
        source_worker_id = extract_id(payload["user_id"])
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        pay_date = parse_date(payload["document_date"])

        if status == "open"
          obligation_candidates << build_obligation_candidate(
            ctx,
            item: item,
            obligation_kind: "open_statement_request",
            obligation_status: "open",
            source_worker_id: source_worker_id,
            employee_id: employee_id,
            worker_reason: worker_reason,
            pay_period: nil,
            target_pay_period: nil,
            work_period_start: nil,
            work_period_end: nil,
            original_work_date: pay_date,
            action_due_on: nil,
            destination_kind: nil,
            hours: nil,
            amount_cents: nil,
            checksum_reasons: item[:checksum_reasons],
            evidence_summary: {
              request_source: payload["source"],
              document_kind: payload["document_kind"],
              scope: payload["scope"],
              document_reference: payload["document_reference"],
              document_date: pay_date&.iso8601,
              year: payload["year"],
              recipient_kind: payload["recipient_kind"],
              status: status
            }.compact
          )
        else
          excluded_flag = (status == "dismissed")
          statement_candidates << build_statement_candidate(
            ctx,
            item: item,
            record_kind: "original_statement",
            source_worker_id: source_worker_id,
            employee_id: employee_id,
            worker_reason: worker_reason,
            pay_period: nil,
            work_period_start: nil,
            work_period_end: nil,
            pay_date: pay_date,
            artifact_reference: payload["document_reference"].presence || "request:#{item[:record].source_id}",
            excluded: excluded_flag,
            exclusion_reason: excluded_flag ? "statement_request_dismissed" : nil,
            checksum_reasons: item[:checksum_reasons],
            summary_evidence: {
              request_source: payload["source"],
              document_kind: payload["document_kind"],
              scope: payload["scope"],
              status: status,
              resolved_at: payload["resolved_at"],
              resolution_note: payload["resolution_note"],
              non_payable_provenance: true
            }.compact
          )
        end
      end
    end

    def build_batches_and_entries(ctx, statement_candidates)
      ctx[:parsed].fetch("payroll_batch", []).each do |item|
        payload = item[:payload]
        start_date = parse_date(payload["start_date"])
        end_date = parse_date(payload["end_date"])
        calendar = ctx[:calendar_by_batch_id][item[:record].source_id]
        cal_payload = calendar ? calendar[:payload] : {}
        pay_date = parse_date(cal_payload["pay_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: cal_payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )

        embedded_checksum, checksum_reasons = verify_batch_checksum(ctx, payload, item[:checksum_reasons])

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_batch",
          source_worker_id: nil,
          employee_id: nil,
          worker_reason: nil,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: pay_date,
          source_batch_public_id: payload["public_id"]&.to_s,
          artifact_reference: payload["public_id"]&.to_s,
          source_embedded_checksum: embedded_checksum,
          checksum_reasons: checksum_reasons,
          summary_evidence: {
            batch_public_id: payload["public_id"],
            schema_version: payload["schema_version"],
            cutoff_at: payload["cutoff_at"],
            finalized_at: payload["finalized_at"],
            summary: payload["summary"],
            issues: payload["issues"],
            external_pay_period_id: cal_payload["external_pay_period_id"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_batch_entry", []).each do |item|
        payload = item[:payload]
        source_kind = payload["source_kind"].to_s
        next unless source_kind == "current"

        batch = ctx[:batches_by_id][payload["payroll_batch_id"].to_s]
        batch_payload = batch ? batch[:payload] : {}
        calendar = ctx[:calendar_by_batch_id][payload["payroll_batch_id"].to_s]
        cal_payload = calendar ? calendar[:payload] : {}

        start_date = parse_date(batch_payload["start_date"]) || parse_date(payload["week_start"]) || parse_date(payload["work_date"])
        end_date = parse_date(batch_payload["end_date"]) || parse_date(payload["work_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: cal_payload["external_pay_period_id"],
          start_date: parse_date(batch_payload["start_date"]),
          end_date: parse_date(batch_payload["end_date"])
        )
        source_worker_id = extract_id(payload["source_user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        batch_checksum = valid_sha256_or_nil(batch_payload["checksum"])

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_batch",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: parse_date(cal_payload["pay_date"]),
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["line_key"]&.to_s,
          source_embedded_checksum: batch_checksum,
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            source_kind: source_kind,
            line_key: payload["line_key"],
            source_time_entry_id: payload["source_time_entry_id"]&.to_s,
            work_date: payload["work_date"],
            week_start: payload["week_start"],
            total_hours: payload["total_hours"]&.to_s,
            regular_hours: payload["regular_hours"]&.to_s,
            overtime_hours: payload["overtime_hours"]&.to_s,
            effective_rate_cents: payload["effective_rate_cents"],
            batch_public_id: batch_payload["public_id"]
          }.compact
        )
      end
    end

    def build_receipts(ctx, statement_candidates)
      ctx[:parsed].fetch("payroll_batch_processing_event", []).each do |item|
        payload = item[:payload]
        batch = ctx[:batches_by_id][payload["payroll_batch_id"].to_s]
        batch_payload = batch ? batch[:payload] : {}
        start_date = parse_date(batch_payload["start_date"])
        end_date = parse_date(batch_payload["end_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_receipt",
          source_worker_id: nil,
          employee_id: nil,
          worker_reason: nil,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: pay_period&.pay_date,
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["event_id"]&.to_s,
          source_embedded_checksum: valid_sha256_or_nil(batch_payload["checksum"]),
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            event_id: payload["event_id"],
            status: payload["status"],
            external_system: payload["external_system"],
            external_pay_period_id: payload["external_pay_period_id"],
            occurred_at: payload["occurred_at"],
            batch_public_id: batch_payload["public_id"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_entry_processing_event", []).each do |item|
        payload = item[:payload]
        batch = ctx[:batches_by_id][payload["payroll_batch_id"].to_s]
        batch_payload = batch ? batch[:payload] : {}
        start_date = parse_date(batch_payload["start_date"])
        end_date = parse_date(batch_payload["end_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )
        source_worker_id = resolve_entry_event_worker_id(ctx, payload)
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_receipt",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: pay_period&.pay_date,
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["payment_reference"].presence || payload["event_id"]&.to_s,
          source_embedded_checksum: valid_sha256_or_nil(batch_payload["checksum"]),
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            event_id: payload["event_id"],
            status: payload["status"],
            external_system: payload["external_system"],
            external_pay_period_id: payload["external_pay_period_id"],
            external_payroll_item_id: payload["external_payroll_item_id"],
            payment_method: payload["payment_method"],
            payment_reference: payload["payment_reference"],
            occurred_at: payload["occurred_at"],
            source_time_entry_id: payload["source_time_entry_id"]&.to_s,
            source_line_key: payload["source_line_key"],
            source_kind: payload["source_kind"],
            total_hours: payload["total_hours"]&.to_s,
            regular_hours: payload["regular_hours"]&.to_s,
            overtime_hours: payload["overtime_hours"]&.to_s
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_manual_allocation", []).each do |item|
        payload = item[:payload]
        status = payload["status"].to_s
        next unless status.in?(%w[issued voided])

        source_worker_id = extract_id(payload["user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        work_date = parse_date(payload["work_date"])
        pay_date = parse_date(payload["pay_date"])
        pay_period = resolve_pay_period(ctx, external_id: payload["external_pay_period_id"])
        excluded_flag = (status == "voided")

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_receipt",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: pay_period&.start_date || work_date,
          work_period_end: pay_period&.end_date || work_date,
          pay_date: pay_date || pay_period&.pay_date,
          artifact_reference: payload["payment_reference"].presence || "manual_allocation:#{item[:record].source_id}",
          excluded: excluded_flag,
          exclusion_reason: excluded_flag ? "manual_allocation_voided" : nil,
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            status: status,
            work_date: payload["work_date"],
            pay_date: payload["pay_date"],
            regular_hours: payload["regular_hours"]&.to_s,
            overtime_hours: payload["overtime_hours"]&.to_s,
            external_pay_period_id: payload["external_pay_period_id"],
            external_payroll_item_id: payload["external_payroll_item_id"],
            payment_method: payload["payment_method"],
            payment_reference: payload["payment_reference"],
            issued_at: payload["issued_at"],
            voided_at: payload["voided_at"],
            reason: payload["reason"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_payment_attestation", []).each do |item|
        payload = item[:payload]
        status = payload["status"].to_s
        next unless status.in?(%w[resolved retracted])

        source_worker_id = extract_id(payload["user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        work_date = parse_date(payload["work_date"])
        resolution_evidence = payload["resolution_evidence"].is_a?(Hash) ? payload["resolution_evidence"] : {}
        fingerprint = resolution_evidence["expected_weekly_context_fingerprint"]
        checksum_reasons = item[:checksum_reasons].dup
        if status == "resolved" && fingerprint.present? && !fingerprint.to_s.match?(SHA256_REGEX)
          checksum_reasons << "attestation_fingerprint_invalid"
        end
        excluded_flag = (status == "retracted")

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_receipt",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: nil,
          work_period_start: work_date,
          work_period_end: work_date,
          pay_date: nil,
          artifact_reference: resolution_evidence["payroll_payment_event_id"].presence || "attestation:#{item[:record].source_id}",
          source_embedded_checksum: valid_sha256_or_nil(fingerprint),
          excluded: excluded_flag,
          exclusion_reason: excluded_flag ? "payment_attestation_retracted" : nil,
          checksum_reasons: checksum_reasons,
          summary_evidence: {
            status: status,
            work_date: payload["work_date"],
            hours: payload["hours"]&.to_s,
            attested_at: payload["attested_at"],
            resolved_at: payload["resolved_at"],
            retracted_at: payload["retracted_at"],
            reason: payload["reason"],
            resolution_reason: payload["resolution_reason"],
            retraction_reason: payload["retraction_reason"],
            payroll_payment_event_type: resolution_evidence["payroll_payment_event_type"],
            payroll_payment_event_id: resolution_evidence["payroll_payment_event_id"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_settlement_reconciliation", []).each do |item|
        payload = item[:payload]
        calendar = ctx[:calendar_by_id][payload["payroll_calendar_period_id"].to_s]
        cal_payload = calendar ? calendar[:payload] : {}
        start_date = parse_date(cal_payload["start_date"])
        end_date = parse_date(cal_payload["end_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: cal_payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "payroll_receipt",
          source_worker_id: nil,
          employee_id: nil,
          worker_reason: nil,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: parse_date(cal_payload["pay_date"]),
          artifact_reference: "settlement_reconciliation:#{item[:record].source_id}",
          source_embedded_checksum: valid_sha256_or_nil(cal_payload["request_checksum"]),
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            payroll_calendar_period_id: payload["payroll_calendar_period_id"]&.to_s,
            external_pay_period_id: cal_payload["external_pay_period_id"],
            reconciled_at: payload["reconciled_at"]
          }.compact
        )
      end
    end

    def build_exclusions(ctx, statement_candidates, obligation_candidates)
      ctx[:parsed].fetch("payroll_batch_exclusion", []).each do |item|
        payload = item[:payload]
        batch = ctx[:batches_by_id][payload["payroll_batch_id"].to_s]
        batch_payload = batch ? batch[:payload] : {}
        calendar = ctx[:calendar_by_batch_id][payload["payroll_batch_id"].to_s]
        cal_payload = calendar ? calendar[:payload] : {}
        start_date = parse_date(batch_payload["start_date"])
        end_date = parse_date(batch_payload["end_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: cal_payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )
        source_worker_id = extract_id(payload["source_user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        batch_checksum = valid_sha256_or_nil(batch_payload["checksum"])

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "batch_exclusion",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: parse_date(cal_payload["pay_date"]),
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["first_excluded_batch_public_id"].presence || batch_payload["public_id"]&.to_s,
          source_embedded_checksum: batch_checksum,
          excluded: true,
          exclusion_reason: payload["reason"].presence || "excluded_from_batch",
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            reason: payload["reason"],
            source_time_entry_id: payload["source_time_entry_id"]&.to_s,
            held_total_hours: payload["held_total_hours"]&.to_s,
            held_regular_hours: payload["held_regular_hours"]&.to_s,
            held_overtime_hours: payload["held_overtime_hours"]&.to_s,
            first_excluded_batch_public_id: payload["first_excluded_batch_public_id"],
            batch_public_id: batch_payload["public_id"]
          }.compact
        )

        # If an exclusion holds positive hours and no explicit settlement case tracks it,
        # surface it as an open obligation with payment_authority: false.
        held_hours = parse_decimal(payload["held_total_hours"])
        next unless held_hours&.positive? && !ctx[:settlement_exclusion_ids].include?(item[:record].source_id)

        obligation_candidates << build_obligation_candidate(
          ctx,
          item: item,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "open",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          target_pay_period: nil,
          work_period_start: start_date,
          work_period_end: end_date,
          original_work_date: parse_date(payload.dig("snapshot", "work_date")) || start_date,
          action_due_on: nil,
          destination_kind: "unassigned",
          hours: held_hours,
          amount_cents: nil,
          source_embedded_checksum: batch_checksum,
          checksum_reasons: item[:checksum_reasons],
          evidence_summary: {
            reason: payload["reason"],
            source_time_entry_id: payload["source_time_entry_id"]&.to_s,
            held_total_hours: payload["held_total_hours"]&.to_s,
            held_regular_hours: payload["held_regular_hours"]&.to_s,
            held_overtime_hours: payload["held_overtime_hours"]&.to_s,
            first_excluded_batch_public_id: payload["first_excluded_batch_public_id"],
            batch_public_id: batch_payload["public_id"]
          }.compact
        )
      end
    end

    def build_late_corrections(ctx, statement_candidates)
      ctx[:parsed].fetch("payroll_obligation_correction", []).each do |item|
        payload = item[:payload]
        command = payload["command"].is_a?(Hash) ? payload["command"] : {}
        batch_entry = ctx[:batch_entries_by_id][payload["payroll_batch_entry_id"].to_s]
        entry_payload = batch_entry ? batch_entry[:payload] : {}
        batch = batch_entry ? ctx[:batches_by_id][entry_payload["payroll_batch_id"].to_s] : nil
        batch_payload = batch ? batch[:payload] : {}

        source_worker_id = extract_id(entry_payload["source_user_id"] || command["source_user_id"]) ||
          ctx[:worker_id_by_uuid][entry_payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        pay_period = resolve_pay_period(
          ctx,
          external_id: payload["successor_pay_period_id"],
          start_date: parse_date(batch_payload["start_date"]),
          end_date: parse_date(batch_payload["end_date"])
        )

        checksum_reasons = item[:checksum_reasons].dup
        request_digest = payload["request_digest"].to_s
        embedded_checksum = valid_sha256_or_nil(request_digest)
        checksum_reasons << "correction_request_digest_invalid" if request_digest.present? && embedded_checksum.nil?
        if command["batch_checksum"].present? && batch_payload["checksum"].present? &&
            !ActiveSupport::SecurityUtils.secure_compare(command["batch_checksum"].to_s, batch_payload["checksum"].to_s)
          checksum_reasons << "correction_batch_checksum_mismatch"
        end

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "late_correction",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: parse_date(batch_payload["start_date"]) || parse_date(command["source_work_date"]),
          work_period_end: parse_date(batch_payload["end_date"]) || parse_date(command["source_work_date"]),
          pay_date: pay_period&.pay_date,
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["command_id"]&.to_s,
          source_embedded_checksum: embedded_checksum,
          checksum_reasons: checksum_reasons,
          summary_evidence: {
            command_id: payload["command_id"],
            request_digest: request_digest.presence,
            predecessor_event_id: payload["predecessor_event_id"]&.to_s,
            payroll_batch_entry_id: payload["payroll_batch_entry_id"]&.to_s,
            successor_pay_period_id: payload["successor_pay_period_id"],
            successor_payroll_item_id: payload["successor_payroll_item_id"],
            source_work_date: command["source_work_date"],
            predecessor: command["predecessor"],
            successor: command["successor"],
            financial_assertion: command["financial_assertion"]
          }.compact
        )
      end

      # Carryover and correction batch entries represent late-approved or post-cutoff adjusted hours.
      ctx[:parsed].fetch("payroll_batch_entry", []).each do |item|
        payload = item[:payload]
        source_kind = payload["source_kind"].to_s
        next unless source_kind.in?(%w[carryover correction])

        batch = ctx[:batches_by_id][payload["payroll_batch_id"].to_s]
        batch_payload = batch ? batch[:payload] : {}
        calendar = ctx[:calendar_by_batch_id][payload["payroll_batch_id"].to_s]
        cal_payload = calendar ? calendar[:payload] : {}
        start_date = parse_date(batch_payload["start_date"]) || parse_date(payload["week_start"]) || parse_date(payload["work_date"])
        end_date = parse_date(batch_payload["end_date"]) || parse_date(payload["work_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: cal_payload["external_pay_period_id"],
          start_date: parse_date(batch_payload["start_date"]),
          end_date: parse_date(batch_payload["end_date"])
        )
        source_worker_id = extract_id(payload["source_user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "late_correction",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: parse_date(cal_payload["pay_date"]),
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["line_key"]&.to_s,
          source_embedded_checksum: valid_sha256_or_nil(batch_payload["checksum"]),
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            source_kind: source_kind,
            line_key: payload["line_key"],
            source_time_entry_id: payload["source_time_entry_id"]&.to_s,
            work_date: payload["work_date"],
            week_start: payload["week_start"],
            total_hours: payload["total_hours"]&.to_s,
            regular_hours: payload["regular_hours"]&.to_s,
            overtime_hours: payload["overtime_hours"]&.to_s,
            effective_rate_cents: payload["effective_rate_cents"],
            batch_public_id: batch_payload["public_id"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_late_hours_retirement", []).each do |item|
        payload = item[:payload]
        calendar = ctx[:calendar_by_id][payload["origin_payroll_calendar_period_id"].to_s]
        cal_payload = calendar ? calendar[:payload] : {}
        batch = ctx[:batches_by_id][payload["payroll_batch_id"].to_s]
        batch_payload = batch ? batch[:payload] : {}
        start_date = parse_date(cal_payload["start_date"]) || parse_date(batch_payload["start_date"])
        end_date = parse_date(cal_payload["end_date"]) || parse_date(batch_payload["end_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: payload["target_external_pay_period_id"] || cal_payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )

        statement_candidates << build_statement_candidate(
          ctx,
          item: item,
          record_kind: "late_correction",
          source_worker_id: nil,
          employee_id: nil,
          worker_reason: nil,
          pay_period: pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          pay_date: pay_period&.pay_date,
          source_batch_public_id: batch_payload["public_id"]&.to_s,
          artifact_reference: payload["original_command_id"]&.to_s,
          source_embedded_checksum: valid_sha256_or_nil(batch_payload["checksum"]),
          excluded: true,
          exclusion_reason: "late_hours_retirement_#{payload['status']}",
          checksum_reasons: item[:checksum_reasons],
          summary_evidence: {
            original_command_id: payload["original_command_id"],
            status: payload["status"],
            reason: payload["reason"],
            target_external_pay_period_id: payload["target_external_pay_period_id"],
            origin_payroll_calendar_period_id: payload["origin_payroll_calendar_period_id"]&.to_s
          }.compact
        )
      end
    end

    def build_obligations(ctx, obligation_candidates)
      ctx[:parsed].fetch("payroll_settlement_case", []).each do |item|
        payload = item[:payload]
        origin_batch = ctx[:batches_by_id][payload["origin_payroll_batch_id"].to_s]
        origin_batch_payload = origin_batch ? origin_batch[:payload] : {}
        origin_cal = ctx[:calendar_by_batch_id][payload["origin_payroll_batch_id"].to_s]
        origin_cal_payload = origin_cal ? origin_cal[:payload] : {}
        target_cal = ctx[:calendar_by_id][payload["target_payroll_calendar_period_id"].to_s]
        target_cal_payload = target_cal ? target_cal[:payload] : {}

        start_date = parse_date(origin_batch_payload["start_date"])
        end_date = parse_date(origin_batch_payload["end_date"])
        pay_period = resolve_pay_period(
          ctx,
          external_id: origin_cal_payload["external_pay_period_id"],
          start_date: start_date,
          end_date: end_date
        )
        target_pay_period = resolve_pay_period(
          ctx,
          external_id: payload["target_external_pay_period_id"] || target_cal_payload["external_pay_period_id"],
          start_date: parse_date(target_cal_payload["start_date"]),
          end_date: parse_date(target_cal_payload["end_date"])
        )

        source_worker_id = extract_id(payload["source_user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        case_status = payload["status"].to_s
        obligation_status = case case_status
        when "open" then "open"
        when "scheduled", "in_payroll" then "routed_to_next_period"
        when "settled" then "settled"
        when "not_payable" then "not_payable"
        when "superseded" then "superseded"
        else "open"
        end
        excluded_flag = obligation_status.in?(%w[not_payable superseded])

        obligation_candidates << build_obligation_candidate(
          ctx,
          item: item,
          obligation_kind: "open_settlement_case",
          obligation_status: obligation_status,
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          target_pay_period: target_pay_period,
          work_period_start: start_date,
          work_period_end: end_date,
          original_work_date: parse_date(payload["original_work_date"]),
          action_due_on: parse_date(payload["action_due_on"]),
          destination_kind: payload["destination_kind"].presence,
          hours: parse_decimal(payload["held_total_hours"]),
          amount_cents: parse_integer(payload["amount_cents"]),
          source_embedded_checksum: valid_sha256_or_nil(origin_batch_payload["checksum"]),
          excluded: excluded_flag,
          exclusion_reason: excluded_flag ? "settlement_case_#{obligation_status}" : nil,
          checksum_reasons: item[:checksum_reasons],
          evidence_summary: {
            public_id: payload["public_id"],
            source_status: case_status,
            origin_reason: payload["origin_reason"],
            source_time_entry_id: payload["source_time_entry_id"]&.to_s,
            origin_batch_public_id: origin_batch_payload["public_id"],
            destination_kind: payload["destination_kind"],
            target_external_pay_period_id: payload["target_external_pay_period_id"],
            resolution_note: payload["resolution_note"],
            resolved_at: payload["resolved_at"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_payment_attestation", []).each do |item|
        payload = item[:payload]
        next unless payload["status"].to_s == "pending_evidence"

        source_worker_id = extract_id(payload["user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        work_date = parse_date(payload["work_date"])

        obligation_candidates << build_obligation_candidate(
          ctx,
          item: item,
          obligation_kind: "pending_payment_attestation",
          obligation_status: "pending_evidence",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: nil,
          target_pay_period: nil,
          work_period_start: work_date,
          work_period_end: work_date,
          original_work_date: work_date,
          action_due_on: nil,
          destination_kind: nil,
          hours: parse_decimal(payload["hours"]),
          amount_cents: parse_integer(payload["amount_cents"]),
          checksum_reasons: item[:checksum_reasons],
          evidence_summary: {
            source_time_entry_id: payload["time_entry_id"]&.to_s,
            work_date: payload["work_date"],
            hours: payload["hours"]&.to_s,
            reason: payload["reason"],
            attested_at: payload["attested_at"]
          }.compact
        )
      end

      ctx[:parsed].fetch("payroll_manual_allocation", []).each do |item|
        payload = item[:payload]
        next unless payload["status"].to_s == "committed"

        source_worker_id = extract_id(payload["user_id"]) || ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
        employee_id, worker_reason = resolve_employee(ctx, source_worker_id)
        work_date = parse_date(payload["work_date"])
        pay_period = resolve_pay_period(ctx, external_id: payload["external_pay_period_id"])
        regular = parse_decimal(payload["regular_hours"]) || BigDecimal("0")
        overtime = parse_decimal(payload["overtime_hours"]) || BigDecimal("0")

        obligation_candidates << build_obligation_candidate(
          ctx,
          item: item,
          obligation_kind: "unissued_manual_allocation",
          obligation_status: "committed_unissued",
          source_worker_id: source_worker_id,
          employee_id: employee_id,
          worker_reason: worker_reason,
          pay_period: pay_period,
          target_pay_period: nil,
          work_period_start: pay_period&.start_date || work_date,
          work_period_end: pay_period&.end_date || work_date,
          original_work_date: work_date,
          action_due_on: parse_date(payload["pay_date"]),
          destination_kind: nil,
          hours: regular + overtime,
          amount_cents: parse_integer(payload["amount_cents"]),
          checksum_reasons: item[:checksum_reasons],
          evidence_summary: {
            source_time_entry_id: payload["time_entry_id"]&.to_s,
            external_pay_period_id: payload["external_pay_period_id"],
            external_payroll_item_id: payload["external_payroll_item_id"],
            regular_hours: payload["regular_hours"]&.to_s,
            overtime_hours: payload["overtime_hours"]&.to_s,
            payment_method: payload["payment_method"],
            payment_reference: payload["payment_reference"],
            reason: payload["reason"]
          }.compact
        )
      end
    end

    def build_statement_candidate(
      ctx,
      item:,
      record_kind:,
      source_worker_id:,
      employee_id:,
      worker_reason:,
      pay_period:,
      work_period_start:,
      work_period_end:,
      pay_date:,
      source_batch_public_id: nil,
      artifact_reference: nil,
      source_embedded_checksum: nil,
      excluded: false,
      exclusion_reason: nil,
      checksum_reasons: [],
      summary_evidence: {}
    )
      record = item[:record]
      source_record_id = "#{record.record_type}:#{record.source_id}"
      existing = ctx[:existing_statements][[ record_kind, source_record_id ]]

      reasons = checksum_reasons.dup
      if existing
        if !ActiveSupport::SecurityUtils.secure_compare(existing.original_checksum, item[:original_checksum])
          reasons << "existing_original_checksum_conflict"
        end
        if existing.source_embedded_checksum.present? && source_embedded_checksum.present? &&
            !ActiveSupport::SecurityUtils.secure_compare(existing.source_embedded_checksum, source_embedded_checksum)
          reasons << "existing_embedded_checksum_conflict"
        end
      end

      checksum_status, disposition, reconciliation_status, disposition_reason = resolve_dispositions(
        checksum_reasons: reasons,
        source_worker_id: source_worker_id,
        employee_id: employee_id,
        worker_reason: worker_reason,
        excluded: excluded,
        exclusion_reason: exclusion_reason
      )

      final_summary = summary_evidence.deep_stringify_keys
      if reasons.any?
        final_summary["checksum_mismatch_reasons"] = reasons.uniq
        if existing && existing.original_checksum != item[:original_checksum]
          final_summary["checksum_conflict"] = {
            "preserved_original_checksum" => existing.original_checksum,
            "incoming_checksum" => item[:original_checksum]
          }
        end
      end

      {
        record_kind: record_kind,
        source_record_type: record.record_type,
        source_record_id: source_record_id,
        raw_source_id: record.source_id,
        snapshot_record_id: record.id,
        source_worker_id: source_worker_id,
        employee_id: employee_id,
        pay_period_id: pay_period&.id,
        work_period_start: work_period_start,
        work_period_end: work_period_end,
        pay_date: pay_date,
        source_batch_public_id: source_batch_public_id,
        artifact_reference: artifact_reference,
        original_checksum: existing ? existing.original_checksum : item[:original_checksum],
        source_embedded_checksum: existing&.source_embedded_checksum || source_embedded_checksum,
        recomputed_checksum: item[:recomputed_checksum],
        checksum_status: checksum_status,
        disposition: disposition,
        reconciliation_status: reconciliation_status,
        disposition_reason: disposition_reason,
        summary_evidence: final_summary,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing
      }
    end

    def build_obligation_candidate(
      ctx,
      item:,
      obligation_kind:,
      obligation_status:,
      source_worker_id:,
      employee_id:,
      worker_reason:,
      pay_period:,
      target_pay_period:,
      work_period_start:,
      work_period_end:,
      original_work_date:,
      action_due_on:,
      destination_kind:,
      hours:,
      amount_cents:,
      source_embedded_checksum: nil,
      excluded: false,
      exclusion_reason: nil,
      checksum_reasons: [],
      evidence_summary: {}
    )
      record = item[:record]
      source_record_id = "#{record.record_type}:#{record.source_id}"
      existing = ctx[:existing_obligations][source_record_id]

      reasons = checksum_reasons.dup
      if existing
        if !ActiveSupport::SecurityUtils.secure_compare(existing.original_checksum, item[:original_checksum])
          reasons << "existing_original_checksum_conflict"
        end
        if existing.source_embedded_checksum.present? && source_embedded_checksum.present? &&
            !ActiveSupport::SecurityUtils.secure_compare(existing.source_embedded_checksum, source_embedded_checksum)
          reasons << "existing_embedded_checksum_conflict"
        end
      end

      checksum_status, disposition, reconciliation_status, disposition_reason = resolve_dispositions(
        checksum_reasons: reasons,
        source_worker_id: source_worker_id,
        employee_id: employee_id,
        worker_reason: worker_reason,
        excluded: excluded,
        exclusion_reason: exclusion_reason
      )

      final_summary = evidence_summary.deep_stringify_keys
      if reasons.any?
        final_summary["checksum_mismatch_reasons"] = reasons.uniq
        if existing && existing.original_checksum != item[:original_checksum]
          final_summary["checksum_conflict"] = {
            "preserved_original_checksum" => existing.original_checksum,
            "incoming_checksum" => item[:original_checksum]
          }
        end
      end

      {
        obligation_kind: obligation_kind,
        obligation_status: obligation_status,
        source_record_type: record.record_type,
        source_record_id: source_record_id,
        raw_source_id: record.source_id,
        snapshot_record_id: record.id,
        source_worker_id: source_worker_id,
        employee_id: employee_id,
        pay_period_id: pay_period&.id,
        target_pay_period_id: target_pay_period&.id,
        work_period_start: work_period_start,
        work_period_end: work_period_end,
        original_work_date: original_work_date,
        action_due_on: action_due_on,
        destination_kind: destination_kind,
        hours: hours,
        amount_cents: amount_cents,
        original_checksum: existing ? existing.original_checksum : item[:original_checksum],
        source_embedded_checksum: existing&.source_embedded_checksum || source_embedded_checksum,
        recomputed_checksum: item[:recomputed_checksum],
        checksum_status: checksum_status,
        disposition: disposition,
        reconciliation_status: reconciliation_status,
        disposition_reason: disposition_reason,
        evidence_summary: final_summary,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing
      }
    end

    def resolve_dispositions(checksum_reasons:, source_worker_id:, employee_id:, worker_reason:, excluded:, exclusion_reason:)
      if checksum_reasons.any?
        return [ "mismatch", "checksum_mismatch", "checksum_mismatch", checksum_reasons.uniq.join(", ") ]
      end

      if source_worker_id.present? && employee_id.nil?
        return [ "verified", "unresolved_employee", "pending_review", worker_reason || "worker_mapping_missing" ]
      end

      if excluded
        return [ "verified", "excluded", "reconciled", exclusion_reason ]
      end

      [ "verified", "converted", "reconciled", nil ]
    end

    def persist_plan!(company, snapshot, plan, reconciled_at)
      outcomes = { created: 0, preserved: 0, updated: 0 }

      plan[:statement_records].each do |candidate|
        existing = candidate[:existing]
        attrs = candidate.except(:existing).merge(
          company_id: company.id,
          external_workforce_snapshot_id: snapshot.id,
          source_system: snapshot.source_system,
          reconciled_at: reconciled_at
        )

        if existing
          mutable_attrs = attrs.slice(
            :external_workforce_snapshot_id, :snapshot_record_id, :source_worker_id,
            :employee_id, :pay_period_id, :work_period_start, :work_period_end, :pay_date,
            :source_batch_public_id, :artifact_reference, :source_embedded_checksum,
            :recomputed_checksum, :checksum_status, :disposition, :reconciliation_status,
            :disposition_reason, :summary_evidence
          )
          if meaningful_change?(existing, mutable_attrs)
            existing.update!(mutable_attrs.merge(reconciled_at: reconciled_at))
            outcomes[:updated] += 1
          else
            outcomes[:preserved] += 1
          end
        else
          ExternalWorkforceStatementRecord.create!(attrs)
          outcomes[:created] += 1
        end
      end

      plan[:obligations].each do |candidate|
        existing = candidate[:existing]
        attrs = candidate.except(:existing).merge(
          company_id: company.id,
          external_workforce_snapshot_id: snapshot.id,
          source_system: snapshot.source_system,
          reconciled_at: reconciled_at
        )

        if existing
          mutable_attrs = attrs.slice(
            :external_workforce_snapshot_id, :snapshot_record_id, :obligation_kind, :obligation_status,
            :source_worker_id, :employee_id, :pay_period_id, :target_pay_period_id,
            :work_period_start, :work_period_end, :original_work_date, :action_due_on,
            :destination_kind, :hours, :amount_cents, :source_embedded_checksum,
            :recomputed_checksum, :checksum_status, :disposition, :reconciliation_status,
            :disposition_reason, :evidence_summary
          )
          if meaningful_change?(existing, mutable_attrs)
            existing.update!(mutable_attrs.merge(reconciled_at: reconciled_at))
            outcomes[:updated] += 1
          else
            outcomes[:preserved] += 1
          end
        else
          ExternalWorkforcePayrollObligation.create!(attrs)
          outcomes[:created] += 1
        end
      end

      outcomes
    end

    def meaningful_change?(existing, mutable_attrs)
      # Ignore snapshot_id/snapshot_record_id churn if the business evidence,
      # mapping, disposition, and checksum status are completely identical.
      comparable_keys = mutable_attrs.keys - %i[external_workforce_snapshot_id snapshot_record_id]
      comparable_keys.any? do |key|
        current_val = existing.public_send(key)
        next_val = mutable_attrs[key]
        if current_val.is_a?(BigDecimal) || next_val.is_a?(BigDecimal)
          current_val.to_d != next_val.to_d
        else
          current_val != next_val
        end
      end
    end

    def verify_batch_checksum(ctx, payload, base_reasons)
      reasons = base_reasons.dup
      declared = payload["checksum"].to_s
      embedded = valid_sha256_or_nil(declared)

      if declared.present? && embedded.nil?
        reasons << "batch_checksum_format_invalid"
      elsif embedded.present?
        inner = payload["payload"]
        if inner.is_a?(Hash) && inner.any?
          computed_inner = Contract.sha256(Contract.canonical_json(inner))
          reasons << "batch_payload_checksum_mismatch" unless ActiveSupport::SecurityUtils.secure_compare(embedded, computed_inner)
        end

        existing_import = ctx[:imports_by_batch_id][payload["public_id"].to_s]
        if existing_import&.external_batch_checksum.present? &&
            !ActiveSupport::SecurityUtils.secure_compare(embedded, existing_import.external_batch_checksum)
          reasons << "cornerstone_import_checksum_mismatch"
        end
      end

      [ embedded, reasons ]
    rescue Error
      [ embedded, reasons + [ "batch_payload_not_canonical" ] ]
    end

    def enrich_statement_pay_summary!(ctx, summary, payload:, employee_id:, pay_period:)
      # Preserve any summary figures carried directly in the snapshot payload.
      %w[gross_pay_cents net_pay_cents total_hours regular_hours overtime_hours].each do |key|
        summary[key.to_sym] = payload[key] if payload.key?(key) && !payload[key].nil?
      end

      # Read-only provenance enrichment from linked Cornerstone payroll_item if present.
      return unless employee_id && pay_period

      payroll_item = ctx[:payroll_items_by_emp_period][[ employee_id, pay_period.id ]]
      return unless payroll_item

      summary[:linked_payroll_item_id] = payroll_item.id
      summary[:linked_pay_period_id] = pay_period.id
      summary[:linked_pay_period_status] = pay_period.status
      summary[:gross_pay] ||= payroll_item.gross_pay&.to_s("F")
      summary[:net_pay] ||= payroll_item.net_pay&.to_s("F")
      summary[:hours_worked] ||= payroll_item.hours_worked&.to_s("F")
      summary[:overtime_hours] ||= payroll_item.overtime_hours&.to_s("F")
      summary[:payroll_item_voided] = payroll_item.voided
    end

    def resolve_employee(ctx, source_worker_id)
      return [ nil, nil ] if source_worker_id.blank?

      mapping = ctx[:mappings_by_worker_id][source_worker_id]
      return [ nil, "worker_mapping_missing" ] unless mapping
      return [ mapping.employee_id, nil ] if mapping.disposition == "matched" && mapping.employee_id.present?

      [ nil, "worker_mapping_#{mapping.disposition}" ]
    end

    def resolve_entry_event_worker_id(ctx, payload)
      uid = extract_id(payload["source_user_id"])
      return uid if uid.present?

      by_uuid = ctx[:worker_id_by_uuid][payload["source_user_uuid"].to_s]
      return by_uuid if by_uuid.present?

      time_entry_id = payload["source_time_entry_id"]&.to_s
      return nil if time_entry_id.blank?

      matching_entry = ctx[:batch_entries_by_id].values.find do |entry|
        entry[:payload]["payroll_batch_id"].to_s == payload["payroll_batch_id"].to_s &&
          entry[:payload]["source_time_entry_id"].to_s == time_entry_id
      end
      extract_id(matching_entry&.dig(:payload, "source_user_id"))
    end

    def resolve_pay_period(ctx, external_id: nil, start_date: nil, end_date: nil)
      if external_id.present?
        matched = ctx[:pay_periods_by_id][external_id.to_s]
        return matched if matched
      end
      if start_date && end_date
        ctx[:pay_periods_by_dates][[ start_date, end_date ]]
      end
    end

    def summarize_plan(snapshot, plan, apply:, outcomes: nil)
      all_items = plan[:statement_records] + plan[:obligations]
      by_kind = plan[:statement_records].group_by { |c| c[:record_kind] }.transform_values(&:size).sort.to_h
      obligations_by_kind = plan[:obligations].group_by { |c| c[:obligation_kind] }.transform_values(&:size).sort.to_h
      by_disposition = all_items.group_by { |c| c[:disposition] }.transform_values(&:size).sort.to_h
      verified_count = all_items.count { |c| c[:checksum_status] == "verified" }
      mismatch_count = all_items.count { |c| c[:checksum_status] == "mismatch" }
      open_obligations_count = plan[:obligations].count { |c| c[:obligation_status].in?(ExternalWorkforcePayrollObligation::OPEN_STATUSES) }

      preview_outcomes = outcomes || {
        created: all_items.count { |c| c[:existing].nil? },
        preserved: all_items.count { |c| c[:existing].present? && !preview_would_update?(c) },
        updated: all_items.count { |c| c[:existing].present? && preview_would_update?(c) }
      }

      {
        apply: apply,
        snapshot_id: snapshot.id,
        snapshot_key: snapshot.snapshot_key,
        source_system: snapshot.source_system,
        payment_authority: false,
        read_only_evidence: true,
        outcomes: preview_outcomes,
        counts: {
          total: all_items.size,
          statement_records: plan[:statement_records].size,
          obligations: plan[:obligations].size,
          open_obligations: open_obligations_count,
          statement_records_by_kind: by_kind,
          obligations_by_kind: obligations_by_kind,
          by_disposition: by_disposition
        },
        checksum_summary: {
          verified: verified_count,
          mismatch: mismatch_count
        },
        mismatches: all_items.select { |c| c[:checksum_status] == "mismatch" }.first(50).map do |c|
          {
            source_record_id: c[:source_record_id],
            kind: c[:record_kind] || c[:obligation_kind],
            original_checksum: c[:original_checksum],
            recomputed_checksum: c[:recomputed_checksum],
            reason: c[:disposition_reason]
          }
        end
      }
    end

    def preview_would_update?(candidate)
      existing = candidate[:existing]
      return false unless existing

      comparable = if candidate.key?(:record_kind)
        candidate.slice(
          :source_worker_id, :employee_id, :pay_period_id, :work_period_start, :work_period_end,
          :pay_date, :source_batch_public_id, :artifact_reference, :source_embedded_checksum,
          :recomputed_checksum, :checksum_status, :disposition, :reconciliation_status,
          :disposition_reason, :summary_evidence
        )
      else
        candidate.slice(
          :obligation_kind, :obligation_status, :source_worker_id, :employee_id, :pay_period_id,
          :target_pay_period_id, :work_period_start, :work_period_end, :original_work_date,
          :action_due_on, :destination_kind, :hours, :amount_cents, :source_embedded_checksum,
          :recomputed_checksum, :checksum_status, :disposition, :reconciliation_status,
          :disposition_reason, :evidence_summary
        )
      end
      meaningful_change?(existing, comparable)
    end

    def extract_id(value)
      text = value.to_s.strip
      text.presence
    end

    def valid_sha256_or_nil(value)
      text = value.to_s.strip
      text.match?(SHA256_REGEX) ? text : nil
    end

    def parse_date(value)
      return nil if value.blank?

      Date.iso8601(value.to_s.slice(0, 10))
    rescue Date::Error
      nil
    end

    def parse_decimal(value)
      return nil if value.nil? || value.to_s.strip.empty?

      BigDecimal(value.to_s)
    rescue ArgumentError
      nil
    end

    def parse_integer(value)
      return nil if value.nil? || value.to_s.strip.empty?

      Integer(value, 10)
    rescue ArgumentError, TypeError
      nil
    end
  end
end
