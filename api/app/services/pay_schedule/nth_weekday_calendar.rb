# frozen_string_literal: true

module PaySchedule
  # Pure calendar math for "twice a month on set weekdays" semimonthly schedules
  # (docs/payroll/PAY_SCHEDULE_NTH_WEEKDAYS.md §4.1). Stateless and DB-free.
  #
  # Nominal paydays are anchored on two weekday occurrences per calendar month
  # (e.g. 2nd & 4th Wednesday), guaranteeing strictly 2 paydays/month (24/year).
  # Each period ends at `nominal_payday - pay_date_offset_days` and starts on
  # the day after the previous period's end, forming a gap-free partition where
  # every period length is an exact multiple of 7 days.
  class NthWeekdayCalendar
    FIRST_ORDINALS = [ 1, 2 ].freeze
    SECOND_ORDINALS = [ 3, 4, -1 ].freeze
    ORDINAL_LABELS = { 1 => "1st", 2 => "2nd", 3 => "3rd", 4 => "4th", -1 => "last" }.freeze
    ALLOWED_PERIOD_LENGTHS_BY_PAIR = {
      [ 1, 3 ] => [ 14, 21 ].freeze,
      [ 2, 4 ] => [ 14, 21 ].freeze,
      [ 2, -1 ] => [ 14, 21 ].freeze,
      [ 1, 4 ] => [ 7, 14, 21 ].freeze,
      [ 1, -1 ] => [ 7, 21, 28 ].freeze
    }.freeze

    class << self
      def valid_ordinals?(first_ordinal, second_ordinal)
        FIRST_ORDINALS.include?(first_ordinal) &&
          SECOND_ORDINALS.include?(second_ordinal) &&
          (second_ordinal == -1 || second_ordinal >= first_ordinal + 2)
      end

      def configured?(schedule)
        return false unless schedule&.period_rule == "semimonthly_nth_weekdays"
        return false unless schedule.pay_date_rule == "days_after_period_end" && !schedule.pay_date_offset_days.nil?

        weekday = schedule.semimonthly_weekday
        weekday.is_a?(Integer) && weekday.between?(0, 6) &&
          valid_ordinals?(schedule.semimonthly_first_ordinal, schedule.semimonthly_second_ordinal)
      end

      def allowed_period_lengths(first_ordinal, second_ordinal)
        ALLOWED_PERIOD_LENGTHS_BY_PAIR.fetch([ first_ordinal, second_ordinal ], [])
      end

      def resolve_occurrence(year, month, weekday, ordinal)
        if ordinal == -1
          last = Date.new(year, month, -1)
          last - ((last.wday - weekday) % 7)
        elsif ordinal.is_a?(Integer) && ordinal.between?(1, 4)
          first = Date.new(year, month, 1)
          first + ((weekday - first.wday) % 7) + ((ordinal - 1) * 7)
        else
          raise ArgumentError, "Unsupported ordinal: #{ordinal.inspect}"
        end
      end

      def nominal_paydays_for_month(year, month, weekday:, first_ordinal:, second_ordinal:)
        unless weekday.is_a?(Integer) && weekday.between?(0, 6) && valid_ordinals?(first_ordinal, second_ordinal)
          raise ArgumentError, "Invalid semimonthly weekday/ordinal configuration"
        end

        [
          resolve_occurrence(year, month, weekday, first_ordinal),
          resolve_occurrence(year, month, weekday, second_ordinal)
        ]
      end

      def period_ends(schedule, from:, to:)
        return [] unless configured?(schedule) && from && to && from <= to

        offset = schedule.pay_date_offset_days.to_i
        weekday = schedule.semimonthly_weekday
        first_ord = schedule.semimonthly_first_ordinal
        second_ord = schedule.semimonthly_second_ordinal

        cursor = (from + offset).beginning_of_month
        last_month = (to + offset).beginning_of_month
        ends = []
        while cursor <= last_month
          nominal_paydays_for_month(cursor.year, cursor.month, weekday: weekday, first_ordinal: first_ord,
            second_ordinal: second_ord).each do |nominal|
            period_end = nominal - offset
            ends << period_end if period_end >= from && period_end <= to
          end
          cursor = cursor.next_month
        end
        ends
      end

      def period_start_for(schedule, period_end)
        return nil unless configured?(schedule) && period_end

        offset = schedule.pay_date_offset_days.to_i
        weekday = schedule.semimonthly_weekday
        first_ord = schedule.semimonthly_first_ordinal
        second_ord = schedule.semimonthly_second_ordinal

        nominal = period_end + offset
        first_payday, second_payday = nominal_paydays_for_month(
          nominal.year, nominal.month, weekday: weekday, first_ordinal: first_ord, second_ordinal: second_ord
        )

        prev_nominal =
          if nominal == second_payday
            first_payday
          elsif nominal == first_payday
            prev_month = nominal.prev_month
            resolve_occurrence(prev_month.year, prev_month.month, weekday, second_ord)
          else
            return nil
          end

        (prev_nominal - offset) + 1
      end

      def period_containing(schedule, reference_date)
        return nil unless configured?(schedule) && reference_date

        offset = schedule.pay_date_offset_days.to_i
        weekday = schedule.semimonthly_weekday
        first_ord = schedule.semimonthly_first_ordinal
        second_ord = schedule.semimonthly_second_ordinal

        anchor_month = (reference_date + offset).beginning_of_month
        cursor = anchor_month.prev_month
        last_month = anchor_month.next_month.next_month

        while cursor <= last_month
          nominal_paydays_for_month(cursor.year, cursor.month, weekday: weekday, first_ordinal: first_ord,
            second_ordinal: second_ord).each do |nominal|
            period_end = nominal - offset
            period_start = period_start_for(schedule, period_end)
            return [ period_start, period_end ] if period_start && period_start <= reference_date && reference_date <= period_end
          end
          cursor = cursor.next_month
        end
        nil
      end

      def describe_rule(schedule)
        return nil unless configured?(schedule)

        first_label = ORDINAL_LABELS.fetch(schedule.semimonthly_first_ordinal)
        second_label = ORDINAL_LABELS.fetch(schedule.semimonthly_second_ordinal)
        weekday_name = Date::DAYNAMES.fetch(schedule.semimonthly_weekday)
        "#{first_label} and #{second_label} #{weekday_name}"
      end
    end
  end
end
