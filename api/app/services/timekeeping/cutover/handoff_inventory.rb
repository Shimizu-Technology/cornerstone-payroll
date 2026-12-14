# frozen_string_literal: true

module Timekeeping
  module Cutover
    # The dated inventory of everything that touches the AIRE -> native time
    # handoff (p4.01, #892). Strictly read-only and dark: it reads inside a
    # savepoint that is always rolled back with the transaction forced
    # read-only, so the database itself refuses any write. Nothing is sent
    # outward and the packet carries no personal data: only ids, dates, codes,
    # counts and decimal totals.
    #
    # Two words are easy to mix up here. The legacy and native owners are the
    # time regimes that govern a pay period (AIRE time through the last legacy
    # payroll, or Payroll's own native time). Every payable item is still paid
    # by exactly one Payroll run; the inventory proves each one has one owner.
    #
    #   packet = Timekeeping::Cutover::HandoffInventory.new(
    #     company: company, native_effective_on: Date.new(2027, 1, 1),
    #     external_ownership_snapshot: snapshot_from_aire_services
    #   ).call
    #   packet["ready_for_cutover"] # => false while any blocker remains
    class HandoffInventory
      PACKET_VERSION = 1

      LEGACY_OWNER = "legacy_last_payroll"
      NATIVE_OWNER = "native_payroll"
      OWNERS = [ LEGACY_OWNER, NATIVE_OWNER ].freeze

      LEGACY_PERIOD = "legacy_period"
      NATIVE_PERIOD = "native_period"
      BOUNDARY_SPANNING = "boundary_spanning"

      OPEN_RUN_STATUSES = %w[draft calculated approved].freeze
      OPEN_SOURCE_PROCESSING_STATUSES = %w[imported committed payment_failed].freeze
      FENCE_NOT_YET_DEPLOYED = "fence_not_yet_deployed"
      ENFORCING_FENCE_STATES = %w[activating_native native_active rolling_back_to_legacy].freeze
      FENCE_STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze

      # What an operator may still do to an item owned by the last legacy
      # period. The handoff must leave every one of these in place.
      PERMITTED_ACTIONS = {
        "uncommitted_payroll_run" => %w[calculate approve commit void],
        "prepared_payroll_check" => %w[print deliver void replace],
        "replacement_payroll_check" => %w[print deliver void],
        "voided_check_awaiting_replacement" => %w[replace],
        "prepared_standalone_check" => %w[print mark_paid void],
        "late_correction_disposition" => %w[link_delivery pay],
        "external_batch_obligation" => %w[sync_source_status]
      }.freeze

      Period = Struct.new(:id, :start_date, :end_date, :pay_date, :status, :cycle, :run_purpose, :correction_status,
        :parallel_run, :test_workspace_role, keyword_init: true)

      # The fence seam. PeriodOwnershipFence (p3.16, #889) is not on every
      # branch, so every read of it goes through here: absent constant or table
      # means "fence_not_yet_deployed", never an error.
      module FenceSeam
        module_function

        def deployed?
          defined?(::TimekeepingPeriodOwnershipFence) &&
            ::TimekeepingPeriodOwnershipFence.respond_to?(:table_exists?) &&
            ::TimekeepingPeriodOwnershipFence.table_exists?
        rescue ActiveRecord::ActiveRecordError
          false
        end

        # The company's recorded fence as plain values, or nil when it has none.
        def recorded_for(company)
          row = ::TimekeepingPeriodOwnershipFence.find_by(company_id: company.id)
          return unless row

          {
            "state" => row.state.to_s,
            "activation_generation" => row.activation_generation,
            "native_effective_on" => row.native_effective_on&.iso8601,
            "time_tracking_source_id" => row.try(:time_tracking_source_id)
          }
        end
      end

      def initialize(company:, native_effective_on:, external_ownership_snapshot: nil)
        @company = company
        @native_effective_on = coerce_date!(native_effective_on)
        @external = external_ownership_snapshot
        @blockers = []
        @warnings = []
      end

      attr_reader :company, :native_effective_on

      # Returns the JSON-safe packet with its SHA-256 digest.
      def call
        packet = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("SET LOCAL transaction_read_only = on")
          packet = build_packet
          raise ActiveRecord::Rollback
        end
        packet.merge("digest" => TimeTracking::CanonicalPayload.checksum(packet))
      end

      private

      def build_packet
        periods = load_periods
        classify_boundary_blockers(periods)
        period_index = periods.index_by(&:id)
        evidence = period_evidence(periods)

        drafts = precreated_drafts(periods, evidence)
        calendars = published_calendars(period_index)
        ownership = ownership_section(calendars)
        items = open_payable_items(periods, period_index, evidence)
        check_paying_paths(items)
        check_legacy_actions(items, period_index)

        {
          "packet_version" => PACKET_VERSION,
          "company_id" => company.id,
          "native_effective_on" => native_effective_on.iso8601,
          "periods" => periods_section(periods, items),
          "precreated_drafts" => drafts,
          "published_calendars" => calendars,
          "recorded_ownership" => ownership,
          "open_payable_items" => items_section(items),
          "native_activity" => native_activity,
          "blockers" => sorted_findings(@blockers),
          "warnings" => sorted_findings(@warnings),
          "ready_for_cutover" => @blockers.empty?
        }
      end

      # -- periods -----------------------------------------------------------

      def load_periods
        PayPeriod.where(company_id: company.id).order(:start_date, :end_date, :id).map do |row|
          Period.new(id: row.id, start_date: row.start_date, end_date: row.end_date, pay_date: row.pay_date,
            status: row.status, cycle: row.cycle, run_purpose: row.run_purpose, correction_status: row.correction_status,
            parallel_run: row.parallel_run, test_workspace_role: row.test_workspace_role)
        end
      end

      def classification_for(period)
        if period.start_date < native_effective_on && period.end_date >= native_effective_on
          BOUNDARY_SPANNING
        elsif period.end_date < native_effective_on
          LEGACY_PERIOD
        else
          NATIVE_PERIOD
        end
      end

      def classify_boundary_blockers(periods)
        periods.each do |period|
          next unless classification_for(period) == BOUNDARY_SPANNING

          block("boundary_spanning_period", "pay_period", period.id,
            "A pay period crosses the native effective date, so no single owner can hold it.")
        end
      end

      def periods_section(periods, items)
        counts = Hash.new(0)
        periods.each { |period| counts[classification_for(period)] += 1 }
        item_period_ids = items.map { |item| item["pay_period_id"] }.compact.to_set
        last_legacy_end = periods.select { |p| classification_for(p) == LEGACY_PERIOD }.map(&:end_date).max

        detail = periods.filter_map do |period|
          klass = classification_for(period)
          last_legacy = klass == LEGACY_PERIOD && period.end_date == last_legacy_end
          settled_legacy = klass == LEGACY_PERIOD && period.status == "committed" && !item_period_ids.include?(period.id)
          next if settled_legacy && !last_legacy

          {
            "pay_period_id" => period.id, "classification" => klass,
            "start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601,
            "pay_date" => period.pay_date.iso8601, "status" => period.status, "cycle" => period.cycle,
            "run_purpose" => period.run_purpose, "last_legacy_period" => last_legacy
          }
        end

        {
          "total" => periods.size,
          "counts" => { LEGACY_PERIOD => counts[LEGACY_PERIOD], NATIVE_PERIOD => counts[NATIVE_PERIOD],
                        BOUNDARY_SPANNING => counts[BOUNDARY_SPANNING] },
          "detail" => detail
        }
      end

      # Which time path each period already carries evidence for.
      def period_evidence(periods)
        ids = periods.map(&:id)
        imports = TimeTrackingImport.where(pay_period_id: ids).group(:pay_period_id).count
        applied = TimeTrackingImport.where(pay_period_id: ids, status: "applied").distinct.pluck(:pay_period_id).to_set
        native_applied = NativeTimePayApplication.where(pay_period_id: ids).distinct.pluck(:pay_period_id).to_set
        calendar_periods = AirePayrollCalendarPeriod.where(pay_period_id: ids).distinct.pluck(:pay_period_id).to_set
        { imports: imports, applied_imports: applied, native_applications: native_applied, calendars: calendar_periods }
      end

      # -- precreated drafts -------------------------------------------------

      def precreated_drafts(periods, evidence)
        rows = periods.select do |period|
          classification_for(period) == NATIVE_PERIOD && OPEN_RUN_STATUSES.include?(period.status) &&
            period.correction_status != "voided"
        end

        rows.map do |period|
          imports = evidence[:imports][period.id].to_i
          calendar = evidence[:calendars].include?(period.id)
          if imports.positive?
            block("precreated_draft_has_external_import", "pay_period", period.id,
              "A pay period on or after the native effective date already carries an external time import.")
          end
          if calendar
            block("precreated_draft_has_published_calendar", "pay_period", period.id,
              "A pay period on or after the native effective date already has a published external calendar.")
          end
          {
            "pay_period_id" => period.id, "status" => period.status,
            "start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601,
            "external_import_count" => imports, "has_published_calendar" => calendar
          }
        end
      end

      # -- published external calendars --------------------------------------

      def published_calendars(period_index)
        calendar_periods = AirePayrollCalendarPeriod.where(company_id: company.id).includes(:publications).order(:id)
        calendar_periods.flat_map do |calendar|
          period = period_index[calendar.pay_period_id]
          next [] unless period

          klass = classification_for(period)
          allowed = klass == LEGACY_PERIOD
          calendar.publications.map do |publication|
            pending = publication.delivery_status != "delivered"
            if !allowed && pending
              block("pending_delivery_for_native_period", "calendar_publication", publication.id,
                "An external calendar delivery is still pending for a period on or after the native effective date.")
            elsif !allowed
              block("blocked_external_calendar", "calendar_publication", publication.id,
                "A published external calendar covers a period on or after the native effective date.")
            elsif pending
              warn_about("pending_last_legacy_delivery", "calendar_publication", publication.id,
                "A last-legacy calendar delivery is still pending. It is permitted and must finish before cutover.")
            end
            {
              "calendar_period_id" => calendar.id, "publication_id_ref" => publication.id,
              "external_pay_period_id" => calendar.external_pay_period_id,
              "pay_period_id" => period.id, "schedule_version" => publication.schedule_version,
              "delivery_status" => publication.delivery_status, "pending" => pending,
              "classification" => klass, "disposition" => allowed ? "allowed_last_legacy" : "blocked"
            }
          end
        end.sort_by { |row| [ row["calendar_period_id"], row["schedule_version"] ] }
      end

      # -- two-service recorded ownership ------------------------------------

      def ownership_section(calendars)
        payroll = payroll_recorded_ownership
        external = reconcile_external(payroll, calendars)
        { "payroll" => payroll, "external" => external }
      end

      def payroll_recorded_ownership
        sources = TimeTrackingSource.where(company_id: company.id).order(:id).map do |source|
          {
            "time_tracking_source_id" => source.id, "source_type" => source.source_type, "active" => source.active,
            "cutoff_enforcement_starts_on" => source.cutoff_enforcement_starts_on&.iso8601,
            "calendar_source_state" => source.payroll_calendar_source_state.to_h["status"],
            "identity_pinned" => source.remote_identity_pinned?
          }
        end

        fence = if FenceSeam.deployed?
          recorded = FenceSeam.recorded_for(company)
          if recorded.nil?
            block("fence_missing", "company", company.id, "Payroll has no recorded period ownership fence for this company.")
            { "seam" => "deployed", "recorded" => false }
          else
            check_recorded_fence(recorded)
            { "seam" => "deployed", "recorded" => true }.merge(recorded)
          end
        else
          { "seam" => FENCE_NOT_YET_DEPLOYED, "recorded" => false }
        end

        { "sources" => sources, "fence" => fence }
      end

      def check_recorded_fence(recorded)
        unless FENCE_STATES.include?(recorded["state"])
          block("fence_state_unknown", "company", company.id, "Payroll's recorded fence is in an unknown state.")
        end
        return if recorded["native_effective_on"] == native_effective_on.iso8601

        block("fence_native_effective_on_mismatch", "company", company.id,
          "Payroll's recorded fence is for a different native effective date.")
      end

      def reconcile_external(payroll, calendars)
        if @external.nil?
          block("external_ownership_snapshot_missing", "company", company.id,
            "No ownership snapshot from the external service was supplied.")
          return { "supplied" => false }
        end
        snapshot = normalize_snapshot(@external)
        return { "supplied" => true, "valid" => false } unless snapshot

        compare_external_dates(snapshot)
        compare_external_fence(snapshot, payroll.fetch("fence"))
        compare_external_source(snapshot)
        compare_external_calendars(snapshot, calendars)
        {
          "supplied" => true, "valid" => true, "fence_state" => snapshot["fence_state"],
          "activation_generation" => snapshot["activation_generation"],
          "native_effective_on" => snapshot["native_effective_on"]&.iso8601,
          "calendar_count" => snapshot["calendars"].size
        }
      end

      # nil (with a blocker recorded) when the snapshot cannot be trusted.
      def normalize_snapshot(raw)
        unless raw.respond_to?(:to_h) && raw.to_h.is_a?(Hash)
          return invalid_snapshot("The external ownership snapshot is not a hash.")
        end

        data = raw.to_h.deep_stringify_keys
        state = data["fence_state"]
        unless state.nil? || FENCE_STATES.include?(state)
          return invalid_snapshot("The external ownership snapshot reports an unknown fence state.")
        end

        generation = data["activation_generation"]
        unless generation.nil? || (generation.is_a?(Integer) && generation >= 0)
          return invalid_snapshot("The external ownership snapshot has an invalid generation.")
        end

        effective = parse_snapshot_date(data["native_effective_on"])
        return invalid_snapshot("The external ownership snapshot has an invalid native effective date.") if effective == :invalid

        calendars = Array(data["calendars"])
        unless calendars.all?(Hash)
          return invalid_snapshot("The external ownership snapshot has an invalid calendar list.")
        end

        parsed = calendars.map { |entry| entry.stringify_keys.merge("start_date" => parse_snapshot_date(entry.stringify_keys["start_date"])) }
        return invalid_snapshot("The external ownership snapshot has an invalid calendar date.") if parsed.any? { |entry| entry["start_date"] == :invalid }

        { "fence_state" => state, "activation_generation" => generation, "native_effective_on" => effective,
          "source_instance_id" => data["source_instance_id"], "calendars" => parsed }
      end

      def invalid_snapshot(message)
        block("external_ownership_snapshot_invalid", "company", company.id, message)
        nil
      end

      def parse_snapshot_date(value)
        return if value.nil?

        Date.iso8601(value.to_s)
      rescue Date::Error
        :invalid
      end

      def compare_external_dates(snapshot)
        effective = snapshot["native_effective_on"]
        return if effective.nil? || effective == native_effective_on

        block("external_native_effective_on_mismatch", "company", company.id,
          "The external service recorded a different native effective date.")
      end

      def compare_external_fence(snapshot, fence)
        external_state = snapshot["fence_state"]
        if fence["seam"] == FENCE_NOT_YET_DEPLOYED
          if ENFORCING_FENCE_STATES.include?(external_state)
            block("external_fence_ahead_of_payroll", "company", company.id,
              "The external service has fenced its clock but Payroll has no fence to record it.")
          end
          return
        end
        return unless fence["recorded"]

        if external_state.nil?
          block("external_fence_state_missing", "company", company.id, "The external service reported no fence state.")
        elsif external_state != fence["state"]
          block("ownership_state_mismatch", "company", company.id,
            "Payroll and the external service record different ownership states.")
        end
        generation = snapshot["activation_generation"]
        return if generation.nil? || generation == fence["activation_generation"]

        block("ownership_generation_mismatch", "company", company.id,
          "Payroll and the external service record different activation generations.")
      end

      def compare_external_source(snapshot)
        expected = TimeTrackingSource.where(company_id: company.id, active: true).pick(:expected_source_instance_id)
        reported = snapshot["source_instance_id"]
        return if expected.blank? || reported.blank? || expected.to_s.downcase == reported.to_s.downcase

        block("source_instance_mismatch", "company", company.id,
          "The external service reports a different source instance than the one Payroll pinned.")
      end

      def compare_external_calendars(snapshot, calendars)
        ours = calendars.select { |row| row["delivery_status"] == "delivered" }.group_by { |row| row["external_pay_period_id"] }
        theirs = snapshot["calendars"].group_by { |entry| entry["external_pay_period_id"].to_s }

        snapshot["calendars"].each do |entry|
          if entry["start_date"].is_a?(Date) && entry["start_date"] >= native_effective_on
            block("blocked_external_calendar_reported", "external_calendar", entry["external_pay_period_id"].to_s,
              "The external service holds a calendar on or after the native effective date.")
          end
          recorded = ours[entry["external_pay_period_id"].to_s]
          if recorded.nil?
            block("external_calendar_unknown_to_payroll", "external_calendar", entry["external_pay_period_id"].to_s,
              "The external service holds a calendar Payroll has no delivered record of.")
          elsif recorded.map { |row| row["schedule_version"] }.max != entry["schedule_version"]
            block("calendar_publication_mismatch", "external_calendar", entry["external_pay_period_id"].to_s,
              "Payroll and the external service hold different calendar versions.")
          end
        end

        (ours.keys - theirs.keys).each do |external_id|
          block("payroll_calendar_missing_externally", "external_calendar", external_id,
            "Payroll delivered a calendar the external service does not report.")
        end
      end

      # -- open payable items ------------------------------------------------

      def open_payable_items(periods, period_index, evidence)
        items = []
        items.concat(uncommitted_runs(periods))
        items.concat(payroll_instruments(period_index))
        items.concat(standalone_instruments)
        items.concat(late_corrections(period_index))
        items.concat(external_batch_obligations(period_index))
        items.each { |item| assign_owner(item, period_index, evidence) }
        items.sort_by { |item| [ item["kind"], item["id"] ] }
      end

      def uncommitted_runs(periods)
        runs = periods.select do |period|
          OPEN_RUN_STATUSES.include?(period.status) && period.correction_status != "voided" &&
            !period.parallel_run && period.test_workspace_role.nil?
        end
        totals = PayrollItem.where(pay_period_id: runs.map(&:id), voided: false, payroll_reversed_at: nil)
          .group(:pay_period_id).pluck(:pay_period_id, Arel.sql("COUNT(*)"), Arel.sql("COALESCE(SUM(gross_pay), 0)"),
            Arel.sql("COALESCE(SUM(net_pay), 0)")).to_h { |id, count, gross, net| [ id, [ count, gross, net ] ] }

        runs.filter_map do |period|
          count, gross, net = totals[period.id]
          next unless count.to_i.positive?

          { "kind" => "uncommitted_payroll_run", "id" => period.id, "pay_period_id" => period.id, "state" => period.status,
            "item_count" => count.to_i, "gross_total" => decimal(gross), "net_total" => decimal(net) }
        end
      end

      def payroll_instruments(period_index)
        scope = PayrollItem.where(company_id: company.id, payroll_reversed_at: nil).where.not(check_number: nil)
        open_numbers = scope.where(voided: false, check_printed_at: nil)
          .pluck(:id, :pay_period_id, :replaced_check_number, :check_prepared_at, :net_pay)
        rows = open_numbers.filter_map do |id, pay_period_id, replaced, prepared_at, net|
          period = period_index[pay_period_id]
          next if period.nil? || period.correction_status == "voided"

          replacement = replaced.present?
          { "kind" => replacement ? "replacement_payroll_check" : "prepared_payroll_check", "id" => id,
            "pay_period_id" => pay_period_id, "state" => prepared_at.present? ? "prepared" : "unprinted",
            "net_total" => decimal(net) }
        end

        voided = scope.where(voided: true).pluck(:id, :pay_period_id, :net_pay).filter_map do |id, pay_period_id, net|
          period = period_index[pay_period_id]
          next if period.nil? || period.correction_status == "voided"

          { "kind" => "voided_check_awaiting_replacement", "id" => id, "pay_period_id" => pay_period_id,
            "state" => "voided", "net_total" => decimal(net) }
        end
        rows + voided
      end

      def standalone_instruments
        checks = NonEmployeeCheck.active.where(company_id: company.id, voided: false, paid_at: nil, printed_at: nil)
          .where("check_number IS NOT NULL OR prepared_at IS NOT NULL")
        checks.pluck(:id, :pay_period_id, :prepared_at, :amount, :payment_date).map do |id, pay_period_id, prepared_at, amount, payment_date|
          { "kind" => "prepared_standalone_check", "id" => id, "pay_period_id" => pay_period_id,
            "state" => prepared_at.present? ? "prepared" : "unprinted", "net_total" => decimal(amount),
            "dated_on" => payment_date&.iso8601 }
        end
      end

      def late_corrections(period_index)
        dispositions = PayrollLateCorrectionDisposition.where(company_id: company.id)
          .includes(:target_pay_period, deliveries: :target_pay_period).order(:id)
        dispositions.reject(&:delivered?).map do |disposition|
          target = disposition.effective_target_pay_period
          { "kind" => "late_correction_disposition", "id" => disposition.id, "pay_period_id" => disposition.pay_period_id,
            "target_pay_period_id" => target&.id, "state" => "open", "paying_path" => disposition.paying_path,
            "deliver_by" => disposition.deliver_by.iso8601, "delivery_count" => disposition.deliveries.size,
            "target_known" => target.present?, "_target_period" => target && period_index[target.id] }
        end
      end

      def external_batch_obligations(period_index)
        imports = TimeTrackingImport.where(company_id: company.id, status: "applied",
          source_processing_status: OPEN_SOURCE_PROCESSING_STATUSES).order(:id)
        imports.pluck(:id, :pay_period_id, :source_processing_status).filter_map do |id, pay_period_id, processing|
          period = period_index[pay_period_id]
          next if period.nil? || period.correction_status == "voided"

          { "kind" => "external_batch_obligation", "id" => id, "pay_period_id" => pay_period_id,
            "state" => processing == "payment_failed" ? "held" : "unpaid", "source_processing_status" => processing }
        end
      end

      # One owner per item, and the claims behind it. Exactly one claim is a
      # clean item; none or two is a blocker.
      def assign_owner(item, period_index, evidence)
        claims = Set.new
        target_period = item.delete("_target_period")
        period = period_index[item["pay_period_id"]]

        if item["kind"] == "late_correction_disposition"
          claims << (target_period ? owner_for_period(target_period) : owner_for_date(Date.iso8601(item["deliver_by"])))
        elsif item["kind"] == "prepared_standalone_check" && period.nil?
          claims << owner_for_date(item["dated_on"] ? Date.iso8601(item["dated_on"]) : nil)
        elsif period
          claims << owner_for_period(period)
          claims << LEGACY_OWNER if evidence[:applied_imports].include?(period.id)
          claims << NATIVE_OWNER if evidence[:native_applications].include?(period.id)
        end
        claims.delete(nil)

        item["owner_system"] = claims.size == 1 ? claims.first : nil
        item["paying_path_count"] = claims.size
        item["claims"] = claims.to_a.sort
        item["permitted_actions"] = PERMITTED_ACTIONS.fetch(item["kind"])
      end

      def owner_for_period(period)
        case classification_for(period)
        when LEGACY_PERIOD then LEGACY_OWNER
        when NATIVE_PERIOD then NATIVE_OWNER
        end
      end

      def owner_for_date(date)
        return if date.nil?

        date < native_effective_on ? LEGACY_OWNER : NATIVE_OWNER
      end

      def check_paying_paths(items)
        items.each do |item|
          next if item["paying_path_count"] == 1

          code = item["paying_path_count"].zero? ? "open_item_without_owner" : "paying_path_conflict"
          block(code, item["kind"], item["id"], "An open payable item must have exactly one owner.")
        end
      end

      # The handoff only fences dated periods (start on or after the native
      # effective date). A last-legacy item sits before that date, so every
      # action on it stays open; this derives that from the dates rather than
      # assuming it.
      def check_legacy_actions(items, period_index)
        items.each do |item|
          next unless item["owner_system"] == LEGACY_OWNER

          period = period_index[item["pay_period_id"]]
          fenced = period.present? && period.start_date >= native_effective_on
          item["actions_closed_by_handoff"] = fenced ? item["permitted_actions"] : []
          if item["permitted_actions"].blank? || fenced
            block("legacy_actions_removed", item["kind"], item["id"], "A last-legacy item has lost its permitted actions.")
          end
        end
      end

      def items_section(items)
        by_owner = items.group_by { |item| item["owner_system"] || "unowned" }
        by_kind = items.group_by { |item| item["kind"] }
        {
          "total" => items.size,
          "by_owner" => by_owner.transform_values(&:size).sort.to_h,
          "by_kind" => by_kind.transform_values(&:size).sort.to_h,
          "all_single_owner" => items.all? { |item| item["paying_path_count"] == 1 },
          "legacy_actions_intact" => items.select { |item| item["owner_system"] == LEGACY_OWNER }
            .all? { |item| item["permitted_actions"].present? && item["actions_closed_by_handoff"] == [] },
          "items" => items
        }
      end

      # -- native activity ---------------------------------------------------

      def native_activity
        shifts = TimekeepingShift.where(company_id: company.id).where.not(status: "undone")
        {
          "native_punches_on_or_after_effective_date" => shifts.where(clock_in_work_date: native_effective_on..).count,
          "open_native_shifts" => TimekeepingShift.where(company_id: company.id).active.count
        }
      end

      # -- helpers -----------------------------------------------------------

      def block(code, subject_type, subject_id, message)
        @blockers << finding(code, subject_type, subject_id, message)
      end

      def warn_about(code, subject_type, subject_id, message)
        @warnings << finding(code, subject_type, subject_id, message)
      end

      def finding(code, subject_type, subject_id, message)
        { "code" => code, "subject_type" => subject_type, "subject_id" => subject_id.to_s, "message" => message }
      end

      def sorted_findings(list)
        list.uniq.sort_by { |entry| [ entry["code"], entry["subject_type"], entry["subject_id"] ] }
      end

      def decimal(value)
        BigDecimal(value.to_s).to_s("F")
      end

      def coerce_date!(value)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        Date.iso8601(value.to_s)
      rescue Date::Error
        raise ArgumentError, "native_effective_on must be a date (YYYY-MM-DD)"
      end
    end
  end
end
