# frozen_string_literal: true

module Timekeeping
  module Cutover
    # The dated inventory of everything that touches the AIRE -> native time
    # handoff (p4.01, #892). Strictly read-only and dark: it reads inside a
    # savepoint that is always rolled back with the transaction forced
    # read-only, so the database itself refuses any write. Nothing is sent
    # outward and the packet carries no personal data: only ids, dates, codes,
    # counts and decimal totals. Text from the external snapshot is never
    # copied into the packet: ids are checked against a strict format first and
    # a malformed one is reported by position only.
    #
    # Two words are easy to mix up here. The legacy and native owners are the
    # time regimes that govern a pay period (AIRE time through the last legacy
    # payroll, or Payroll's own native time). Every payable item is still paid
    # by exactly one executable path; each item lists its `paying_paths` as
    # record ids, and anything other than exactly one is a blocker.
    #
    # The inventory fails closed. It is never ready while the period ownership
    # fence is undeployed or unrecorded, or while the external service's
    # snapshot is missing or incomplete.
    #
    #   packet = Timekeeping::Cutover::HandoffInventory.new(
    #     company: company, native_effective_on: Date.new(2027, 1, 1),
    #     external_ownership_snapshot: snapshot_from_aire_services
    #   ).call
    #   packet["ready_for_cutover"] # => false while any blocker remains
    class HandoffInventory
      PACKET_VERSION = 2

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
      UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

      # What an operator may still do to an item owned by the last legacy
      # period. The handoff must leave every one of these in place.
      PERMITTED_ACTIONS = {
        "uncommitted_payroll_run" => %w[calculate approve commit void],
        "prepared_payroll_check" => %w[print deliver void replace],
        "printed_payroll_check" => %w[deliver void reprint replace],
        "replacement_payroll_check" => %w[print deliver void],
        "voided_check_awaiting_replacement" => %w[replace],
        "prepared_standalone_check" => %w[print mark_paid void],
        "printed_standalone_check" => %w[mark_paid void],
        "late_correction_disposition" => %w[link_delivery pay],
        "external_batch_obligation" => %w[sync_source_status],
        "external_batch_held_exclusion" => %w[review_held_time]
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

      # Native Payroll writes still in flight, counted the way the fence counts
      # them before it lets a rollback complete (p3.16, #889): shifts left open,
      # uncommitted periods on or after the date that hold native punches, and
      # completed native shifts no pay period has picked up. Counts only.
      def self.native_in_flight(company:, native_effective_on:)
        shifts = TimekeepingShift.where(company_id: company.id)
        open_shifts = shifts.active.count
        unclosed = PayPeriod.where(company_id: company.id).where.not(status: "committed")
          .where("start_date >= ?", native_effective_on).where("correction_status IS DISTINCT FROM 'voided'")
          .where(<<~SQL.squish, company.id).count
            EXISTS (SELECT 1 FROM timekeeping_shifts s WHERE s.company_id = ? AND s.status NOT IN ('undone', 'withdrawn')
              AND s.clock_in_work_date BETWEEN pay_periods.start_date AND pay_periods.end_date)
          SQL
        uncovered = shifts.where(status: "completed")
          .where("clock_in_work_date >= :on OR clock_out_work_date >= :on", on: native_effective_on)
          .where(<<~SQL.squish, company.id).count
            NOT EXISTS (SELECT 1 FROM pay_periods p WHERE p.company_id = ? AND p.correction_status IS DISTINCT FROM 'voided'
              AND timekeeping_shifts.clock_in_work_date BETWEEN p.start_date AND p.end_date)
          SQL
        { "open_shifts" => open_shifts, "unclosed_native_periods" => unclosed, "uncovered_native_shifts" => uncovered,
          "unhandled" => open_shifts + unclosed + uncovered }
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

        calendars = published_calendars(period_index)
        drafts = precreated_drafts(periods, evidence, calendars)
        ownership = ownership_section(calendars)
        items, closed_voids = open_payable_items(periods, period_index, evidence)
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
          "open_payable_items" => items_section(items, closed_voids),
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

      # The records that already tie each period to one time path.
      def period_evidence(periods)
        ids = periods.map(&:id)
        imports = TimeTrackingImport.where(pay_period_id: ids).group(:pay_period_id).count
        applied = TimeTrackingImport.where(pay_period_id: ids, status: "applied").order(:id).pluck(:pay_period_id, :id)
          .group_by(&:first).transform_values { |rows| rows.map(&:last) }
        native = NativeTimePayApplication.where(pay_period_id: ids).order(:id).pluck(:pay_period_id, :id)
          .group_by(&:first).transform_values { |rows| rows.map(&:last) }
        { imports: imports, applied_imports: applied, native_applications: native }
      end

      # -- precreated drafts -------------------------------------------------

      # Unfinished periods that already exist on or after the effective date.
      # A plain one is expected and listed. One that already holds external
      # time (an import, or a calendar that is delivered or still pending) is a
      # blocker. A calendar AIRE never applied (rejected, expired or
      # superseded) is not.
      def precreated_drafts(periods, evidence, calendars)
        live_calendar_periods = calendars.reject { |row| row["disposition"] == "not_applied" }
          .pluck("pay_period_id").to_set
        rows = periods.select do |period|
          classification_for(period) == NATIVE_PERIOD && OPEN_RUN_STATUSES.include?(period.status) &&
            period.correction_status != "voided"
        end

        rows.map do |period|
          imports = evidence[:imports][period.id].to_i
          calendar = live_calendar_periods.include?(period.id)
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

      # The state a publication is really in, from its stored facts: delivered,
      # pending (still being delivered or retried), or one of the three that
      # AIRE never applied: rejected, expired or superseded.
      def publication_state(publication, newest_version)
        return "delivered" if publication.delivered?
        return "rejected" if publication.rejected?
        return "expired" if publication.expired?
        return "superseded" if publication.schedule_version < newest_version && publication.next_delivery_attempt_at.nil?

        "pending"
      end

      def published_calendars(period_index)
        calendar_periods = AirePayrollCalendarPeriod.where(company_id: company.id).includes(:publications).order(:id)
        calendar_periods.flat_map do |calendar|
          period = period_index[calendar.pay_period_id]
          next [] unless period

          klass = classification_for(period)
          allowed = klass == LEGACY_PERIOD
          newest = calendar.publications.map(&:schedule_version).max
          calendar.publications.map do |publication|
            state = publication_state(publication, newest)
            applied = state.in?(%w[delivered pending])
            if applied && !allowed && state == "pending"
              block("pending_delivery_for_native_period", "calendar_publication", publication.id,
                "An external calendar delivery is still pending for a period on or after the native effective date.")
            elsif applied && !allowed
              block("blocked_external_calendar", "calendar_publication", publication.id,
                "A published external calendar covers a period on or after the native effective date.")
            elsif state == "pending"
              warn_about("pending_last_legacy_delivery", "calendar_publication", publication.id,
                "A last-legacy calendar delivery is still pending. It is permitted and must finish before cutover.")
            end
            {
              "calendar_period_id" => calendar.id, "publication_id_ref" => publication.id,
              "external_pay_period_id" => calendar.external_pay_period_id,
              "pay_period_id" => period.id, "schedule_version" => publication.schedule_version,
              "delivery_status" => publication.delivery_status, "publication_state" => state,
              "pending" => state == "pending", "classification" => klass,
              "disposition" => if !applied then "not_applied"
                               elsif allowed then "allowed_last_legacy"
                               else "blocked"
                               end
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

      def active_source
        return @active_source if defined?(@active_source)

        @active_source = TimeTrackingSource.where(company_id: company.id, active: true).order(:id).first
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
          block("fence_not_deployed", "company", company.id,
            "The period ownership fence is not deployed, so ownership cannot be recorded or compared.")
          { "seam" => FENCE_NOT_YET_DEPLOYED, "recorded" => false }
        end

        { "sources" => sources, "fence" => fence }
      end

      def check_recorded_fence(recorded)
        unless FENCE_STATES.include?(recorded["state"])
          block("fence_state_unknown", "company", company.id, "Payroll's recorded fence is in an unknown state.")
        end
        unless recorded["activation_generation"].is_a?(Integer) && recorded["activation_generation"] >= 0
          block("fence_generation_missing", "company", company.id, "Payroll's recorded fence has no valid activation generation.")
        end
        if recorded["native_effective_on"] != native_effective_on.iso8601
          block("fence_native_effective_on_mismatch", "company", company.id,
            "Payroll's recorded fence is for a different native effective date.")
        end
        check_pinned_source(recorded)
      end

      # The fence must be tied to the one active source, and that source's
      # identity must be pinned so the external side can be matched to it. A
      # fence bound to no source cannot be compared, so it fails closed.
      def check_pinned_source(recorded)
        source = active_source
        bound = recorded["time_tracking_source_id"]
        if source.nil? || !source.remote_identity_pinned?
          block("source_not_pinned", "company", company.id, "Payroll has no active source with a pinned identity.")
        end
        if source && bound.nil?
          block("fence_source_unbound", "company", company.id, "Payroll's recorded fence is not bound to the active source.")
        elsif bound.present? && bound != source&.id
          block("fence_source_mismatch", "company", company.id, "Payroll's recorded fence names a different source.")
        end
      end

      def reconcile_external(payroll, calendars)
        if @external.blank?
          block("external_ownership_snapshot_missing", "company", company.id,
            "No ownership snapshot from the external service was supplied.")
          return { "supplied" => false }
        end
        snapshot = normalize_snapshot(@external)
        return { "supplied" => true, "valid" => false } unless snapshot

        fence = payroll.fetch("fence")
        compare_external_dates(snapshot, fence)
        compare_external_fence(snapshot, fence)
        compare_external_source(snapshot, fence)
        compare_external_calendars(snapshot, calendars)
        {
          "supplied" => true, "valid" => true, "fence_state" => snapshot["fence_state"],
          "activation_generation" => snapshot["activation_generation"],
          "native_effective_on" => snapshot["native_effective_on"]&.iso8601,
          "calendar_count" => snapshot["calendars"].size
        }
      end

      # nil (with a blocker recorded) when the snapshot cannot be trusted. No
      # snapshot text is ever copied into a finding.
      def normalize_snapshot(raw)
        return invalid_snapshot("The external ownership snapshot is not a hash.") unless raw.is_a?(Hash)

        data = raw.deep_stringify_keys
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

        instance = data["source_instance_id"]
        unless instance.nil? || (instance.is_a?(String) && instance.match?(UUID_FORMAT))
          return invalid_snapshot("The external ownership snapshot has an invalid source identity.")
        end

        calendars = data["calendars"]
        unless calendars.nil? || calendars.is_a?(Array)
          return invalid_snapshot("The external ownership snapshot has an invalid calendar list.")
        end

        { "fence_state" => state, "activation_generation" => generation, "native_effective_on" => effective,
          "source_instance_id" => instance&.downcase, "calendars" => normalize_calendars(Array(calendars)) }
      end

      # Entries that are not a hash with a UUID id, a date and an integer
      # version are reported by position only and dropped.
      def normalize_calendars(entries)
        entries.each_with_index.filter_map do |entry, index|
          id = entry.is_a?(Hash) ? entry.stringify_keys["external_pay_period_id"] : nil
          fields = entry.is_a?(Hash) ? entry.stringify_keys : {}
          start = parse_snapshot_date(fields["start_date"])
          version = fields["schedule_version"]
          if !id.is_a?(String) || !id.match?(UUID_FORMAT) || !start.is_a?(Date) || !version.is_a?(Integer)
            block("external_calendar_entry_invalid", "external_calendar", "entry_#{index}",
              "An external calendar entry is missing a valid id, start date or version.")
            next
          end

          { "external_pay_period_id" => id.downcase, "start_date" => start, "schedule_version" => version }
        end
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

      def compare_external_dates(snapshot, fence)
        effective = snapshot["native_effective_on"]
        if effective.nil?
          if fence["seam"] == "deployed"
            block("external_native_effective_on_missing", "company", company.id,
              "The external service reported no native effective date.")
          end
        elsif effective != native_effective_on
          block("external_native_effective_on_mismatch", "company", company.id,
            "The external service recorded a different native effective date.")
        end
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
        if generation.nil?
          block("external_generation_missing", "company", company.id, "The external service reported no activation generation.")
        elsif generation != fence["activation_generation"]
          block("ownership_generation_mismatch", "company", company.id,
            "Payroll and the external service record different activation generations.")
        end
      end

      def compare_external_source(snapshot, fence)
        reported = snapshot["source_instance_id"]
        pinned = active_source&.expected_source_instance_id.to_s.downcase.presence
        if reported.blank?
          if fence["seam"] == "deployed"
            block("external_source_instance_missing", "company", company.id,
              "The external service reported no source identity.")
          end
        elsif pinned && reported != pinned
          block("source_instance_mismatch", "company", company.id,
            "The external service reports a different source instance than the one Payroll pinned.")
        end
      end

      def compare_external_calendars(snapshot, calendars)
        ours = calendars.select { |row| row["delivery_status"] == "delivered" }.group_by { |row| row["external_pay_period_id"] }
        theirs = snapshot["calendars"].group_by { |entry| entry["external_pay_period_id"] }

        snapshot["calendars"].each do |entry|
          id = entry["external_pay_period_id"]
          if entry["start_date"] >= native_effective_on
            block("blocked_external_calendar_reported", "external_calendar", id,
              "The external service holds a calendar on or after the native effective date.")
          end
          recorded = ours[id]
          if recorded.nil?
            block("external_calendar_unknown_to_payroll", "external_calendar", id,
              "The external service holds a calendar Payroll has no delivered record of.")
          elsif recorded.map { |row| row["schedule_version"] }.max != entry["schedule_version"]
            block("calendar_publication_mismatch", "external_calendar", id,
              "Payroll and the external service hold different calendar versions.")
          end
        end

        (ours.keys - theirs.keys).each do |id|
          block("payroll_calendar_missing_externally", "external_calendar", id,
            "Payroll delivered a calendar the external service does not report.")
        end
      end

      # -- open payable items ------------------------------------------------

      # Returns the items and how many voids closed their obligation.
      def open_payable_items(periods, period_index, evidence)
        items = []
        items.concat(uncommitted_runs(periods))
        instruments, closed_voids = payroll_instruments(period_index)
        items.concat(instruments)
        items.concat(standalone_instruments)
        items.concat(late_corrections(period_index))
        items.concat(external_batch_items(period_index))
        items.each { |item| assign_paying_paths(item, period_index, evidence) }
        [ items.sort_by { |item| [ item["kind"], item["id"] ] }, closed_voids ]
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

      # Every check that exists but has not been delivered: unprinted or
      # prepared, printed but not delivered, and reissues (a replaced check or
      # a reprint under a new number). A voided check is open only when its
      # void kept the payroll obligation, which the void event records.
      def payroll_instruments(period_index)
        rows = PayrollItem.where(company_id: company.id, payroll_reversed_at: nil).where.not(check_number: nil)
          .pluck(:id, :pay_period_id, :check_number, :voided, :check_printed_at, :check_prepared_at,
            :replaced_check_number, :reprint_of_check_number, :net_pay)
        rows = rows.select do |row|
          period = period_index[row[1]]
          period && period.correction_status != "voided"
        end
        events = check_events_for(rows.map(&:first))
        closed_voids = 0

        items = rows.filter_map do |id, pay_period_id, number, voided, printed_at, prepared_at, replaced, reprint_of, net|
          delivered = events[:delivered][id].to_a.include?(number)
          if voided
            retained = obligation_retained?(events[:voided][id].to_a.select { |event| event[0] == number }.last)
            closed_voids += 1 unless retained
            next unless retained

            next { "kind" => "voided_check_awaiting_replacement", "id" => id, "pay_period_id" => pay_period_id,
                   "state" => "voided", "net_total" => decimal(net) }
          end
          next if delivered

          state = printed_at.present? ? "printed" : (prepared_at.present? ? "prepared" : "unprinted")
          reissue = reissue_kind(replaced, reprint_of)
          kind = instrument_kind(reissue, state)
          { "kind" => kind, "id" => id, "pay_period_id" => pay_period_id, "state" => state,
            "net_total" => decimal(net) }.merge(reissue ? { "reissue" => reissue } : {})
        end
        [ items, closed_voids ]
      end

      def reissue_kind(replaced, reprint_of)
        return "replaced" if replaced.present?

        "reprinted" if reprint_of.present?
      end

      def instrument_kind(reissue, state)
        return "replacement_payroll_check" if reissue

        state == "printed" ? "printed_payroll_check" : "prepared_payroll_check"
      end

      # A void with no recorded event keeps the obligation: unknown fails closed.
      def obligation_retained?(void_event)
        return true if void_event.nil?

        details = void_event[1]
        !(details.is_a?(Hash) && details["payroll_obligation_retained"] == false)
      end

      # delivered: item id => check numbers delivered. voided: item id =>
      # [[check number, details]] in order, newest last.
      def check_events_for(item_ids)
        delivered = Hash.new { |hash, key| hash[key] = [] }
        voided = Hash.new { |hash, key| hash[key] = [] }
        item_ids.each_slice(1000) do |slice|
          CheckEvent.where(payroll_item_id: slice, event_type: %w[delivered voided]).order(:id)
            .pluck(:payroll_item_id, :event_type, :check_number, :details).each do |item_id, type, number, details|
              type == "delivered" ? delivered[item_id] << number : voided[item_id] << [ number, details ]
            end
        end
        { delivered: delivered, voided: voided }
      end

      def standalone_instruments
        checks = NonEmployeeCheck.active.where(company_id: company.id, voided: false, paid_at: nil)
          .where("check_number IS NOT NULL OR prepared_at IS NOT NULL OR printed_at IS NOT NULL")
        checks.pluck(:id, :pay_period_id, :prepared_at, :printed_at, :amount, :payment_date)
          .map do |id, pay_period_id, prepared_at, printed_at, amount, payment_date|
            printed = printed_at.present?
            { "kind" => printed ? "printed_standalone_check" : "prepared_standalone_check", "id" => id,
              "pay_period_id" => pay_period_id, "state" => printed ? "printed" : (prepared_at.present? ? "prepared" : "unprinted"),
              "net_total" => decimal(amount), "dated_on" => payment_date&.iso8601 }
          end
      end

      def late_corrections(period_index)
        dispositions = PayrollLateCorrectionDisposition.where(company_id: company.id)
          .includes(:target_pay_period, deliveries: :target_pay_period).order(:id)
        dispositions.reject(&:delivered?).map do |disposition|
          target = disposition.effective_target_pay_period
          executable = target.present? && !target.voided? && !target.parallel_run?
          { "kind" => "late_correction_disposition", "id" => disposition.id, "pay_period_id" => disposition.pay_period_id,
            "target_pay_period_id" => executable ? target.id : nil, "state" => "open",
            "paying_path" => disposition.paying_path, "deliver_by" => disposition.deliver_by.iso8601,
            "delivery_count" => disposition.deliveries.size, "target_known" => executable }
        end
      end

      # Applied batches with something still owed: unpaid or held by the
      # source, never acknowledged to it, or carrying held exclusions.
      def external_batch_items(period_index)
        imports = TimeTrackingImport.where(company_id: company.id, status: "applied").order(:id)
          .pluck(:id, :pay_period_id, :source_processing_status, :external_batch_id, Arel.sql("processed_payload -> 'exclusions'"))
        acknowledged = AirePayrollAcknowledgement.where(time_tracking_import_id: imports.map(&:first))
          .where.not(delivered_at: nil).distinct.pluck(:time_tracking_import_id).to_set

        imports.flat_map do |id, pay_period_id, processing, batch_id, exclusions|
          period = period_index[pay_period_id]
          next [] if period.nil? || period.correction_status == "voided"

          rows = []
          if OPEN_SOURCE_PROCESSING_STATUSES.include?(processing)
            rows << { "kind" => "external_batch_obligation", "id" => id, "pay_period_id" => pay_period_id,
                      "state" => processing == "payment_failed" ? "held" : "unpaid", "source_processing_status" => processing }
          elsif processing.nil? && batch_id.present? && !acknowledged.include?(id)
            rows << { "kind" => "external_batch_obligation", "id" => id, "pay_period_id" => pay_period_id,
                      "state" => "awaiting_acknowledgement", "source_processing_status" => nil }
          end
          held = held_exclusions(exclusions)
          if held[:count].positive?
            rows << { "kind" => "external_batch_held_exclusion", "id" => id, "pay_period_id" => pay_period_id,
                      "state" => "held", "held_exclusion_count" => held[:count], "held_hours" => decimal(held[:hours]) }
          end
          rows
        end
      end

      def held_exclusions(exclusions)
        rows = Array(exclusions).grep(Hash).select { |row| decimal_or_zero(row["held_total_hours"]).positive? }
        { count: rows.size, hours: rows.sum(BigDecimal("0")) { |row| decimal_or_zero(row["held_total_hours"]) } }
      end

      def decimal_or_zero(value)
        BigDecimal(value.to_s)
      rescue ArgumentError, TypeError
        BigDecimal("0")
      end

      # The executable paying paths of an item, as record ids, and its one
      # owner when there is exactly one. The item's own route is its Payroll
      # run (or standalone check, or external batch). Any record that puts
      # the same period on the other time path is an additional route, so a
      # contradiction makes the count two, never a quiet single label.
      def assign_paying_paths(item, period_index, evidence)
        period = period_index[item["pay_period_id"]]
        regime = nil
        paths = []

        case item["kind"]
        when "late_correction_disposition"
          # Only a linked, executable paying payroll can pay a correction.
          period = item["target_known"] ? period_index[item["target_pay_period_id"]] : nil
          regime = period && owner_for_period(period)
          paths << "payroll_run:#{period.id}" if regime
        when "external_batch_obligation", "external_batch_held_exclusion"
          regime = LEGACY_OWNER
          paths << "external_import:#{item['id']}"
          paths << "pay_period:#{period.id}" if period && owner_for_period(period) != LEGACY_OWNER
        else
          if period
            regime = owner_for_period(period)
            paths << "payroll_run:#{period.id}" if regime
          elsif item["dated_on"] || item["kind"].end_with?("standalone_check")
            regime = owner_for_date(item["dated_on"] && Date.iso8601(item["dated_on"]))
            paths << "standalone_check:#{item['id']}" if regime
          end
        end

        paths.concat(contradicting_paths(regime, period, evidence))
        item["paying_paths"] = paths.uniq.sort
        item["paying_path_count"] = item["paying_paths"].size
        item["owner_system"] = item["paying_path_count"] == 1 ? regime : nil
        item["permitted_actions"] = PERMITTED_ACTIONS.fetch(item["kind"])
        item.delete("target_known")
      end

      def contradicting_paths(regime, period, evidence)
        return [] unless regime && period

        if regime == LEGACY_OWNER
          evidence[:native_applications][period.id].to_a.map { |id| "native_application:#{id}" }
        else
          evidence[:applied_imports][period.id].to_a.map { |id| "external_import:#{id}" }
        end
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

          code = if item["paying_path_count"].zero?
            item["kind"] == "late_correction_disposition" ? "missing_executable_paying_path" : "open_item_without_owner"
          else
            "paying_path_conflict"
          end
          block(code, item["kind"], item["id"], "An open payable item must have exactly one executable paying path.")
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

      def items_section(items, closed_voids)
        by_owner = items.group_by { |item| item["owner_system"] || "unowned" }
        by_kind = items.group_by { |item| item["kind"] }
        {
          "total" => items.size,
          "by_owner" => by_owner.transform_values(&:size).sort.to_h,
          "by_kind" => by_kind.transform_values(&:size).sort.to_h,
          "voids_without_open_obligation" => closed_voids,
          "all_single_owner" => items.all? { |item| item["paying_path_count"] == 1 },
          "legacy_actions_intact" => items.select { |item| item["owner_system"] == LEGACY_OWNER }
            .all? { |item| item["permitted_actions"].present? && item["actions_closed_by_handoff"] == [] },
          "items" => items
        }
      end

      # -- native activity ---------------------------------------------------

      def native_activity
        shifts = TimekeepingShift.not_undone.where(company_id: company.id)
        {
          "native_punches_on_or_after_effective_date" => shifts.where(clock_in_work_date: native_effective_on..).count,
          "open_native_shifts" => TimekeepingShift.where(company_id: company.id).active.count,
          "in_flight" => self.class.native_in_flight(company: company, native_effective_on: native_effective_on)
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
