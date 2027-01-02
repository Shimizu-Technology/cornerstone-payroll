# frozen_string_literal: true

module Timekeeping
  module Cutover
    # The hours the old time clock already paid in the one workweek that the
    # clock change splits (p4.12).
    #
    # When a company's native_effective_on falls inside a workweek, that week's
    # earlier days were clocked, and paid, by the old system. They still count
    # toward the week's 40 hours and its weighted average rate (29 CFR 778.115),
    # so Payroll has to read them to work out overtime on its own days. This is
    # the only reader: NativeHoursWorksheetPreview (and so NativePayApply),
    # PayrollSourceFreshness and FirstNativeCloseVerifier all call it.
    #
    # The hours come from the committed regular payrolls the old clock's final
    # batches were applied to. Every dated line that paid time in the span
    # counts: the batch lines, late-hours runs, corrections (signed) and
    # recorded manual payments. Hours that can't be proved are never read as 0:
    #
    # - authoritative is false, with a reason and a plain message, when the
    #   payrolls that pay those days aren't final, were voided or reopened, or
    #   their batch doesn't add up. Nothing is known for anyone.
    # - an employee entry has a `problem` when only that worker's hours can't
    #   be proved (held hours, a reversed paycheck, hours typed by hand, ...).
    # - a worker with no entry at all had 0 hours, because the batch is final.
    class SpanningWorkweekEvidence
      SOURCE = "db_finalized_legacy_batch"
      ZERO = BigDecimal("0")
      MAX_DAY_HOURS = BigDecimal("24")
      # A denied shift is time the old system decided wasn't worked. Anything
      # else the batch held back may still be owed.
      SETTLED_EXCLUSION_REASON = "denied_approval"

      # starts_on..prior_ends_on are the old clock's days, native_effective_on..ends_on Payroll's.
      Span = Data.define(:native_effective_on, :starts_on, :ends_on) do
        def prior_ends_on = native_effective_on - 1.day
        def prior_dates = starts_on..prior_ends_on
        def native_dates = native_effective_on..ends_on
        def label = SpanningWorkweekEvidence.dates_label(starts_on, prior_ends_on)
      end

      # One paid rate's hours on one day, as the old payroll paid them.
      Line = Data.define(:work_date, :hours, :rate, :employee_wage_rate_id, :label)

      NO_HOURS = { mode: :days, days: {}.freeze, total_hours: ZERO, lines: [].freeze, problem: nil, problem_message: nil }.freeze

      class << self
        # The split workweek, or nil when the change falls on the first day of
        # a workweek and nothing spans it.
        def span_for(company_id:, native_effective_on:)
          weekday = CompanyWorkweek.for_date(company_id, native_effective_on)&.starts_on_weekday || 0
          starts_on = native_effective_on - ((native_effective_on.wday - weekday) % 7).days
          return if starts_on == native_effective_on

          Span.new(native_effective_on: native_effective_on, starts_on: starts_on, ends_on: starts_on + 6.days)
        end

        # The split workweek when this native pay run pays days in it; nil for
        # every other run, and for every company without an enforcing fence.
        def span_for_run(pay_period, company: pay_period.company)
          fence = Timekeeping::PeriodOwnershipFence.fence_for(company)
          return if fence.nil? || fence.state == "legacy_only" || pay_period.start_date < fence.native_effective_on

          span = span_for(company_id: company.id, native_effective_on: fence.native_effective_on)
          span if span && pay_period.start_date <= span.ends_on
        end

        # "January 10–15", "January 31" or "December 27–January 2".
        def dates_label(first, last)
          return first.strftime("%B %-d") if first == last
          return "#{first.strftime('%B %-d')}–#{last.strftime('%-d')}" if first.month == last.month

          "#{first.strftime('%B %-d')}–#{last.strftime('%B %-d')}"
        end

        # A worker's hours, or a true 0 when the final batch has none for them.
        def for_employee(evidence, employee_id)
          evidence.fetch(:employees)[employee_id] || NO_HOURS
        end

        # The facts a worker's overtime rests on, in a stable order for digests.
        def facts(evidence, employee_id)
          return { "authoritative" => false, "reason" => evidence[:reason] } unless evidence[:authoritative]

          entry = for_employee(evidence, employee_id)
          {
            "authoritative" => true,
            "batches" => evidence.fetch(:batches),
            "problem" => entry[:problem],
            "total_hours" => entry[:total_hours].to_s("F"),
            "lines" => entry[:lines].map do |line|
              { "work_date" => line.work_date.iso8601, "hours" => line.hours.to_s("F"), "rate" => line.rate.to_s("F"),
                "employee_wage_rate_id" => line.employee_wage_rate_id, "label" => line.label }
            end
          }
        end
      end

      def initialize(company_id:, span:)
        @company_id = company_id
        @span = span
      end

      def call
        imports = final_imports
        return not_final if imports.empty?

        current = imports.reject do |import|
          AirePayrollCalendarPeriod.superseded_batch?(source: import.time_tracking_source, batch_id: import.external_batch_id)
        end
        if uncovered?(current)
          return current.size < imports.size ? refused("legacy_batch_reopened", reopened_message) : not_final
        end

        @imports = current
        @problems = {}
        @lines = Hash.new { |hash, employee_id| hash[employee_id] = [] }
        collect_paid_lines
        check_native_days_untouched
        unmatched = check_batches_add_up
        return unmatched if unmatched

        check_paychecks_add_up
        {
          source: SOURCE, authoritative: true, reason: nil, message: nil,
          employees: (@lines.keys | @problems.keys).sort.to_h { |employee_id| [ employee_id, employee_entry(employee_id) ] },
          batch_ids: @imports.map(&:id).sort,
          batches: @imports.sort_by(&:id).map { |import| { "id" => import.id, "checksum" => import.external_batch_checksum } },
          as_of: @as_of
        }
      end

      private

      # Committed regular payrolls a final regular batch covering the span was applied to.
      def final_imports
        imports_covering_span.where(pay_periods: { status: "committed" })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .includes(:pay_period, :time_tracking_source).order(:id).to_a
      end

      def imports_covering_span
        TimeTrackingImport.joins(:pay_period)
          .where(company_id: @company_id, status: "applied")
          .where.not(external_batch_id: nil)
          .where.not(external_batch_checksum: nil)
          .where.not(contract_version: nil)
          .where.not(source_cutoff_at: nil)
          .where("COALESCE(time_tracking_imports.raw_payload->>'purpose', '') <> 'supplemental'")
          .where(pay_periods: { cycle: "regular", run_purpose: "regular", parallel_run: false })
          .where("time_tracking_imports.start_date <= ? AND time_tracking_imports.end_date >= ?", @span.prior_ends_on, @span.starts_on)
      end

      # Every old-clock day needs a final payroll: a span can cross two of them.
      def uncovered?(imports)
        @span.prior_dates.any? { |date| imports.none? { |import| (import.start_date..import.end_date).cover?(date) } }
      end

      def not_final
        if imports_covering_span.where(pay_periods: { correction_status: "voided" }).exists?
          return refused("legacy_batch_voided", "The payroll that paid #{@span.label} was voided, so its hours no longer count. " \
            "Bring those days in from the old clock on the payroll that replaces it and commit it, then refresh this preview.")
        end

        refused("no_finalized_regular_legacy_batch_covering_span", "This payroll starts partway through a workweek. To work out overtime, " \
          "Payroll needs the final hours from the old clock for #{@span.label}. Commit the payroll that pays those days, " \
          "then refresh this preview.")
      end

      def reopened_message
        "The old clock's hours for #{@span.label} were reopened, so they aren't final. Finish and commit that payroll again, " \
          "then refresh this preview."
      end

      def refused(reason, message)
        { source: reason == "no_finalized_regular_legacy_batch_covering_span" ? "none" : SOURCE, authoritative: false, reason: reason,
          message: message, employees: {}, batch_ids: [], batches: [], as_of: nil }
      end

      def problem!(employee_id, code, message)
        @problems[employee_id] ||= [ code, message ]
      end

      # Dated lines on payrolls that still stand: a voided payroll paid nothing.
      def paid_lines(relation, dates)
        relation.joins(payroll_item: :pay_period).includes(payroll_item: :pay_period)
          .where(company_id: @company_id, original_work_date: dates)
          .where(pay_periods: { parallel_run: false })
          .where.not(pay_periods: { status: "retired_history" })
          .order(:id).reject { |row| row.payroll_item.pay_period.voided? }
      end

      def collect_paid_lines
        # A batch line is the change since the batches before it, so the same
        # entry on two batches adds up to what was paid for it in all.
        allocations.each do |row|
          count_line!(row.employee_id, row.payroll_item, row.original_work_date, row.total_hours.to_d) do
            snapshot_rate(row.earning_snapshot, row.payroll_item)
          end
        end
        corrections.each do |row|
          original = row.original_allocation
          count_line!(original.employee_id, row.corrective_payroll_item, original.original_work_date, row.total_hours.to_d) do
            snapshot_rate(original.earning_snapshot, original.payroll_item)
          end
        end
        paid_entries = allocations.to_set { |row| [ row.time_tracking_source_id, row.source_time_entry_id.to_s ] }
        manual_payments.each do |row|
          # A hand-recorded payment always covers the whole entry.
          duplicate!(row.employee_id) unless paid_entries.add?([ row.time_tracking_source_id, row.source_time_entry_id.to_s ])
          count_line!(row.employee_id, row.payroll_item, row.original_work_date, row.total_hours) { snapshot_rate({}, row.payroll_item) }
        end
      end

      # Old-clock lines dated on Payroll's own days of the week (a shift that
      # ran past midnight, say) would be counted by neither side.
      def check_native_days_untouched
        [ TimeTrackingEntryAllocation, TimeTrackingManualAllocation.not_voided ].flat_map { |lines| paid_lines(lines, @span.native_dates) }.each do |row|
          next if row.total_hours.zero?

          problem!(row.employee_id, "legacy_hours_on_native_days", "The old payroll also paid them for " \
            "#{row.original_work_date.strftime('%B %-d')}, a day Payroll's own clock now covers. Correct the old payroll first.")
        end
      end

      # Adds one dated line, or records why the worker's hours can't be used.
      def count_line!(employee_id, item, work_date, hours)
        if item.payroll_reversed_at
          problem!(employee_id, "legacy_paycheck_reversed", "Their old paycheck for #{@span.label} was reversed, so its hours " \
            "no longer count. Pay those days again first.")
          return
        end
        unless item.pay_period.committed?
          problem!(employee_id, "legacy_hours_on_open_payroll", "Some of their hours for #{@span.label} are on a payroll that " \
            "isn't committed yet. Commit that payroll first.")
          return
        end

        @as_of = [ @as_of, item.pay_period.committed_at ].compact.max
        return if hours.zero?

        rate, wage_rate_id, label = yield
        if rate.nil? || rate <= 0
          problem!(employee_id, "legacy_rate_unknown", "The old payroll doesn't show which pay rate their #{work_date.strftime('%B %-d')} " \
            "hours were paid at, so this week's overtime rate can't be worked out.")
          return
        end
        @lines[employee_id] << Line.new(work_date: work_date, hours: hours, rate: rate, employee_wage_rate_id: wage_rate_id, label: label)
      end

      def duplicate!(employee_id)
        problem!(employee_id, "legacy_hours_paid_twice", "The same old clock entry for #{@span.label} was paid more than once. " \
          "Correct the old payroll first.")
      end

      # The rate a dated line was paid at, as the old payroll recorded it. A
      # line with no recorded rate is only sure when its paycheck has one rate.
      def snapshot_rate(snapshot, item)
        if snapshot.present?
          return [ BigDecimal(snapshot["rate"].to_s, exception: false), snapshot["employee_wage_rate_id"]&.to_i, snapshot["label"].presence ]
        end

        buckets = item.wage_rate_hours
        return [ item.pay_rate.to_d, nil, nil ] if buckets.empty?
        return [ nil, nil, nil ] unless buckets.one?

        [ buckets.first["rate"].to_d, buckets.first["employee_wage_rate_id"]&.to_i, buckets.first["label"].presence ]
      end

      def allocations
        @allocations ||= paid_lines(TimeTrackingEntryAllocation, @span.prior_dates)
      end

      def corrections
        @corrections ||= TimeTrackingCorrectionDisposition.joins(:original_allocation)
          .where(company_id: @company_id, time_tracking_entry_allocations: { original_work_date: @span.prior_dates })
          .includes(original_allocation: :payroll_item, corrective_payroll_item: :pay_period).order(:id)
          .reject { |row| (run = row.corrective_payroll_item.pay_period).voided? || run.parallel_run? || run.status == "retired_history" }
      end

      def manual_payments
        @manual_payments ||= paid_lines(TimeTrackingManualAllocation.not_voided, @span.prior_dates)
      end

      # Every line a committed batch holds for the span was paid, and nothing it
      # held back is still waiting. A line or a hold for someone who isn't
      # matched to a worker can't be placed, so it refuses the whole run.
      def check_batches_add_up
        holds = []
        denied = {}
        batches_with_span_time.each do |import|
          paid = paid_line_keys(import)
          Array(import.raw_payload["employees"]).each do |employee|
            Array(employee["adjustments"]).each do |line|
              next unless span_date?(line["original_work_date"]) && line["total_hours"].to_d.nonzero?
              next if paid[[ line["source_time_entry_id"].to_s, line["line_key"].to_s ]] == line["total_hours"].to_d.round(2)

              employee_id = mapped_employee_id(import, employee["source_user_id"])
              return refused("legacy_batch_does_not_add_up", unmatched_message) unless employee_id

              problem!(employee_id, "legacy_line_not_paid", "The old clock sent hours for #{@span.label} that aren't on their old " \
                "paycheck. Correct the old payroll first.")
            end
          end
          Array(import.raw_payload["exclusions"]).each do |exclusion|
            next unless span_date?(exclusion["original_work_date"])

            if exclusion["reason"] == SETTLED_EXCLUSION_REASON
              denied[[ import.time_tracking_source_id, exclusion["source_time_entry_id"].to_s ]] = import.id
            elsif exclusion["held_total_hours"].to_d.positive? || exclusion["reason"] == "open_clock"
              holds << [ import, exclusion ]
            end
          end
        end

        holds.each do |import, exclusion|
          entry_id = exclusion["source_time_entry_id"].to_s
          next if settled_later?(import, entry_id, denied)

          employee_id = mapped_employee_id(import, exclusion["source_user_id"])
          return refused("legacy_batch_does_not_add_up", unmatched_message) unless employee_id

          work_date = Date.iso8601(exclusion["original_work_date"])
          problem!(employee_id, "legacy_hours_waiting", "The old clock is still holding their time from #{work_date.strftime('%B %-d')}. " \
            "Pay it on a late-hours payroll, or deny it and reopen that old period, then refresh this preview.")
        end
        nil
      end

      def unmatched_message
        "The old clock has time for #{@span.label} for someone who isn't matched to a worker in Payroll, so the week's hours " \
          "don't add up. Match that person to a worker, then refresh this preview."
      end

      def batches_with_span_time
        TimeTrackingImport.joins(:pay_period)
          .where(company_id: @company_id, status: "applied")
          .where.not(external_batch_id: nil)
          .where(pay_periods: { status: "committed", parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where("time_tracking_imports.end_date >= ?", @span.starts_on)
          .order(:id).to_a
      end

      # Hours paid per batch line, from the allocation or the correction that settled it.
      def paid_line_keys(import)
        (allocations + corrections).select { |row| row.time_tracking_import_id == import.id }.to_h do |row|
          [ [ row.source_time_entry_id.to_s, row.line_key.to_s ], row.total_hours.to_d ]
        end
      end

      # A later batch paid the held entry or reported it denied, or it was paid by hand.
      def settled_later?(import, entry_id, denied)
        return true if denied[[ import.time_tracking_source_id, entry_id ]].to_i > import.id
        return true if manual_payments.any? { |row| row.time_tracking_source_id == import.time_tracking_source_id && row.source_time_entry_id.to_s == entry_id }

        allocations.any? do |row|
          row.time_tracking_source_id == import.time_tracking_source_id && row.source_time_entry_id.to_s == entry_id &&
            row.time_tracking_import_id > import.id
        end
      end

      def span_date?(value)
        @span.prior_dates.cover?(Date.iso8601(value.to_s))
      rescue Date::Error
        false
      end

      def mapped_employee_id(import, source_user_id)
        @mappings ||= TimeTrackingEmployeeMapping.where(company_id: @company_id)
          .pluck(:time_tracking_source_id, :source_user_id, :employee_id).to_h { |source_id, user_id, id| [ [ source_id, user_id.to_s ], id ] }
        @mappings[[ import.time_tracking_source_id, source_user_id.to_s ]]
      end

      # An hourly paycheck whose hours aren't all dated (typed by hand, or
      # changed after the import) may hold time in the span that no line shows.
      # Looks at every payroll covering any of those days (an extra payroll for
      # missed hours too), every one that paid a dated line in them, and every
      # paycheck correcting one of theirs.
      def check_paychecks_add_up
        period_ids = (standing_periods.where("pay_periods.start_date <= ? AND pay_periods.end_date >= ?", @span.prior_ends_on, @span.starts_on)
          .pluck(:id) + (allocations + manual_payments).map(&:pay_period_id) + corrections.map { |row| row.corrective_payroll_item.pay_period_id }).uniq
        hourly = PayrollItem.joins(:pay_period).includes(:pay_period).merge(standing_periods)
          .where(company_id: @company_id, employment_type: "hourly", payroll_reversed_at: nil)
        on_those = hourly.where(pay_period_id: period_ids)
        items = on_those.or(hourly.where(correction_for_payroll_item_id: PayrollItem.where(company_id: @company_id, pay_period_id: period_ids).select(:id))).to_a
        dated = dated_hours_by_item(items.map(&:id))
        items.each do |item|
          paid = (item.hours_worked.to_d + item.overtime_hours.to_d).round(2)
          if !item.pay_period.committed?
            next if paid.zero?

            problem!(item.employee_id, "legacy_hours_on_open_payroll", "Some of their hours for #{@span.label} may be on a payroll that " \
              "isn't committed yet. Commit that payroll, or take their hours off it, first.")
          elsif paid != dated[item.id].round(2)
            problem!(item.employee_id, "legacy_hours_not_dated", "A past paycheck covering #{@span.label} has hours that were typed in or " \
              "changed by hand, so Payroll can't tell which days they were worked. Correct that payroll first.")
          end
        end
      end

      def standing_periods
        PayPeriod.where(company_id: @company_id, parallel_run: false).where.not(status: "retired_history")
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
      end

      def dated_hours_by_item(item_ids)
        dated = Hash.new(ZERO)
        [
          TimeTrackingEntryAllocation.where(payroll_item_id: item_ids).group(:payroll_item_id).sum(:total_hours),
          TimeTrackingManualAllocation.not_voided.where(payroll_item_id: item_ids).group(:payroll_item_id).sum(Arel.sql("regular_hours + overtime_hours")),
          TimeTrackingCorrectionDisposition.where(corrective_payroll_item_id: item_ids).group(:corrective_payroll_item_id).sum(:total_hours)
        ].each { |sums| sums.each { |id, hours| dated[id] += hours } }
        dated
      end

      def employee_entry(employee_id)
        lines = @lines[employee_id].group_by { |line| [ line.work_date, line.rate, line.employee_wage_rate_id, line.label ] }
          .map { |(work_date, rate, id, label), rows| Line.new(work_date: work_date, hours: rows.sum(ZERO, &:hours), rate: rate, employee_wage_rate_id: id, label: label) }
          .reject { |line| line.hours.zero? }
          .sort_by { |line| [ line.work_date, line.rate, line.employee_wage_rate_id.to_i, line.label.to_s ] }
        days = lines.group_by(&:work_date).transform_values { |rows| rows.sum(ZERO, &:hours) }
        if lines.any? { |line| line.hours.negative? } || days.values.any? { |hours| hours > MAX_DAY_HOURS }
          problem!(employee_id, "legacy_hours_impossible", "The old payroll's corrections for #{@span.label} don't add up to hours " \
            "someone could have worked. Correct the old payroll first.")
        end
        code, message = @problems[employee_id]
        { mode: :days, days: days, total_hours: days.values.sum(ZERO).round(2), lines: lines, problem: code, problem_message: message }
      end
    end
  end
end
