# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    class Rehearsal
      def self.call
        ReadOnly.run { new.run }
      end

      def run
        results = {}
        sunday = Date.new(2026, 11, 15)
        %w[pending_overtime denied_overtime].each do |reason|
          held = Policy.worked_ot("reason" => reason, "held_overtime_hours" => "2", "held_total_hours" => "2")
          days = 5.times.to_h { |n| [ sunday + n, 8.to_d ] }.merge((sunday + 5) => held)
          results[reason] = Policy.week(days).values.sum == 2 && held * 20 * "1.5".to_d == 60
        end
        results["mixed_rate_leave"] = mixed_rate_leave?
        { "short_meal" => [ "unpaid_meal", 1799, "7.5".to_d ], "meal" => [ "unpaid_meal", 1800, "7.5".to_d ],
          "on_duty" => [ "on_duty_meal", 1800, 8.to_d ], "rest" => [ "paid_rest", 900, 8.to_d ] }.each do |code, (kind, seconds, expected)|
          start = Time.iso8601("2026-11-16T08:00:00+10:00")
          interval = { "type" => kind, "in" => (start + 3600).iso8601, "out" => (start + 3600 + seconds).iso8601,
            "fully_relieved" => true }
          shift = { "in" => start.iso8601, "out" => (start + 8.hours).iso8601, "breaks" => [ interval ] }
          results[code] = Policy.day_hours(shift, sunday + 1) == expected
        end
        night = { "in" => "2026-11-15T22:00:00+10:00", "out" => "2026-11-16T03:00:00+10:00", "breaks" => [] }
        results["overnight_period_boundary"] = [ sunday, sunday + 1 ].map { |day| Policy.day_hours(night, day) } == [ 2, 3 ]
        mapping = TimeTrackingCategoryMapping.new(source_category_key: "other", earning_label: "Regular", fallback_earning_label: "Flight Hours")
        rate = EmployeeWageRate.new(label: "Flight Hours", rate: 20, active: true)
        results["category_fallback"] = mapping.matching_rate([ rate ]) == rate
        results.sort.to_h
      end

      private

      def mixed_rate_leave?
        rows = [ { hours: 20.to_d, rate: 12.to_d, ot: 0.to_d }, { hours: 24.to_d, rate: 23.to_d, ot: 4.to_d } ]
        bucket = Replay.replace_work({ "holiday_hours" => 3.to_d, "pto_hours" => 2.to_d, "rate" => 23.to_d }, [ rows.last ])
        Policy.premiums(rows) == [ 36, 46 ] &&
          bucket.values_at("regular_hours", "overtime_hours", "holiday_hours", "pto_hours", "rate") == [ 20, 4, 3, 2, 23 ]
      end
    end
  end
end
