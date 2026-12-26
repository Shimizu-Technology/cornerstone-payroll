# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    module Policy
      WORKED_OT = %w[pending_overtime denied_overtime overtime_approved_after_cutoff].freeze
      Shift = Data.define(:clocked_in_at, :clocked_out_at)
      Interval = Data.define(:started_at, :ended_at, :paid) do
        def completed? = true
        def paid? = paid
      end

      module_function

      def worked_ot(hold)
        return 0.to_d unless WORKED_OT.include?(hold.fetch("reason"))

        hours = BigDecimal(hold.fetch("held_overtime_hours").to_s)
        raise Refused unless hours.positive? && hours == hold.fetch("held_total_hours").to_d

        hours
      end

      # Optional original intervals are separate from Batch v2's already-net
      # hours. Audit the net slice once, never subtract a meal a second time.
      def day_hours(fact, date)
        shift = Shift.new(Time.iso8601(fact.fetch("in")), Time.iso8601(fact.fetch("out")))
        last_end = shift.clocked_in_at
        raise Refused unless last_end < shift.clocked_out_at

        breaks = fact.fetch("breaks").map do |row|
          first = Time.iso8601(row.fetch("in"))
          last = Time.iso8601(row.fetch("out"))
          kind = row.fetch("type")
          raise Refused unless TimekeepingBreak::BREAK_TYPES.include?(kind) &&
            last_end <= first && first < last && last <= shift.clocked_out_at

          last_end = last
          result = TimekeepingBreak.evaluate_compensation(break_type: kind, started_at: first, ended_at: last,
            fully_relieved: row["fully_relieved"], minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS)
          Interval.new(first, last, result.fetch(:paid))
        end
        seconds = PolicyEvaluator.shift_compensable_time_on_day(shift, work_date: date,
          now: shift.clocked_out_at, breaks: breaks).exact_seconds
        (seconds.to_d(20) / 3600).round(2)
      end

      def week(days)
        entries = days.map do |date, hours|
          raise Refused if hours.negative?

          seconds = hours * 3600
          { work_date: date, exact_seconds: seconds, reported_seconds: seconds }
        end
        PolicyEvaluator.allocate_workweek_overtime(day_entries: entries, weekly_threshold_seconds: 40 * 3600)
          .fetch(:days).transform_values { |row| row.fetch(:exact_overtime_seconds).to_d(20) / 3600 }
      end

      # Compare the weighted weekly premium to the category premiums paid
      # by the import path. Leave is outside both accumulators.
      def premiums(rows)
        hours = rows.sum { |row| row.fetch(:hours) }
        straight = rows.sum { |row| row.fetch(:hours) * row.fetch(:rate) }
        overtime = rows.sum { |row| row.fetch(:ot) }
        paid = rows.sum { |row| row.fetch(:ot) * row.fetch(:rate) / 2 }
        weighted = hours.zero? ? 0.to_d : straight * overtime / (2 * hours)
        [ weighted.round(2), paid.round(2) ]
      end
    end
  end
end
