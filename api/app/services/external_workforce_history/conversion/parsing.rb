# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Reads AIRE column values from a stored payload. Values are exactly what
    # the bundle carried: ISO 8601 timestamps and dates as strings, decimals as
    # strings, times of day as "HH:MM[:SS]" or an ISO time on a placeholder date.
    module Parsing
      ZONE_NAME = PayrollBusinessClock::TIME_ZONE
      TIME_OF_DAY = /(?:\A|T)(\d{2}):(\d{2})(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?\z/
      CLOCK_TIME = /(?:\A|T)(\d{2}):(\d{2})(?::(\d{2}(?:\.\d+)?))?(Z|[+-]\d{2}:?\d{2})?\z/

      module_function

      def zone
        ActiveSupport::TimeZone[ZONE_NAME]
      end

      def instant(value)
        return if value.blank?

        Time.iso8601(value.to_s).utc
      rescue ArgumentError
        nil
      end

      def date(value)
        return if value.blank?

        Date.iso8601(value.to_s[0, 10])
      rescue ArgumentError
        nil
      end

      # Minutes after local midnight for a time-of-day column, or nil.
      def minutes_of_day(value)
        match = TIME_OF_DAY.match(value.to_s.strip)
        return unless match

        hours = match[1].to_i
        minutes = match[2].to_i
        hours <= 23 && minutes <= 59 ? hours * 60 + minutes : nil
      end

      def local_time(date, minutes)
        zone.local(date.year, date.month, date.day) + minutes.minutes
      end

      # Seconds after Guam midnight for a clock time AIRE stored in UTC (its
      # time_entries start_time/end_time columns), or nil. An explicit offset
      # is honored; a bare "HH:MM[:SS]" is UTC.
      def guam_seconds_of_utc_clock(value)
        match = CLOCK_TIME.match(value.to_s.strip)
        return unless match

        hours = match[1].to_i
        minutes = match[2].to_i
        seconds = match[3].to_r
        return unless hours <= 23 && minutes <= 59 && seconds < 60

        offset = match[4].to_s.match(/\A([+-])(\d{2}):?(\d{2})\z/)
        offset_seconds = offset ? (offset[2].to_i * 3600 + offset[3].to_i * 60) * (offset[1] == "-" ? -1 : 1) : 0
        (Time.utc(2000, 1, 1, hours, minutes) + seconds - offset_seconds).in_time_zone(zone).seconds_since_midnight
      end

      # AIRE's Payroll::PayableIntervals.bounds: both UTC clock times are read
      # in Guam and anchored on the entry's work_date; an end at or before the
      # start rolls to the next day.
      def guam_interval(date, start_seconds, end_seconds)
        from = zone.local(date.year, date.month, date.day) + start_seconds
        to = from.beginning_of_day + end_seconds
        to += 1.day if to <= from
        [ from, to ]
      end

      def decimal(value)
        return if value.nil? || value.to_s.strip.empty?

        BigDecimal(value.to_s)
      rescue ArgumentError
        nil
      end

      def bool(value)
        value == true || value.to_s == "true"
      end

      def text(value, max = nil)
        string = value.to_s.squish.presence
        max && string ? string.truncate(max, omission: "") : string
      end

      def seconds(decimal_hours)
        (decimal_hours * 3600).round
      end

      def workweek_start(company_id, date)
        workweek = CompanyWorkweek.for_date(company_id, date)
        start_weekday = workweek&.starts_on_weekday || 0
        date - ((date.wday - start_weekday) % 7).days
      end
    end
  end
end
