# frozen_string_literal: true

module Timekeeping
  module Cutover
    # Operator-only. All evidence comes from the same local snapshot. Never
    # refresh a connector, seal a run, or mark an archive verified here.
    class LastLegacyCloseVerifier
      OWNERS = %w[legacy_last_payroll native_payroll correction_run].freeze
      REVIEW_FIELDS = %w[id employee_id hours_worked overtime_hours pto_hours holiday_hours gross_pay net_pay
        pay_rate hours_source_key custom_columns_data payroll_reversed_at bonus reported_tips total_deductions
        withholding_tax social_security_tax medicare_tax payroll_adjustments payroll_item_deductions payroll_item_field_entries].freeze

      def self.call(**options)
        new(**options).call
      end

      def self.report(blockers, **fields)
        body = TimeTracking::CanonicalPayload.canonicalize(fields.merge(passed: blockers.empty?, blockers: blockers.uniq.sort))
        body.merge("report_sha256" => TimeTracking::CanonicalPayload.checksum(body)).sort.to_h.deep_symbolize_keys
      end

      def initialize(company:, pay_period:, native_effective_on:, remaining_obligations: [], external_batch_evidence: nil)
        @company_id = company.id
        @period_id = pay_period.id
        @boundary = native_effective_on
        @remaining = remaining_obligations
        @external = external_batch_evidence
      end

      def call
        return self.class.report([ "invalid_input" ]) unless @company_id && @period_id && @boundary.instance_of?(Date)

        unless @remaining.is_a?(Array) && @remaining.all?(Hash) && (@external.nil? || @external.is_a?(Hash))
          return self.class.report([ "invalid_input" ])
        end

        TenantScope.with_company(@company_id) do
          ApplicationRecord.uncached do
            read_snapshot { ApplicationRecord.while_preventing_writes { verify } }
          end
        end
      rescue ActiveRecord::RecordNotFound
        self.class.report([ "period_not_found" ])
      rescue KeyError, TypeError, ArgumentError, JSON::ParserError, ExternalWorkforceHistory::Error
        self.class.report([ "invalid_evidence" ])
      end

      private

      # A caller already in a transaction owns its isolation level. Never
      # alter its session settings or acquire a payment-release lock.
      def read_snapshot
        return yield if ApplicationRecord.connection.transaction_open?

        ApplicationRecord.transaction(isolation: :repeatable_read) do
          ApplicationRecord.connection.execute("SET TRANSACTION READ ONLY")
          yield
        end
      end

      def verify
        @today = PayrollBusinessClock.today
        @period = PayPeriod.find_by!(id: @period_id, company_id: @company_id)
        @blockers = []
        @proof = {}
        @required = {}
        @items = @period.payroll_items.includes(:check_reconciliation_events, :pay_period,
          check_events: :user, direct_deposit_payment_confirmation: :user).order(:id).index_by(&:id)
        verify_period
        verify_approvals
        verify_claims
        verify_payments
        verify_obligations

        self.class.report(@blockers, company_id: @company_id, pay_period_id: @period_id,
          native_effective_on: @boundary.iso8601, as_of: @today.iso8601, **@proof)
      end

      def scope(model)
        model.where(company_id: @company_id, pay_period_id: @period_id)
      end

      def verify_period
        @blockers << "boundary_not_active" if @boundary > @today
        @blockers << "post_boundary_time_claimed" unless @period.end_date < @boundary
        unless @period.committed? && @period.committed_at && @period.committed_at <= Time.current &&
            @period.regular_cycle? && @period.regular_run? && !@period.voided? && !@period.parallel_run? &&
            !@period.training_baseline? && !@period.superseded_by_id && @items.any?
          @blockers << "legacy_period_not_committed"
        end
        later = PayPeriod.where(company_id: @company_id, cycle: "regular", run_purpose: "regular", parallel_run: false)
          .where(correction_status: [ nil, "correction" ], end_date: (@period.end_date + 1)...@boundary).where.not(status: "retired_history")
        @blockers << "not_last_legacy_period" if later.exists?
        if defined?(::TimekeepingPeriodOwnershipFence)
          @fence = ::TimekeepingPeriodOwnershipFence.find_by(company_id: @company_id)
          unless @fence&.state == "native_active" && @fence.native_effective_on == @boundary
            @blockers << "ownership_fence_mismatch"
          end
        end

        days = PayrollTimeAllocation.where(company_id: @company_id, payroll_item_id: @items.keys)
        if scope(NativeTimePayApplication).exists? || days.native_clock.exists? ||
            @items.values.any? { |item| item.hours_source_key == NativePayApply::SOURCE_KEY || item.timekeeping_source == NativePayApply::TIMEKEEPING_SOURCE }
          @blockers << "native_time_claimed_on_legacy_period"
        end
        @blockers << "post_boundary_time_claimed" if days.where(work_date: @boundary..).exists?
      end

      def verify_approvals
        approved = @period.approved_at
        committed = @period.committed_at
        unless approved && committed && @period.calculated_at && @period.calculated_at <= approved && approved <= committed &&
            @period.approved_by_id && @period.committed_by_id
          @blockers << "missing_approval"
          return
        end

        logs = AuditLog.where(company_id: @company_id, record_id: @period_id, record_type: %w[PayPeriod pay_periods],
          action: %w[pay_periods#approve pay_periods#unapprove pay_periods#commit]).order(:created_at, :id).last(2)
        unless logs.map(&:action) == %w[pay_periods#approve pay_periods#commit] &&
            logs.map(&:user_id) == [ @period.approved_by_id, @period.committed_by_id ] &&
            logs.first.created_at.between?(approved, committed) && logs.last.created_at >= committed
          @blockers << "approval_audit_mismatch"
        end
        @proof[:audit_ids] = logs.map(&:id)

        review = scope(PayrollReviewPackage).current.order(:revision).last
        # Only the three original stages. A release confirmation (W-F) is a
        # person's statement after commit, never proof of what commit saw, so
        # it neither makes this pass nor demands seals by itself.
        seals = scope(PayrollSourceSeal).where(stage: PayrollSourceFreshness::ORIGINAL_STAGES).order(:id)
        @staff = seals.where(stage: "staff_approval", sealed_at: approved).last
        commit = seals.where(stage: "commit").last
        # With no clock subjects Rails skips both seals. Require the immutable
        # approved revision instead. Never downgrade a partially sealed run.
        # Under the W-F hold rule, seals are required only when one exists or
        # the rule would hold this unsealed run.
        sealed = seals.exists? || seals_required?
        if @period.client_payroll_approval_required? || review&.approved? || !sealed
          verify_review(review)
        end
        return unless sealed

        current = PayrollSourceFreshness.new(@period).evidence
        verify_seal(@staff, current, @period.approved_by_id, approved)
        verify_seal(commit, current, @period.committed_by_id, committed)
        @blockers << "seal_order_mismatch" if @staff && commit && @staff.id >= commit.id
        if review&.approved?
          client = seals.where(stage: "client_approval", payroll_review_package_id: review.id).last
          verify_seal(client, current, review.approval_recorded_by_id, review.approved_at)
          if @staff && client && commit && !client.id.between?(@staff.id + 1, commit.id - 1)
            @blockers << "seal_order_mismatch"
          end
        end
        # The verified seal's own reading (its version and stored exclusion),
        # so the proof doesn't change when converted history is added later.
        proven = commit || @staff
        source = if proven
          current.as_of(proven.evidence["version"], exclude_converted_history: PayrollSourceFreshness.stored_exclusion(proven))
        else
          current
        end
        @proof.merge!(payable_revision_sha256: current.payable_revision_digest, source_sha256: source.source_digest)
      end

      def seals_required?
        freshness = PayrollSourceFreshness.new(@period)
        return freshness.applies? unless freshness.rule_on?

        freshness.missing_seal_hold_code.present?
      end

      def verify_seal(seal, current, actor_id, at)
        unless seal && seal.sealed_by_id == actor_id && seal.sealed_at == at
          @blockers << "missing_source_seal"
          return
        end
        (@proof[:seal_ids] ||= []) << seal.id
        version = seal.evidence["version"]
        # The stored exclude_converted_history, never the fence as it is now.
        exclusion = PayrollSourceFreshness.stored_exclusion(seal)
        current = current.as_of(version, exclude_converted_history: exclusion)
        # A legacy run's version 4 seal must leave converted history out, or a
        # conversion after it would turn it stale (design 2.5 item 4).
        @blockers << "converted_history_not_excluded" if version.to_i >= 4 && exclusion != true
        unless version.in?(1..PayrollSourceFreshness::EVIDENCE_VERSION) && seal.payable_revision_digest == current.payable_revision_digest &&
            seal.source_digest == current.source_digest && seal.native_manifest_digest == current.native_manifest_digest &&
            seal.entries == current.entries && seal.spanning_started_on == current.spanning_started_on &&
            seal.spanning_ended_on == current.spanning_ended_on && seal.material_ended_on == current.material_ended_on
          @blockers << "stale_source_seal"
        end
      end

      def verify_review(review)
        unless review&.approved? && review.approval_recorded_by_id && review.published_at &&
            review.approved_at&.between?(@period.approved_at, @period.committed_at) && review.published_at <= review.approved_at
          @blockers << "missing_client_approval"
          return
        end
        frozen = review.calculation_snapshot
        # Check the original checksum, then compare material lines. Check
        # numbers, YTD carry-forward and delivery timestamps change at release.
        current = PayrollReview::CalculationSnapshot.new(pay_period: @period).call.fetch(:snapshot)
        unless review.calculation_checksum == TimeTracking::CanonicalPayload.checksum(frozen) &&
            frozen["pay_period"] == current["pay_period"] && review_lines(frozen) == review_lines(current) &&
            review_batches(frozen) == review_batches(current)
          @blockers << "stale_review_revision"
        end
        @proof[:review_sha256] = review.calculation_checksum if PayrollSourceSeal::DIGEST_PATTERN.match?(review.calculation_checksum)
      end

      def review_lines(snapshot)
        snapshot.fetch("payroll_items").map { |item| item.slice(*REVIEW_FIELDS, "time_tracking_entry_allocations") }
      end

      def review_batches(snapshot)
        snapshot.fetch("source_manifest").fetch("time_tracking_imports").map do |batch|
          batch.slice("id", "external_batch_checksum", "raw_payload_sha256", "processed_payload_sha256")
        end
      end

      def verify_claims
        imports = scope(TimeTrackingImport).where(status: "applied").includes(:time_tracking_source).order(:id).to_a
        @blockers << "missing_finalized_batch" if imports.empty?
        @blockers << "multiple_finalized_batches" if imports.many?
        @claims = []
        @versions = {}
        allocations = scope(TimeTrackingEntryAllocation).includes(:time_tracking_import).to_a
        allocations.group_by(&:payroll_item_id).each do |id, rows|
          item = @items[id]
          unless item && rows.sum(&:regular_hours) == item.hours_worked && rows.sum(&:overtime_hours) == item.overtime_hours &&
              rows.all? { |row| TimeTracking::SourceEarningsConservation.frozen_line_matches?(row, item) }
            @blockers << "allocation_mismatch"
          end
        end
        allocations.each do |row|
          @blockers << "allocation_mismatch" unless imports.include?(row.time_tracking_import)
          claim(row)
        end
        allocated = allocations.map(&:source_time_entry_id).to_set
        scope(TimeTrackingManualAllocation).not_voided.each do |row|
          @blockers << "duplicate_paying_path" unless allocated.add?(row.source_time_entry_id)
          @versions[row.source_time_entry_id] = row.source_time_entry_version
          @blockers << "manual_allocation_unresolved" if row.payment_resolution_pending? || row.status != "issued"
          claim(row)
        end
        imports.each { |batch| verify_batch(batch) }
        claimed_items = @claims.map(&:payroll_item_id).to_set
        if @items.values.any? { |item| item.import_origin == "time_tracking" && !claimed_items.include?(item.id) }
          @blockers << "allocation_mismatch"
        end
        verify_external if @external
        verify_history(imports.first)
        @proof[:claimed_line_count] = @claims.size
      end

      def claim(row)
        @blockers << "allocation_mismatch" unless @items[row.payroll_item_id]&.employee_id == row.employee_id
        check_date(row.original_work_date)
        @claims << row
      end

      def verify_batch(batch)
        raw = batch.raw_payload
        source = batch.time_tracking_source
        checksum = batch.external_batch_checksum
        @blockers << "unreconciled_history" unless source.company_id == @company_id && source.historical_reconciliation_complete?
        if @fence&.time_tracking_source_id && @fence.time_tracking_source_id != source.id
          @blockers << "ownership_fence_mismatch"
        end
        processed = batch.processed_payload
        unless source.connector.source_identifier == "aire_services" && processed["batch_id"] == batch.external_batch_id &&
            processed["schema_version"] == batch.contract_version && processed["validation_version"] == TimeTracking::BatchImportPreviewService::VALIDATION_VERSION &&
            batch.finalized_batch? && batch.applied_by_id && batch.applied_at && @period.approved_at &&
            batch.applied_at <= @period.approved_at && batch.start_date == @period.start_date && batch.end_date == @period.end_date &&
            batch.external_batch_id == raw["batch_id"] && batch.contract_version == raw["schema_version"] &&
            checksum == raw.dig("export", "checksum") && checksum == batch.source_payload_hash &&
            batch.source_cutoff_at == Time.iso8601(raw.fetch("cutoff_at")) &&
            processed["batch_checksum"] == checksum && batch.source_processing_status != "payment_failed"
          @blockers << "batch_integrity_mismatch"
        end
        event = AirePayrollEvent.find_by(time_tracking_source_id: source.id, payroll_batch_id: batch.external_batch_id)
        if event && !(event.verified? && event.payroll_batch_checksum == checksum && event.aire_payroll_calendar_period.pay_period_id == @period_id)
          @blockers << "batch_integrity_mismatch"
        end

        raw.fetch("employees").each do |worker|
          worker.fetch("adjustments").each do |line|
            check_shift(line)
            next unless line.key?("source_time_entry_version")

            id = line.fetch("source_time_entry_id").to_s
            version = line.fetch("source_time_entry_version")
            @blockers << "history_entry_mismatch" if @versions.key?(id) && @versions[id] != version
            @versions[id] = version
          end
        end
        verify_coverage(batch)
        raw.fetch("exclusions").each do |entry|
          require_path("source_time_entry_id", entry.fetch("source_time_entry_id"))
        end
        TimeTracking::PayrollBatchPayloadValidator.new(payload: raw, start_date: @period.start_date, end_date: @period.end_date).validate!
        TimeTracking::ConnectionIdentity.validate!(source: source, payload: raw)
        @proof[:batch_sha256] = checksum if PayrollSourceSeal::DIGEST_PATTERN.match?(checksum)
      rescue TimeTracking::PayrollBatchPayloadValidator::Error, TimeTracking::ConnectionIdentity::Error, KeyError, ArgumentError, TypeError
        @blockers << "batch_integrity_mismatch"
      end

      def verify_coverage(batch)
        coverage = TimeTracking::CorrectionCoverage.new(batch)
        coverage.verify_complete!
        coverage.dispositions.each do |row|
          @blockers << "missing_correction_receipt" unless row.time_tracking_correction_receipt&.delivered_at
        end
      rescue ArgumentError
        @blockers << "allocation_mismatch"
      end

      def verify_external
        evidence = @external.stringify_keys
        @blockers << "batch_integrity_mismatch" unless evidence.fetch("checksum") == @proof[:batch_sha256]
        %w[entries shifts].each do |key|
          shifts = evidence.fetch(key, [])
          raise ArgumentError unless shifts.is_a?(Array) && shifts.all?(Hash)

          shifts.each { |shift| check_shift(shift.stringify_keys) }
        end
      end

      def verify_history(batch)
        snapshot = ExternalWorkforceSnapshot.where(company_id: @company_id, source_system: "aire").order(:id).last
        unless snapshot&.status == "verified" && ExternalWorkforceHistory::SnapshotVerifier.new.check(snapshot)[:verified]
          @blockers << "unverified_history"
          return
        end
        @proof.merge!(snapshot_id: snapshot.id, history_sha256: snapshot.bundle_sha256)
        if batch
          archived = snapshot.records.where(company_id: @company_id, record_type: "payroll_batch").map(&:payload)
            .select { |row| row["public_id"] == batch.external_batch_id }
          if archived.many? || archived.any? { |row| row["checksum"] != batch.external_batch_checksum }
            @blockers << "batch_integrity_mismatch"
          end
        end
        entries = snapshot.records.where(company_id: @company_id, record_type: "time_entry",
          source_id: @claims.map(&:source_time_entry_id)).index_by(&:source_id)
        @claims.group_by(&:source_time_entry_id).each do |id, rows|
          entry = entries[id]&.payload
          unless entry && entry["id"].to_s == id && entry["approval_status"] == "approved" &&
              rows.all? { |row| matches_history?(entry, row) }
            @blockers << "history_entry_mismatch"
          end
          next unless entry

          check_shift(entry)
          if rows.all? { |row| row.is_a?(TimeTrackingEntryAllocation) && row.source_kind == "current" }
            @blockers << "history_entry_mismatch" unless BigDecimal(entry["hours"].to_s, exception: false) == rows.sum(&:total_hours)
          end
        end
      end

      def matches_history?(entry, row)
        return false unless entry["work_date"] == row.original_work_date.iso8601
        return false if @versions.key?(row.source_time_entry_id) && @versions[row.source_time_entry_id] != entry["lock_version"]

        !row.is_a?(TimeTrackingEntryAllocation) || entry["user_id"].to_s == row.source_user_id
      end

      def check_date(date)
        if !date
          @blockers << "invalid_work_date"
        elsif date >= @boundary
          @blockers << "post_boundary_time_claimed"
        end
      end

      def check_shift(line)
        dates = line.slice("original_work_date", "work_date").values
        @blockers << "invalid_work_date" if dates.empty?
        dates.each { |value| check_date(date_value(value)) }
        return unless line["entry_method"] == "clock" || line["clock_in_at"] || line["clock_out_at"]

        unless %w[clock_in_at clock_out_at].all? { |key| line[key].to_s.match?(/(?:Z|[+-]\d{2}:?\d{2})\z/) }
          @blockers << "invalid_shift"
          return
        end
        start = Time.iso8601(line.fetch("clock_in_at"))
        finish = Time.iso8601(line.fetch("clock_out_at"))
        boundary = @boundary.in_time_zone(PayrollBusinessClock.zone)
        @blockers << "invalid_shift" unless finish > start
        @blockers << "post_boundary_time_claimed" if start >= boundary || finish > boundary
      rescue KeyError, ArgumentError, TypeError
        @blockers << "invalid_shift"
      end

      def date_value(value)
        return value if value.instance_of?(Date)
        Date.iso8601(value) if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      rescue Date::Error
        nil
      end

      def verify_payments
        committed = delivered = 0.to_d
        @used_checks = {}
        @proof[:payments] = @items.values.map do |item|
          @blockers << "invalid_payable_item" if item.company_id != @company_id || !item.net_pay || item.net_pay.negative? || item.payroll_reversed_at
          amount = item.net_pay.to_d
          committed += amount
          state, paid_on, paid, evidence_id = payment(item)
          if paid_on
            delivered += paid
            @blockers << "instrument_amount_mismatch" unless paid == amount
          elsif amount.positive?
            require_path("payroll_item_id", item.id)
            @blockers << "payment_not_delivered"
          end
          { payroll_item_id: item.id, state: state, evidence_id: evidence_id, paid_on: paid_on&.iso8601 }.compact
        end

        receipt = scope(PayrollRunReceipt).first
        if receipt
          frozen_net = BigDecimal(receipt.snapshot.fetch("totals").fetch("net_pay"))
          @blockers << "receipt_mismatch" unless frozen_net == committed && receipt.review_calculation_checksum == @proof[:review_sha256]
          committed = frozen_net
        end
        variance = committed - delivered
        @blockers << "payment_variance" unless variance.zero?
        @proof.merge!(committed_net: money(committed), delivered_net: money(delivered), variance: money(variance))
      end

      def money(value)
        whole, fraction = value.to_s("F").split(".")
        "#{whole}.#{fraction.ljust(2, '0')}"
      end

      def payment(item)
        return [ "zero_net" ] if item.net_pay.to_d.zero?
        return [ "voided" ] if item.voided? || item.payroll_reversed_at

        history = item.check_events.sort_by { |event| [ event.created_at, event.id ] }
        voids = history.select { |event| event.event_type == "voided" }.index_by(&:check_number)
        deliveries = history.select { |event| event.event_type == "delivered" }
        reconciled = item.check_reconciliation_events.sort_by { |event| [ event.created_at, event.id ] }.index_by(&:check_number)
        cleared = reconciled.values.select { |event| event.event_type == "cleared" }
        if deliveries.count { |event| event.check_number == item.check_number } > 1 ||
            deliveries.any? { |event| event.check_number != item.check_number && (!voids[event.check_number] || voids[event.check_number].id < event.id) } ||
            cleared.any? { |event| event.check_number != item.check_number }
          @blockers << "duplicate_paying_path"
        end
        confirmation = item.direct_deposit_payment_confirmation
        if item.payment_delivery_method == "direct_deposit"
          return [ "unconfirmed" ] unless confirmation&.historical_evidence_valid?
          return [ "settled", confirmation.settled_on, item.net_pay, confirmation.id ]
        end
        @blockers << "duplicate_paying_path" if confirmation
        return [ "unissued" ] unless item.payment_delivery_method == "paper_check" && item.check_number.present?

        number = item.check_number
        @used_checks[number] ||= item.id
        @blockers << "duplicate_paying_path" if @used_checks[number] != item.id
        if item.replaced_check_number
          previous = voids[item.replaced_check_number]
          replacement = history.reverse.find { |event| event.event_type == "replaced" && event.check_number == number }
          @blockers << "invalid_replacement_chain" unless previous && replacement && previous.id < replacement.id
        end
        return [ "voided" ] if voids.key?(number)
        status = CheckReconciliationStatus.for(item)
        return [ status ] if status == "replacement_required"
        head = history.reverse.find { |event| event.check_number == number && event.event_type.in?(%w[delivered replaced renumbered]) }
        if status == "cleared"
          event = reconciled.fetch(number)
          unless head&.historical_delivery_evidence_valid? && event.effective_on.between?(head.effective_on, @today) &&
              event.company_id == @company_id && event.pay_period_id == item.pay_period_id
            return [ "invalid_clearance" ]
          end
          return [ "cleared", event.effective_on, event.amount, event.id ]
        end

        if head&.historical_delivery_evidence_valid?
          return [ "delivered", head.effective_on, item.net_pay, head.id ]
        end
        return [ "printed" ] if item.check_printed_at

        [ item.check_prepared? ? "prepared" : "unissued" ]
      end

      def require_path(kind, id, due: nil, owner: nil)
        @required[[ kind, id.to_s ]] = { due: due, owner: owner }
      end

      def verify_obligations
        scope(PayPeriodExcludedEmployee).ids.each { |id| require_path("excluded_employee_id", id) }
        verify_corrections
        converted_obligations if defined?(::ExternalWorkforcePayrollObligation)

        paths = {}
        @remaining.each do |input|
          row = input.stringify_keys
          keys = row.keys & %w[payroll_item_id excluded_employee_id source_time_entry_id disposition_id external_obligation_id obligation_id]
          key = [ keys.first, row[keys.first].to_s ]
          if !keys.one? || key.last.blank? || (!@required.key?(key) && keys.first != "obligation_id")
            @blockers << "unknown_obligation"
          end
          @blockers << "duplicate_paying_path" if paths.key?(key)
          paths[key] = row
        end
        keys = (@required.keys | paths.keys).sort_by(&:to_s)
        @proof[:obligation_count] = keys.size
        evidence = keys.map do |key|
          row = paths.fetch(key, {})
          policy = @required.fetch(key, {})
          owner = row["owner_system"]
          due = date_value(row["due_on"])
          count = row["paying_path_count"]
          @blockers << "missing_owner" unless OWNERS.include?(owner)
          @blockers << "owner_mismatch" if policy[:owner] && policy[:owner] != owner
          @blockers << "missing_paying_path" unless count.is_a?(Integer) && count.positive?
          @blockers << "duplicate_paying_path" if count.is_a?(Integer) && count > 1
          @blockers << "missing_payment_deadline" unless due
          @blockers << "missed_payment_deadline" if [ due, policy[:due] ].compact.any? { |date| date < @today }
          if (due && policy[:due] && due > policy[:due]) || row.fetch("timely_payment_path", true) != true
            @blockers << "untimely_payment_path"
          end
          [ key, owner, due&.iso8601, count ]
        end
        @proof[:obligations_sha256] = TimeTracking::CanonicalPayload.checksum(evidence)
      end

      def verify_corrections
        plans = scope(PayrollLateCorrectionDisposition).includes(:target_pay_period, deliveries: :target_pay_period)
        plans = plans.where(payroll_source_seal_id: @staff.id..) if @staff
        plans.each do |plan|
          target = plan.effective_target_pay_period
          previous = [ plan.target_pay_period, *plan.deliveries.map(&:target_pay_period) ].compact.uniq - [ target ]
          @blockers << "duplicate_paying_path" if previous.any? { |run| run.committed? && !run.voided? && !run.parallel_run? }
          owner = plan.paying_path == "corrective_paycheck" ? "correction_run" : "native_payroll"
          if target && !valid_target?(target, plan)
            @blockers << "invalid_correction_target"
          elsif target && target.pay_date > plan.deliver_by
            @blockers << "untimely_payment_path"
          elsif plan.delivered? && correction_paid?(plan, target)
            next
          end
          require_path("disposition_id", plan.id, due: plan.deliver_by, owner: owner)
        end
      end

      def valid_target?(target, plan)
        return false if target.company_id != @company_id || target.id == @period_id || target.voided? ||
          target.parallel_run? || target.training_baseline? || target.retired_history? || target.pay_date.nil?

        if plan.paying_path == "corrective_paycheck"
          target.supplemental? && target.corrects_pay_period_id == @period_id
        else
          target.regular_cycle? && target.regular_run? && target.start_date >= @boundary
        end
      end

      # A linked commit closes the workflow's delivery flag. It does not
      # establish that a check or transfer reached the affected workers.
      def correction_paid?(plan, target)
        workers = plan.changes_summary.filter_map { |change| change["employee_id"] }.uniq
        items = target.payroll_items.where(company_id: @company_id).where("net_pay > 0")
        items = items.where(employee_id: workers) if workers.any?
        return false if items.empty? || (workers - items.map(&:employee_id)).any?

        items.all? do |item|
          _, date, amount = payment(item)
          @blockers << "missed_payment_deadline" if date && date > plan.deliver_by
          date && amount == item.net_pay
        end
      end

      def converted_obligations
        rows = ::ExternalWorkforcePayrollObligation.where(company_id: @company_id, source_system: "aire")
        rows.where(pay_period_id: @period_id).or(rows.where(target_pay_period_id: @period_id))
          .or(rows.where(original_work_date: @period.start_date..@period.end_date))
          .or(rows.where("work_period_start <= ? AND work_period_end >= ?", @period.end_date, @period.start_date)).each do |row|
          next if row.closed_obligation? || row.obligation_kind == "open_statement_request"

          unless row.checksum_status == "verified" && row.reconciliation_status == "reconciled" &&
              row.original_checksum == row.recomputed_checksum
            @blockers << "unreconciled_history"
          end
          require_path("external_obligation_id", row.id, due: row.action_due_on)
        end
      end
    end
  end
end
