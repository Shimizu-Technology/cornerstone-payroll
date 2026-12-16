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
    DECIMAL_STRING_REGEX = /\A-?\d+\.\d+\z/
    NUMERIC_STRING_REGEX = /\A-?\d+(?:\.\d+)?\z/
    # The same numbers as an exporter may render AIRE's Floats: plain digits,
    # or BigDecimal#to_s scientific form ("0.375e2").
    AIRE_NUMERIC_TEXT_REGEX = /\A-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\z/
    AIRE_DECIMAL_TEXT_REGEX = /\A-?\d+\.\d+(?:[eE][+-]?\d+)?\z/
    INVALID_BATCH_PAYLOAD = Object.new.freeze
    class LossyNumber < StandardError; end

    # Keys serialized as Ruby Floats by AIRE's Payroll::BatchBuilder +
    # Payroll::CanonicalPayload (via BigDecimal#to_f), which p3.12 exports
    # as decimal strings so no floats enter snapshot bundles.
    AIRE_BATCH_FLOAT_KEYS = %w[
      total_hours
      regular_hours
      overtime_hours
      held_total_hours
      held_regular_hours
      held_overtime_hours
      hours
      weekly_threshold_hours
      daily_threshold_hours
      daily_cumulative_before
      daily_cumulative_after
      weekly_cumulative_before
      weekly_cumulative_after
    ].freeze

    AIRE_STRING_VERSION_KEYS = %w[
      schema_version
      contract_version
      allocation_contract_version
      version
    ].freeze

    COMMON_MUTABLE_METADATA_KEYS = %w[updated_at lock_version].freeze

    MUTABLE_FIELDS_BY_RECORD_TYPE = {
      "pay_document_item" => %w[download_count last_downloaded_at],
      "pay_document_delivery" => %w[email_status emailed_at email_error revoked_at expires_at former_staff_access],
      "pay_document_request" => %w[status resolved_at resolved_by_id resolution_note],
      "payroll_settlement_case" => %w[
        status destination_kind target_payroll_calendar_period_id target_external_pay_period_id
        action_due_on owner_role resolution_note resolved_at resolved_by_id
      ],
      "payroll_manual_allocation" => %w[
        status issued_at voided_at payment_cancelled_at payment_method payment_reference
        external_pay_period_id external_payroll_item_id pay_date reason
      ],
      "payroll_payment_attestation" => %w[
        status resolved_at retracted_at resolution_reason retraction_reason resolution_evidence
      ]
    }.freeze

    ALLOWED_EMAIL_STATUS_TRANSITIONS = {
      "pending" => %w[pending queued sent delivered failed bounced],
      "queued" => %w[queued sent delivered failed bounced],
      "sent" => %w[sent delivered bounced],
      "delivered" => %w[delivered],
      "failed" => %w[failed pending queued sent delivered bounced],
      "bounced" => %w[bounced]
    }.freeze

    ALLOWED_STATUS_TRANSITIONS = {
      "pay_document_request" => {
        "open" => %w[open fulfilled dismissed],
        "fulfilled" => %w[fulfilled],
        "settled" => %w[fulfilled],
        "dismissed" => %w[dismissed],
        "superseded" => %w[dismissed]
      },
      "payroll_settlement_case" => {
        "open" => %w[open scheduled in_payroll settled not_payable superseded],
        "scheduled" => %w[scheduled in_payroll settled not_payable superseded],
        "in_payroll" => %w[scheduled in_payroll settled not_payable superseded],
        "routed_to_next_period" => %w[scheduled in_payroll settled not_payable superseded],
        "settled" => %w[settled],
        "not_payable" => %w[not_payable],
        "superseded" => %w[superseded]
      },
      "payroll_manual_allocation" => {
        "committed" => %w[committed issued voided],
        "committed_unissued" => %w[committed issued voided],
        "issued" => %w[issued voided],
        "settled" => %w[issued voided],
        "voided" => %w[voided],
        "superseded" => %w[voided]
      },
      "payroll_payment_attestation" => {
        "pending_evidence" => %w[pending_evidence resolved retracted],
        "resolved" => %w[resolved retracted],
        "settled" => %w[resolved retracted],
        "retracted" => %w[retracted],
        "superseded" => %w[retracted]
      }
    }.freeze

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
            stale_snapshot_ignored: summary[:stale_snapshot_ignored],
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
            stale_snapshot_ignored: summary[:stale_snapshot_ignored],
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
      build_receipts(context, statement_candidates, obligation_candidates)
      build_exclusions(context, statement_candidates, obligation_candidates)
      build_late_corrections(context, statement_candidates)
      build_obligations(context, obligation_candidates)

      stale_skipped_obligations, active_obligations = obligation_candidates.partition { |c| c[:stale_skipped] }

      {
        statement_records: statement_candidates,
        obligations: active_obligations,
        stale_skipped_obligations: stale_skipped_obligations,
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
        .select(:id, :pay_period_id, :external_batch_id, :external_batch_checksum, :status, :raw_payload)
        .index_by(&:external_batch_id)

      calendar_by_id = parsed_by_type.fetch("payroll_calendar_period", []).index_by { |item| item[:record].source_id }
      calendar_by_batch_id = parsed_by_type.fetch("payroll_calendar_period", [])
        .each_with_object({}) do |item, map|
          batch_id = item[:payload]["payroll_batch_id"]
          map[batch_id.to_s] = item if batch_id.present?
        end

      batches_by_id = parsed_by_type.fetch("payroll_batch", []).index_by { |item| item[:record].source_id }
      batch_entries_by_id = parsed_by_type.fetch("payroll_batch_entry", []).index_by { |item| item[:record].source_id }
      batch_entries_by_batch_and_time_entry = {}
      carryover_or_correction_by_time_entry_id = Hash.new { |h, k| h[k] = [] }
      parsed_by_type.fetch("payroll_batch_entry", []).each do |entry|
        entry_payload = entry[:payload]
        time_entry_id = extract_id(entry_payload["source_time_entry_id"])
        if time_entry_id.present?
          key = [ entry_payload["payroll_batch_id"].to_s, time_entry_id ]
          batch_entries_by_batch_and_time_entry[key] ||= entry
          if entry_payload["source_kind"].to_s.in?(%w[carryover correction])
            carryover_or_correction_by_time_entry_id[time_entry_id] << entry
          end
        end
      end

      manual_allocation_time_entry_ids = parsed_by_type.fetch("payroll_manual_allocation", []).filter_map do |item|
        next if item[:payload]["status"].to_s == "voided"

        extract_id(item[:payload]["time_entry_id"] || item[:payload]["source_time_entry_id"])
      end.to_set

      attestation_time_entry_ids = parsed_by_type.fetch("payroll_payment_attestation", []).filter_map do |item|
        next unless item[:payload]["status"].to_s.in?(%w[pending_evidence resolved])

        extract_id(item[:payload]["time_entry_id"] || item[:payload]["source_time_entry_id"])
      end.to_set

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

      existing_statements_by_source = existing_statements.values
        .group_by { |row| [ row.source_record_type, row.source_record_id ] }

      existing_obligations = ExternalWorkforcePayrollObligation
        .where(company_id: company.id, source_system: snapshot.source_system)
        .index_by(&:source_record_id)

      converted_snapshot_ids = ExternalWorkforceStatementImport
        .where(
          company_id: company.id,
          source_system: snapshot.source_system,
          status: %w[completed completed_with_mismatches]
        )
        .distinct
        .pluck(:external_workforce_snapshot_id)

      existing_rows = existing_statements.values + existing_obligations.values
      existing_snapshot_record_ids = existing_rows.map(&:snapshot_record_id).uniq
      existing_snapshot_records = if existing_snapshot_record_ids.any?
        ExternalWorkforceSnapshotRecord
          .where(company_id: company.id, id: existing_snapshot_record_ids)
          .index_by(&:id)
      else
        {}
      end

      referenced_snapshot_ids = [ snapshot.id ] + converted_snapshot_ids
      existing_rows.each do |row|
        referenced_snapshot_ids << row.external_workforce_snapshot_id
        evidence = row_evidence_hash(row)
        conflict_snap_id = parse_integer(evidence.dig("checksum_conflict", "conflicting_snapshot_id"))
        latest_snap_id = parse_integer(evidence.dig("reconciliation_metadata", "latest_snapshot_id"))
        referenced_snapshot_ids << conflict_snap_id if conflict_snap_id
        referenced_snapshot_ids << latest_snap_id if latest_snap_id
      end
      snapshots_by_id = ExternalWorkforceSnapshot
        .where(company_id: company.id, id: referenced_snapshot_ids.uniq)
        .index_by(&:id)
      snapshots_by_id[snapshot.id] ||= snapshot
      snapshot_order_keys = snapshots_by_id.transform_values { |snap| compute_snapshot_order_key(snap) }
      latest_converted_snapshot_order_key = converted_snapshot_ids
        .filter_map { |id| snapshot_order_keys[id] }
        .max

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
        batch_checksum_status_by_id: {},
        batch_entries_by_id: batch_entries_by_id,
        batch_entries_by_batch_and_time_entry: batch_entries_by_batch_and_time_entry,
        carryover_or_correction_by_time_entry_id: carryover_or_correction_by_time_entry_id,
        manual_allocation_time_entry_ids: manual_allocation_time_entry_ids,
        attestation_time_entry_ids: attestation_time_entry_ids,
        deliveries_by_id: deliveries_by_id,
        downloads_by_item_id: downloads_by_item_id,
        items_by_delivery_id: items_by_delivery_id,
        settlement_exclusion_ids: settlement_exclusion_ids,
        payroll_items_by_emp_period: payroll_items_by_emp_period,
        existing_statements: existing_statements,
        existing_statements_by_source: existing_statements_by_source,
        existing_obligations: existing_obligations,
        existing_snapshot_records: existing_snapshot_records,
        snapshots_by_id: snapshots_by_id,
        snapshot_order_keys: snapshot_order_keys,
        latest_converted_snapshot_order_key: latest_converted_snapshot_order_key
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
          pending_review_reason: delivery ? nil : "missing_parent_pay_document_delivery",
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

          # Close any previously open statement-request obligation when AIRE fulfills or dismisses it.
          if ctx[:existing_obligations]["pay_document_request:#{item[:record].source_id}"]
            obligation_candidates << build_obligation_candidate(
              ctx,
              item: item,
              obligation_kind: "open_statement_request",
              obligation_status: excluded_flag ? "superseded" : "settled",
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
              excluded: excluded_flag,
              exclusion_reason: excluded_flag ? "statement_request_dismissed" : nil,
              checksum_reasons: item[:checksum_reasons],
              evidence_summary: {
                request_source: payload["source"],
                document_kind: payload["document_kind"],
                scope: payload["scope"],
                document_reference: payload["document_reference"],
                document_date: pay_date&.iso8601,
                year: payload["year"],
                recipient_kind: payload["recipient_kind"],
                status: status,
                resolved_at: payload["resolved_at"],
                resolution_note: payload["resolution_note"]
              }.compact
            )
          end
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

        embedded_checksum, checksum_reasons, batch_verification = verify_batch_checksum(ctx, payload, item[:checksum_reasons])

        batch_candidate = build_statement_candidate(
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
            external_pay_period_id: cal_payload["external_pay_period_id"],
            batch_checksum_verification: batch_verification
          }.compact
        )
        ctx[:batch_checksum_status_by_id][item[:record].source_id] = batch_candidate[:checksum_status]
        statement_candidates << batch_candidate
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
          pending_review_reason: batch ? nil : "missing_parent_payroll_batch",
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

    def build_receipts(ctx, statement_candidates, obligation_candidates)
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
          pending_review_reason: batch ? nil : "missing_parent_payroll_batch",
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
          pending_review_reason: batch ? nil : "missing_parent_payroll_batch",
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
            payment_cancelled_at: payload["payment_cancelled_at"],
            reason: payload["reason"]
          }.compact
        )

        # Close any previously open unissued_manual_allocation obligation when AIRE issues or voids it.
        if ctx[:existing_obligations]["payroll_manual_allocation:#{item[:record].source_id}"]
          regular = parse_decimal(payload["regular_hours"]) || BigDecimal("0")
          overtime = parse_decimal(payload["overtime_hours"]) || BigDecimal("0")
          obligation_candidates << build_obligation_candidate(
            ctx,
            item: item,
            obligation_kind: "unissued_manual_allocation",
            obligation_status: excluded_flag ? "superseded" : "settled",
            source_worker_id: source_worker_id,
            employee_id: employee_id,
            worker_reason: worker_reason,
            pay_period: pay_period,
            target_pay_period: nil,
            work_period_start: pay_period&.start_date || work_date,
            work_period_end: pay_period&.end_date || work_date,
            original_work_date: work_date,
            action_due_on: pay_date,
            destination_kind: nil,
            hours: regular + overtime,
            amount_cents: parse_integer(payload["amount_cents"]),
            excluded: excluded_flag,
            exclusion_reason: excluded_flag ? "manual_allocation_voided" : nil,
            checksum_reasons: item[:checksum_reasons],
            evidence_summary: {
              source_time_entry_id: payload["time_entry_id"]&.to_s,
              status: status,
              external_pay_period_id: payload["external_pay_period_id"],
              external_payroll_item_id: payload["external_payroll_item_id"],
              regular_hours: payload["regular_hours"]&.to_s,
              overtime_hours: payload["overtime_hours"]&.to_s,
              payment_method: payload["payment_method"],
              payment_reference: payload["payment_reference"],
              issued_at: payload["issued_at"],
              voided_at: payload["voided_at"],
              payment_cancelled_at: payload["payment_cancelled_at"],
              reason: payload["reason"]
            }.compact
          )
        end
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

        # Close any previously open pending_payment_attestation obligation when AIRE resolves or retracts it.
        if ctx[:existing_obligations]["payroll_payment_attestation:#{item[:record].source_id}"]
          obligation_candidates << build_obligation_candidate(
            ctx,
            item: item,
            obligation_kind: "pending_payment_attestation",
            obligation_status: excluded_flag ? "superseded" : "settled",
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
            source_embedded_checksum: valid_sha256_or_nil(fingerprint),
            excluded: excluded_flag,
            exclusion_reason: excluded_flag ? "payment_attestation_retracted" : nil,
            checksum_reasons: checksum_reasons,
            evidence_summary: {
              source_time_entry_id: payload["time_entry_id"]&.to_s,
              status: status,
              work_date: payload["work_date"],
              hours: payload["hours"]&.to_s,
              reason: payload["reason"],
              attested_at: payload["attested_at"],
              resolved_at: payload["resolved_at"],
              retracted_at: payload["retracted_at"],
              resolution_reason: payload["resolution_reason"],
              retraction_reason: payload["retraction_reason"]
            }.compact
          )
        end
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
          pending_review_reason: calendar ? nil : "missing_parent_payroll_calendar_period",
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
          pending_review_reason: batch ? nil : "missing_parent_payroll_batch",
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

        # Skip creating an excluded_hours_obligation when a settlement case,
        # later carryover/correction entry, manual allocation, or active/resolved
        # attestation already covers the same source_time_entry_id. Otherwise
        # surface it as pending_review (not confirmed open) with payment_authority: false.
        held_hours = parse_decimal(payload["held_total_hours"])
        time_entry_id = extract_id(payload["source_time_entry_id"])
        covered = ctx[:settlement_exclusion_ids].include?(item[:record].source_id) ||
          exclusion_covered_by_followup?(ctx, time_entry_id: time_entry_id, exclusion_batch: batch)

        if covered
          if ctx[:existing_obligations]["payroll_batch_exclusion:#{item[:record].source_id}"]
            obligation_candidates << build_obligation_candidate(
              ctx,
              item: item,
              obligation_kind: "excluded_hours_obligation",
              obligation_status: "superseded",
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
              excluded: true,
              exclusion_reason: "excluded_hours_covered_by_followup",
              checksum_reasons: item[:checksum_reasons],
              evidence_summary: {
                reason: payload["reason"],
                source_time_entry_id: time_entry_id,
                held_total_hours: payload["held_total_hours"]&.to_s,
                held_regular_hours: payload["held_regular_hours"]&.to_s,
                held_overtime_hours: payload["held_overtime_hours"]&.to_s,
                first_excluded_batch_public_id: payload["first_excluded_batch_public_id"],
                batch_public_id: batch_payload["public_id"]
              }.compact
            )
          end
          next
        end
        next unless held_hours&.positive?

        obligation_candidates << build_obligation_candidate(
          ctx,
          item: item,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "pending_review",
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
          pending_review_reason: batch ? "held_hours_exclusion_pending_review" : "missing_parent_payroll_batch",
          checksum_reasons: item[:checksum_reasons],
          evidence_summary: {
            reason: payload["reason"],
            source_time_entry_id: time_entry_id,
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
        if request_digest.present? && embedded_checksum.nil?
          checksum_reasons << "correction_request_digest_invalid"
        elsif embedded_checksum.present? && !verify_correction_request_digest(payload["command"], embedded_checksum)
          checksum_reasons << "correction_request_digest_mismatch"
        end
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
          pending_review_reason: batch_entry ? nil : "missing_parent_payroll_batch_entry",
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
          pending_review_reason: batch ? nil : "missing_parent_payroll_batch",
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

        missing_parent = if payload["origin_payroll_calendar_period_id"].present? && calendar.nil?
          "missing_parent_payroll_calendar_period"
        elsif payload["payroll_batch_id"].present? && batch.nil?
          "missing_parent_payroll_batch"
        end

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
          pending_review_reason: missing_parent,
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
          pending_review_reason: (payload["origin_payroll_batch_id"].present? && origin_batch.nil?) ? "missing_parent_payroll_batch" : nil,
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
            payment_cancelled_at: payload["payment_cancelled_at"],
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
      pending_review_reason: nil,
      checksum_reasons: [],
      summary_evidence: {}
    )
      record = item[:record]
      source_record_id = "#{record.record_type}:#{record.source_id}"
      existing = ctx[:existing_statements][[ record_kind, source_record_id ]]

      if existing && stale_snapshot_for?(ctx, existing)
        return stale_statement_candidate(existing)
      end

      reasons = checksum_reasons.dup
      lifecycle_update = false
      if existing
        latest_checksum = existing_latest_checksum(existing)
        if !ActiveSupport::SecurityUtils.secure_compare(latest_checksum, item[:original_checksum])
          if legitimate_lifecycle_update?(ctx, existing: existing, item: item, incoming_summary: summary_evidence)
            lifecycle_update = true
          else
            reasons << "existing_original_checksum_conflict"
          end
        elsif existing.checksum_status == "mismatch" && existing.external_workforce_snapshot_id != ctx[:snapshot].id
          reasons << "existing_original_checksum_conflict"
        elsif record.record_type == "pay_document_item" &&
            !valid_email_status_transition?(existing.summary_evidence["email_status"], summary_evidence[:email_status])
          reasons << "existing_delivery_status_regression"
        elsif !valid_lifecycle_transition?(
          record.record_type,
          existing: existing,
          incoming_payload: item[:payload],
          incoming_summary: summary_evidence
        )
          reasons << "existing_lifecycle_regression"
        end
        if existing.source_embedded_checksum.present? && source_embedded_checksum.present? &&
            !ActiveSupport::SecurityUtils.secure_compare(existing.source_embedded_checksum, source_embedded_checksum)
          reasons << "existing_embedded_checksum_conflict"
        end
      end

      if existing && reasons.any?
        return conflict_statement_candidate(ctx, existing: existing, item: item, reasons: reasons)
      end

      checksum_status, disposition, reconciliation_status, disposition_reason = resolve_dispositions(
        checksum_reasons: reasons,
        source_worker_id: source_worker_id,
        employee_id: employee_id,
        worker_reason: worker_reason,
        excluded: excluded,
        exclusion_reason: exclusion_reason,
        pending_review_reason: pending_review_reason
      )

      final_summary = summary_evidence.deep_stringify_keys
      if existing && lifecycle_update
        final_summary["reconciliation_metadata"] = build_reconciliation_metadata(
          existing.summary_evidence,
          snapshot_id: ctx[:snapshot].id,
          snapshot_record_id: record.id,
          source_checksum: item[:original_checksum]
        )
      elsif existing && existing.summary_evidence["reconciliation_metadata"].is_a?(Hash)
        final_summary["reconciliation_metadata"] = existing.summary_evidence["reconciliation_metadata"].deep_dup
      end
      if reasons.any?
        final_summary["checksum_mismatch_reasons"] = reasons.uniq
      end

      {
        record_kind: record_kind,
        source_record_type: record.record_type,
        source_record_id: source_record_id,
        raw_source_id: record.source_id,
        external_workforce_snapshot_id: ctx[:snapshot].id,
        snapshot_record_id: existing ? existing.snapshot_record_id : record.id,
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
        recomputed_checksum: existing ? existing.recomputed_checksum : item[:recomputed_checksum],
        checksum_status: checksum_status,
        disposition: disposition,
        reconciliation_status: reconciliation_status,
        disposition_reason: disposition_reason,
        summary_evidence: final_summary,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing,
        stale_snapshot: false,
        conflict_preserve_evidence: false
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
      pending_review_reason: nil,
      checksum_reasons: [],
      evidence_summary: {}
    )
      record = item[:record]
      source_record_id = "#{record.record_type}:#{record.source_id}"
      existing = ctx[:existing_obligations][source_record_id]

      if existing && (stale_snapshot_for?(ctx, existing) || stale_against_converted_high_water?(ctx))
        return stale_obligation_candidate(existing)
      end

      if existing.nil? && (
        stale_against_existing_statement?(ctx, source_record_type: record.record_type, source_record_id: source_record_id) ||
        stale_against_converted_high_water?(ctx)
      )
        return stale_skipped_obligation_candidate(
          item: item,
          obligation_kind: obligation_kind,
          obligation_status: obligation_status,
          source_record_id: source_record_id
        )
      end

      reasons = checksum_reasons.dup
      lifecycle_update = false
      if existing
        latest_checksum = existing_latest_checksum(existing)
        if !ActiveSupport::SecurityUtils.secure_compare(latest_checksum, item[:original_checksum])
          if legitimate_lifecycle_update?(
            ctx,
            existing: existing,
            item: item,
            incoming_obligation_status: obligation_status,
            incoming_summary: evidence_summary
          )
            lifecycle_update = true
          else
            reasons << "existing_original_checksum_conflict"
          end
        elsif existing.checksum_status == "mismatch" && existing.external_workforce_snapshot_id != ctx[:snapshot].id
          reasons << "existing_original_checksum_conflict"
        elsif !valid_lifecycle_transition?(
          record.record_type,
          existing: existing,
          incoming_payload: item[:payload],
          incoming_obligation_status: obligation_status,
          incoming_summary: evidence_summary
        )
          reasons << "existing_lifecycle_regression"
        end
        if existing.source_embedded_checksum.present? && source_embedded_checksum.present? &&
            !ActiveSupport::SecurityUtils.secure_compare(existing.source_embedded_checksum, source_embedded_checksum)
          reasons << "existing_embedded_checksum_conflict"
        end
      end

      if existing && reasons.any?
        return conflict_obligation_candidate(ctx, existing: existing, item: item, reasons: reasons)
      end

      checksum_status, disposition, reconciliation_status, disposition_reason = resolve_dispositions(
        checksum_reasons: reasons,
        source_worker_id: source_worker_id,
        employee_id: employee_id,
        worker_reason: worker_reason,
        excluded: excluded,
        exclusion_reason: exclusion_reason,
        pending_review_reason: pending_review_reason
      )

      final_summary = evidence_summary.deep_stringify_keys
      if existing && lifecycle_update
        final_summary["reconciliation_metadata"] = build_reconciliation_metadata(
          existing.evidence_summary,
          snapshot_id: ctx[:snapshot].id,
          snapshot_record_id: record.id,
          source_checksum: item[:original_checksum]
        )
      elsif existing && existing.evidence_summary["reconciliation_metadata"].is_a?(Hash)
        final_summary["reconciliation_metadata"] = existing.evidence_summary["reconciliation_metadata"].deep_dup
      end
      if reasons.any?
        final_summary["checksum_mismatch_reasons"] = reasons.uniq
      end

      {
        obligation_kind: obligation_kind,
        obligation_status: obligation_status,
        source_record_type: record.record_type,
        source_record_id: source_record_id,
        raw_source_id: record.source_id,
        external_workforce_snapshot_id: ctx[:snapshot].id,
        snapshot_record_id: existing ? existing.snapshot_record_id : record.id,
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
        recomputed_checksum: existing ? existing.recomputed_checksum : item[:recomputed_checksum],
        checksum_status: checksum_status,
        disposition: disposition,
        reconciliation_status: reconciliation_status,
        disposition_reason: disposition_reason,
        evidence_summary: final_summary,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing,
        stale_snapshot: false,
        conflict_preserve_evidence: false
      }
    end

    def stale_statement_candidate(existing)
      {
        record_kind: existing.record_kind,
        source_record_type: existing.source_record_type,
        source_record_id: existing.source_record_id,
        raw_source_id: existing.raw_source_id,
        external_workforce_snapshot_id: existing.external_workforce_snapshot_id,
        snapshot_record_id: existing.snapshot_record_id,
        source_worker_id: existing.source_worker_id,
        employee_id: existing.employee_id,
        pay_period_id: existing.pay_period_id,
        work_period_start: existing.work_period_start,
        work_period_end: existing.work_period_end,
        pay_date: existing.pay_date,
        source_batch_public_id: existing.source_batch_public_id,
        artifact_reference: existing.artifact_reference,
        original_checksum: existing.original_checksum,
        source_embedded_checksum: existing.source_embedded_checksum,
        recomputed_checksum: existing.recomputed_checksum,
        checksum_status: existing.checksum_status,
        disposition: existing.disposition,
        reconciliation_status: existing.reconciliation_status,
        disposition_reason: existing.disposition_reason,
        summary_evidence: existing.summary_evidence.deep_dup,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing,
        stale_snapshot: true,
        conflict_preserve_evidence: false
      }
    end

    def stale_obligation_candidate(existing)
      {
        obligation_kind: existing.obligation_kind,
        obligation_status: existing.obligation_status,
        source_record_type: existing.source_record_type,
        source_record_id: existing.source_record_id,
        raw_source_id: existing.raw_source_id,
        external_workforce_snapshot_id: existing.external_workforce_snapshot_id,
        snapshot_record_id: existing.snapshot_record_id,
        source_worker_id: existing.source_worker_id,
        employee_id: existing.employee_id,
        pay_period_id: existing.pay_period_id,
        target_pay_period_id: existing.target_pay_period_id,
        work_period_start: existing.work_period_start,
        work_period_end: existing.work_period_end,
        original_work_date: existing.original_work_date,
        action_due_on: existing.action_due_on,
        destination_kind: existing.destination_kind,
        hours: existing.hours,
        amount_cents: existing.amount_cents,
        original_checksum: existing.original_checksum,
        source_embedded_checksum: existing.source_embedded_checksum,
        recomputed_checksum: existing.recomputed_checksum,
        checksum_status: existing.checksum_status,
        disposition: existing.disposition,
        reconciliation_status: existing.reconciliation_status,
        disposition_reason: existing.disposition_reason,
        evidence_summary: existing.evidence_summary.deep_dup,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing,
        stale_snapshot: true,
        conflict_preserve_evidence: false
      }
    end

    def stale_skipped_obligation_candidate(item:, obligation_kind:, obligation_status:, source_record_id:)
      {
        obligation_kind: obligation_kind,
        obligation_status: obligation_status,
        source_record_type: item[:record].record_type,
        source_record_id: source_record_id,
        raw_source_id: item[:record].source_id,
        existing: nil,
        stale_snapshot: true,
        stale_skipped: true,
        conflict_preserve_evidence: false
      }
    end

    def conflict_statement_candidate(ctx, existing:, item:, reasons:)
      conflict_summary = build_conflict_evidence(
        existing_evidence: existing.summary_evidence,
        existing_checksum: existing.original_checksum,
        snapshot: ctx[:snapshot],
        item: item,
        reasons: reasons
      )
      {
        record_kind: existing.record_kind,
        source_record_type: existing.source_record_type,
        source_record_id: existing.source_record_id,
        raw_source_id: existing.raw_source_id,
        external_workforce_snapshot_id: existing.external_workforce_snapshot_id,
        snapshot_record_id: existing.snapshot_record_id,
        source_worker_id: existing.source_worker_id,
        employee_id: existing.employee_id,
        pay_period_id: existing.pay_period_id,
        work_period_start: existing.work_period_start,
        work_period_end: existing.work_period_end,
        pay_date: existing.pay_date,
        source_batch_public_id: existing.source_batch_public_id,
        artifact_reference: existing.artifact_reference,
        original_checksum: existing.original_checksum,
        source_embedded_checksum: existing.source_embedded_checksum,
        recomputed_checksum: existing.recomputed_checksum,
        checksum_status: "mismatch",
        disposition: "checksum_mismatch",
        reconciliation_status: "checksum_mismatch",
        disposition_reason: conflict_summary["checksum_mismatch_reasons"].join(", "),
        summary_evidence: conflict_summary,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing,
        stale_snapshot: false,
        conflict_preserve_evidence: true
      }
    end

    def conflict_obligation_candidate(ctx, existing:, item:, reasons:)
      conflict_summary = build_conflict_evidence(
        existing_evidence: existing.evidence_summary,
        existing_checksum: existing.original_checksum,
        snapshot: ctx[:snapshot],
        item: item,
        reasons: reasons
      )
      {
        obligation_kind: existing.obligation_kind,
        obligation_status: existing.obligation_status,
        source_record_type: existing.source_record_type,
        source_record_id: existing.source_record_id,
        raw_source_id: existing.raw_source_id,
        external_workforce_snapshot_id: existing.external_workforce_snapshot_id,
        snapshot_record_id: existing.snapshot_record_id,
        source_worker_id: existing.source_worker_id,
        employee_id: existing.employee_id,
        pay_period_id: existing.pay_period_id,
        target_pay_period_id: existing.target_pay_period_id,
        work_period_start: existing.work_period_start,
        work_period_end: existing.work_period_end,
        original_work_date: existing.original_work_date,
        action_due_on: existing.action_due_on,
        destination_kind: existing.destination_kind,
        hours: existing.hours,
        amount_cents: existing.amount_cents,
        original_checksum: existing.original_checksum,
        source_embedded_checksum: existing.source_embedded_checksum,
        recomputed_checksum: existing.recomputed_checksum,
        checksum_status: "mismatch",
        disposition: "checksum_mismatch",
        reconciliation_status: "checksum_mismatch",
        disposition_reason: conflict_summary["checksum_mismatch_reasons"].join(", "),
        evidence_summary: conflict_summary,
        payment_authority: false,
        read_only_evidence: true,
        existing: existing,
        stale_snapshot: false,
        conflict_preserve_evidence: true
      }
    end

    def build_conflict_evidence(existing_evidence:, existing_checksum:, snapshot:, item:, reasons:)
      merged = existing_evidence.is_a?(Hash) ? existing_evidence.deep_dup : {}
      prior_reasons = Array(merged["checksum_mismatch_reasons"])
      merged["checksum_mismatch_reasons"] = (prior_reasons + reasons).uniq
      merged["checksum_conflict"] = {
        "preserved_original_checksum" => existing_checksum,
        "incoming_checksum" => item[:original_checksum],
        "conflicting_checksum" => item[:original_checksum],
        "conflicting_snapshot_id" => snapshot.id,
        "conflicting_snapshot_record_id" => item[:record].id
      }
      meta = merged["reconciliation_metadata"].is_a?(Hash) ? merged["reconciliation_metadata"].dup : {}
      meta["latest_snapshot_id"] = snapshot.id
      merged["reconciliation_metadata"] = meta
      merged
    end

    def build_reconciliation_metadata(existing_evidence, snapshot_id:, snapshot_record_id:, source_checksum:)
      meta = existing_evidence.is_a?(Hash) && existing_evidence["reconciliation_metadata"].is_a?(Hash) ?
        existing_evidence["reconciliation_metadata"].dup : {}
      meta["latest_snapshot_id"] = snapshot_id
      meta["latest_snapshot_record_id"] = snapshot_record_id
      meta["latest_source_checksum"] = source_checksum
      meta
    end

    def resolve_dispositions(checksum_reasons:, source_worker_id:, employee_id:, worker_reason:, excluded:, exclusion_reason:,
                             pending_review_reason: nil)
      if checksum_reasons.any?
        return [ "mismatch", "checksum_mismatch", "checksum_mismatch", checksum_reasons.uniq.join(", ") ]
      end

      if source_worker_id.present? && employee_id.nil?
        reason = [ worker_reason || "worker_mapping_missing", pending_review_reason ].compact.uniq.join(", ")
        return [ "verified", "unresolved_employee", "pending_review", reason ]
      end

      if pending_review_reason.present?
        return [ "verified", "pending_review", "pending_review", pending_review_reason ]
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
        if candidate[:stale_snapshot]
          outcomes[:preserved] += 1 if existing
          next
        end

        attrs = candidate.except(:existing, :stale_snapshot, :stale_skipped, :conflict_preserve_evidence).merge(
          company_id: company.id,
          source_system: snapshot.source_system,
          reconciled_at: reconciled_at
        )

        if existing
          mutable_attrs = if candidate[:conflict_preserve_evidence]
            attrs.slice(
              :checksum_status, :disposition, :reconciliation_status,
              :disposition_reason, :summary_evidence
            )
          else
            attrs.slice(
              :external_workforce_snapshot_id, :source_worker_id,
              :employee_id, :pay_period_id, :work_period_start, :work_period_end, :pay_date,
              :source_batch_public_id, :artifact_reference, :source_embedded_checksum,
              :recomputed_checksum, :checksum_status, :disposition, :reconciliation_status,
              :disposition_reason, :summary_evidence
            )
          end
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
        if candidate[:stale_snapshot]
          outcomes[:preserved] += 1 if existing
          next
        end

        attrs = candidate.except(:existing, :stale_snapshot, :stale_skipped, :conflict_preserve_evidence).merge(
          company_id: company.id,
          source_system: snapshot.source_system,
          reconciled_at: reconciled_at
        )

        if existing
          mutable_attrs = if candidate[:conflict_preserve_evidence]
            attrs.slice(
              :checksum_status, :disposition, :reconciliation_status,
              :disposition_reason, :evidence_summary
            )
          else
            attrs.slice(
              :external_workforce_snapshot_id, :obligation_kind, :obligation_status,
              :source_worker_id, :employee_id, :pay_period_id, :target_pay_period_id,
              :work_period_start, :work_period_end, :original_work_date, :action_due_on,
              :destination_kind, :hours, :amount_cents, :source_embedded_checksum,
              :recomputed_checksum, :checksum_status, :disposition, :reconciliation_status,
              :disposition_reason, :evidence_summary
            )
          end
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
      verification_mode = nil

      if declared.blank?
        reasons << "batch_checksum_missing"
      elsif embedded.nil?
        reasons << "batch_checksum_format_invalid"
      else
        existing_import = ctx[:imports_by_batch_id][payload["public_id"].to_s]
        import_matched = false
        if existing_import&.external_batch_checksum.present?
          if ActiveSupport::SecurityUtils.secure_compare(embedded, existing_import.external_batch_checksum)
            import_matched = true
          else
            reasons << "cornerstone_import_checksum_mismatch"
          end
        end

        canonical_json_text = payload["canonical_payload_json"].presence || payload["raw_canonical_payload"].presence
        inner = batch_inner_payload(payload["payload"])

        if inner == INVALID_BATCH_PAYLOAD
          # A payload was supplied but is not a JSON object: nothing vouches for it.
          reasons << "batch_payload_checksum_mismatch"
        elsif canonical_json_text.is_a?(String)
          if verify_exact_canonical_json(embedded, canonical_json_text, inner)
            verification_mode = "verified_exact_canonical_json"
          else
            reasons << "batch_payload_checksum_mismatch"
          end
        elsif inner.is_a?(Hash)
          computed_inner = canonical_sha256_or_nil(inner)
          if computed_inner && ActiveSupport::SecurityUtils.secure_compare(embedded, computed_inner)
            verification_mode = "verified_canonical_json"
          elsif inner.any? && verify_aire_float_canonical(embedded, inner)
            verification_mode = "verified_via_canonical_float"
          elsif inner.empty? && import_matched
            verification_mode = "verified_via_cornerstone_import"
          elsif inner.any? && import_matched && imported_payload_matches?(existing_import, embedded, inner)
            verification_mode = "verified_via_cornerstone_import"
          else
            reasons << "batch_payload_checksum_mismatch"
          end
        elsif import_matched
          verification_mode = "verified_via_cornerstone_import"
        else
          reasons << "batch_payload_checksum_mismatch"
        end
      end

      [ embedded, reasons, verification_mode ]
    rescue Error
      [ embedded, reasons + [ "batch_payload_not_canonical" ], nil ]
    end

    # The batch's inner payload: nil when the bundle carries none, the object itself, or
    # the object parsed from JSON text (plain JSON, so AIRE's Floats keep the type they were
    # hashed with). Anything else that was supplied (malformed text, a non-object) is
    # INVALID_BATCH_PAYLOAD and never verifies.
    def batch_inner_payload(value)
      return value if value.nil? || value.is_a?(Hash)
      return INVALID_BATCH_PAYLOAD unless value.is_a?(String)

      parsed = JSON.parse(value, decimal_class: BigDecimal)
      parsed.is_a?(Hash) ? exact_floats(parsed) : INVALID_BATCH_PAYLOAD
    rescue JSON::ParserError, LossyNumber
      INVALID_BATCH_PAYLOAD
    end

    # Each decimal literal read from JSON text as the Float it denotes, refusing (LossyNumber)
    # any literal no Float holds exactly, so text precision is never dropped unseen.
    def exact_floats(value)
      case value
      when Hash then value.transform_values { |child| exact_floats(child) }
      when Array then value.map { |child| exact_floats(child) }
      when BigDecimal then exact_float(value) || raise(LossyNumber)
      else value
      end
    end

    def canonical_sha256_or_nil(inner)
      Contract.sha256(Contract.canonical_json(inner))
    rescue Error
      nil
    end

    # Cornerstone already received this batch from AIRE and checked its checksum over the
    # payload it stored (TimeTracking::PayrollBatchPayloadValidator). The snapshot's payload
    # verifies when that stored payload still hashes to the embedded checksum and carries the
    # same values, whatever way the export rendered the numbers.
    def imported_payload_matches?(import, embedded, inner)
      raw = import.raw_payload
      return false unless raw.is_a?(Hash) && raw["export"].is_a?(Hash)
      return false unless ActiveSupport::SecurityUtils.secure_compare(embedded, raw["export"]["checksum"].to_s)

      checksum_payload = raw.except("export")
      return false unless ActiveSupport::SecurityUtils.secure_compare(embedded, TimeTracking::CanonicalPayload.checksum(checksum_payload))

      payloads_numerically_equivalent?(checksum_payload, inner)
    end

    def verify_correction_request_digest(command, embedded_checksum)
      return false unless command.is_a?(Hash)

      computed_digest = Contract.sha256(Contract.canonical_json(command))
      ActiveSupport::SecurityUtils.secure_compare(embedded_checksum, computed_digest)
    rescue Error
      false
    end

    def verify_exact_canonical_json(embedded, canonical_json_text, inner)
      return false unless ActiveSupport::SecurityUtils.secure_compare(embedded, Contract.sha256(canonical_json_text))

      # Exact decimals: a literal no Float holds (37.50000000000000001, 1.0e400) refuses the text.
      parsed = exact_floats(JSON.parse(canonical_json_text, decimal_class: BigDecimal))
      return true unless inner.is_a?(Hash) && inner.any?

      payloads_numerically_equivalent?(parsed, inner)
    rescue JSON::ParserError, LossyNumber
      false
    end

    def verify_aire_float_canonical(embedded, inner)
      %i[known_float_keys decimal_strings].any? do |mode|
        candidate_json = JSON.generate(aire_canonicalize_value(inner, mode: mode))
        ActiveSupport::SecurityUtils.secure_compare(embedded, Contract.sha256(candidate_json))
      end
    end

    def aire_canonicalize_value(value, mode:, key_name: nil)
      case value
      when Hash
        value.each_with_object({}) do |(k, v), result|
          key_str = k.to_s
          result[key_str] = aire_canonicalize_value(v, mode: mode, key_name: key_str)
        end.sort.to_h
      when Array
        value.map { |child| aire_canonicalize_value(child, mode: mode, key_name: key_name) }
      when String
        if mode == :known_float_keys && key_name.in?(AIRE_BATCH_FLOAT_KEYS) && value.match?(AIRE_NUMERIC_TEXT_REGEX)
          exact_float(BigDecimal(value)) || value
        elsif mode == :decimal_strings && !key_name.in?(AIRE_STRING_VERSION_KEYS) && value.match?(AIRE_DECIMAL_TEXT_REGEX)
          exact_float(BigDecimal(value)) || value
        else
          value
        end
      when Integer
        # AIRE hashed every hours value as a Float, so a whole number exported as 8 was 8.0.
        mode == :known_float_keys && key_name.in?(AIRE_BATCH_FLOAT_KEYS) ? (exact_float(BigDecimal(value)) || value) : value
      when BigDecimal
        exact_float(value) || value
      else
        value
      end
    end

    # The Float AIRE would have hashed for this exact decimal, or nil when no Float holds it
    # exactly (it rounds or overflows), so a different number can never reproduce the checksum.
    def exact_float(decimal)
      float = decimal.to_f
      float.finite? && BigDecimal(float.to_s) == decimal ? float : nil
    end

    def payloads_numerically_equivalent?(canonical_val, snapshot_val)
      if canonical_val.is_a?(Hash) && snapshot_val.is_a?(Hash)
        return false unless canonical_val.keys.sort == snapshot_val.keys.sort

        canonical_val.all? { |k, v| payloads_numerically_equivalent?(v, snapshot_val[k]) }
      elsif canonical_val.is_a?(Array) && snapshot_val.is_a?(Array)
        return false unless canonical_val.size == snapshot_val.size

        canonical_val.zip(snapshot_val).all? { |a, b| payloads_numerically_equivalent?(a, b) }
      elsif canonical_val.is_a?(Float) && snapshot_val.is_a?(String)
        numeric_string_matches_float?(snapshot_val, canonical_val)
      elsif canonical_val.is_a?(String) && snapshot_val.is_a?(Float)
        numeric_string_matches_float?(canonical_val, snapshot_val)
      elsif canonical_val.is_a?(Float) && snapshot_val.is_a?(Integer)
        integer_matches_float?(snapshot_val, canonical_val)
      elsif canonical_val.is_a?(Integer) && snapshot_val.is_a?(Float)
        integer_matches_float?(canonical_val, snapshot_val)
      else
        canonical_val.instance_of?(snapshot_val.class) && canonical_val == snapshot_val
      end
    end

    # Exact, so 9007199254740993 never matches 9007199254740992.0 (the nearest Float).
    def integer_matches_float?(integer, float_val)
      float_val.finite? && BigDecimal(float_val.to_s) == BigDecimal(integer)
    end

    def numeric_string_matches_float?(text, float_val)
      # Plain digits or BigDecimal#to_s scientific text ("0.15e1"); the exact round trip below refuses any other number.
      return false unless float_val.finite? && text.match?(AIRE_NUMERIC_TEXT_REGEX)

      dec = BigDecimal(text)
      dec.to_f == float_val && dec == BigDecimal(float_val.to_s)
    rescue ArgumentError
      false
    end

    def stale_snapshot_for?(ctx, existing)
      high_water_id = high_water_snapshot_id(ctx, existing)
      incoming_key = ctx[:snapshot_order_keys][ctx[:snapshot].id]
      high_water_key = ctx[:snapshot_order_keys][high_water_id]
      return false unless incoming_key && high_water_key

      (incoming_key <=> high_water_key).negative?
    end

    def stale_against_existing_statement?(ctx, source_record_type:, source_record_id:)
      statements = ctx[:existing_statements_by_source][[ source_record_type, source_record_id ]]
      return false if statements.blank?

      statements.any? { |stmt| stale_snapshot_for?(ctx, stmt) }
    end

    def stale_against_converted_high_water?(ctx)
      high_water_key = ctx[:latest_converted_snapshot_order_key]
      incoming_key = ctx[:snapshot_order_keys][ctx[:snapshot].id]
      return false unless incoming_key && high_water_key

      (incoming_key <=> high_water_key).negative?
    end

    def high_water_snapshot_id(ctx, existing)
      evidence = row_evidence_hash(existing)
      candidate_ids = [
        existing.external_workforce_snapshot_id,
        parse_integer(evidence.dig("checksum_conflict", "conflicting_snapshot_id")),
        parse_integer(evidence.dig("reconciliation_metadata", "latest_snapshot_id"))
      ].compact.uniq

      candidate_ids.max_by { |id| ctx[:snapshot_order_keys][id] || [ Time.at(0).utc, id ] }
    end

    def compute_snapshot_order_key(snap)
      exported_at = begin
        Time.iso8601(snap.manifest["exported_at"].to_s).utc
      rescue ArgumentError, JSON::ParserError
        snap.created_at.utc
      end
      [ exported_at, snap.id ]
    end

    def row_evidence_hash(row)
      hash = row.respond_to?(:summary_evidence) ? row.summary_evidence : row.evidence_summary
      hash.is_a?(Hash) ? hash : {}
    end

    def existing_latest_checksum(existing)
      latest = row_evidence_hash(existing).dig("reconciliation_metadata", "latest_source_checksum")
      valid_sha256_or_nil(latest) || existing.original_checksum
    end

    def legitimate_lifecycle_update?(ctx, existing:, item:, incoming_obligation_status: nil, incoming_summary: {})
      return false if existing.checksum_status == "mismatch"

      orig_record = ctx[:existing_snapshot_records][existing.snapshot_record_id]
      return false unless orig_record

      record_type = item[:record].record_type
      orig_core = immutable_core_checksum(record_type, orig_record.payload)
      incoming_core = immutable_core_checksum(record_type, item[:payload])
      return false unless ActiveSupport::SecurityUtils.secure_compare(orig_core, incoming_core)

      valid_lifecycle_transition?(
        record_type,
        existing: existing,
        incoming_payload: item[:payload],
        incoming_obligation_status: incoming_obligation_status,
        incoming_summary: incoming_summary
      )
    rescue JSON::ParserError, Error
      false
    end

    def immutable_core_checksum(record_type, payload)
      mutable_keys = COMMON_MUTABLE_METADATA_KEYS + MUTABLE_FIELDS_BY_RECORD_TYPE.fetch(record_type, [])
      core = payload.is_a?(Hash) ? payload.except(*mutable_keys) : payload
      Contract.sha256(Contract.canonical_json(core))
    end

    def valid_lifecycle_transition?(record_type, existing:, incoming_payload:, incoming_obligation_status: nil, incoming_summary: {})
      if existing.respond_to?(:obligation_status) && incoming_obligation_status.present?
        terminal = ExternalWorkforcePayrollObligation::CLOSED_STATUSES
        return false if existing.obligation_status.in?(terminal) && !incoming_obligation_status.in?(terminal)
      end

      evidence = row_evidence_hash(existing)
      case record_type
      when "pay_document_item"
        valid_download_count_transition?(evidence["download_count"], incoming_payload["download_count"]) &&
          valid_email_status_transition?(evidence["email_status"], incoming_summary[:email_status])
      when "pay_document_delivery"
        valid_email_status_transition?(evidence["email_status"], incoming_payload["email_status"])
      when "pay_document_request", "payroll_settlement_case", "payroll_manual_allocation", "payroll_payment_attestation"
        current_status = if existing.respond_to?(:obligation_status)
          evidence["source_status"].presence || evidence["status"].presence || existing.obligation_status
        else
          evidence["status"].presence
        end
        incoming_status = incoming_payload["status"].to_s
        return true if current_status.blank? || incoming_status.blank?

        allowed = ALLOWED_STATUS_TRANSITIONS.dig(record_type, current_status.to_s)
        return false unless allowed&.include?(incoming_status)

        true
      else
        true
      end
    end

    def valid_download_count_transition?(current_count, incoming_count)
      return true if current_count.nil? || incoming_count.nil?

      Integer(incoming_count) >= Integer(current_count)
    rescue ArgumentError, TypeError
      false
    end

    def valid_email_status_transition?(current_status, incoming_status)
      return true if current_status.blank? || incoming_status.blank?

      allowed = ALLOWED_EMAIL_STATUS_TRANSITIONS[current_status.to_s]
      return current_status.to_s == incoming_status.to_s unless allowed

      allowed.include?(incoming_status.to_s)
    end

    def exclusion_covered_by_followup?(ctx, time_entry_id:, exclusion_batch:)
      return false if time_entry_id.blank?
      return true if ctx[:manual_allocation_time_entry_ids].include?(time_entry_id)
      return true if ctx[:attestation_time_entry_ids].include?(time_entry_id)

      followup_entries = ctx[:carryover_or_correction_by_time_entry_id][time_entry_id]
      return false if followup_entries.blank?

      excl_batch_id = exclusion_batch&.dig(:record)&.source_id
      excl_start_date = parse_date(exclusion_batch&.dig(:payload, "start_date"))
      excl_end_date = parse_date(exclusion_batch&.dig(:payload, "end_date"))
      return false unless excl_start_date && excl_end_date

      followup_entries.any? do |entry|
        next false if entry[:checksum_reasons].any?

        entry_batch_id = entry[:payload]["payroll_batch_id"]&.to_s
        next false unless ctx[:batch_checksum_status_by_id][entry_batch_id] == "verified"

        entry_batch = ctx[:batches_by_id][entry_batch_id]
        entry_start_date = parse_date(entry_batch&.dig(:payload, "start_date"))
        entry_end_date = parse_date(entry_batch&.dig(:payload, "end_date"))
        next false unless entry_start_date && entry_end_date

        source_kind = entry[:payload]["source_kind"].to_s
        same_batch = excl_batch_id.present? && entry_batch_id == excl_batch_id
        if source_kind == "correction"
          entry_end_date >= excl_end_date
        else
          !same_batch && entry_end_date > excl_end_date
        end
      end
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

      time_entry_id = extract_id(payload["source_time_entry_id"])
      return nil if time_entry_id.blank?

      matching_entry = ctx[:batch_entries_by_batch_and_time_entry][[ payload["payroll_batch_id"].to_s, time_entry_id ]]
      extract_id(matching_entry&.dig(:payload, "source_user_id")) ||
        ctx[:worker_id_by_uuid][matching_entry&.dig(:payload, "source_user_uuid").to_s]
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
      stale_skipped_count = plan.fetch(:stale_skipped_obligations, []).size
      by_kind = plan[:statement_records].group_by { |c| c[:record_kind] }.transform_values(&:size).sort.to_h
      obligations_by_kind = plan[:obligations].group_by { |c| c[:obligation_kind] }.transform_values(&:size).sort.to_h
      by_disposition = all_items.group_by { |c| c[:disposition] }.transform_values(&:size).sort.to_h
      verified_count = all_items.count { |c| c[:checksum_status] == "verified" }
      mismatch_count = all_items.count { |c| c[:checksum_status] == "mismatch" }
      stale_count = all_items.count { |c| c[:stale_snapshot] } + stale_skipped_count
      open_obligations_count = plan[:obligations].count { |c| c[:obligation_status].in?(ExternalWorkforcePayrollObligation::OPEN_STATUSES) }

      preview_outcomes = outcomes || {
        created: all_items.count { |c| c[:existing].nil? && !c[:stale_snapshot] },
        preserved: all_items.count { |c| c[:existing].present? && (c[:stale_snapshot] || !preview_would_update?(c)) },
        updated: all_items.count { |c| c[:existing].present? && !c[:stale_snapshot] && preview_would_update?(c) }
      }

      {
        apply: apply,
        snapshot_id: snapshot.id,
        snapshot_key: snapshot.snapshot_key,
        source_system: snapshot.source_system,
        payment_authority: false,
        read_only_evidence: true,
        stale_snapshot_ignored: stale_count,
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
      return false if candidate[:stale_snapshot]

      comparable = if candidate[:conflict_preserve_evidence]
        candidate.key?(:record_kind) ?
          candidate.slice(:checksum_status, :disposition, :reconciliation_status, :disposition_reason, :summary_evidence) :
          candidate.slice(:checksum_status, :disposition, :reconciliation_status, :disposition_reason, :evidence_summary)
      elsif candidate.key?(:record_kind)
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
      return value if value.is_a?(Integer)
      return nil if value.nil? || value.to_s.strip.empty?

      Integer(value.to_s.strip, 10)
    rescue ArgumentError, TypeError
      nil
    end
  end
end
