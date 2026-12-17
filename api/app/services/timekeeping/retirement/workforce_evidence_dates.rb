# frozen_string_literal: true

module Timekeeping
  module Retirement
    # The Guam calendar days an original AIRE record's evidence touches, read
    # from its stored payload (p5.01, #897), so a date hold reaches every
    # record it should whether or not the record was ever converted:
    # - work, pay, statement and leave dates and periods (work_date,
    #   period_start..period_end, start_date..end_date, pay and document
    #   dates), at the top level and in a record's embedded snapshot (a
    #   revision's entry, an exclusion's held line);
    # - clock instants (clock_in_at, clock_out_at, and a break's start and
    #   end, which carry no work_date), read in Guam;
    # - a time entry's start_time and end_time on its work_date: UTC clock
    #   times, bare ("22:00:00") or on a placeholder date
    #   ("2000-01-01T22:00:00Z"), read as AIRE's payable interval reads them
    #   (Conversion::Parsing): an end at or before the start rolls into the
    #   next Guam day, so overnight work touches both days.
    # The span runs from the earliest of these days to the latest. A record
    # with none is undated.
    module WorkforceEvidenceDates
      DATE_KEYS = %w[
        work_date source_work_date original_work_date week_start start_date end_date period_start period_end pay_date
        document_date effective_on
      ].freeze
      INSTANT_KEYS = %w[clock_in_at clock_out_at start_time end_time].freeze
      # Clock times, not instants, on a record that has a work_date.
      CLOCK_KEYS = %w[start_time end_time].freeze
      RANGE_PAIRS = [ %w[start_date end_date], %w[period_start period_end], %w[work_period_start work_period_end] ].freeze
      NESTED = "snapshot"
      # Every date-shaped value a record carries, at the top level or in its
      # embedded snapshot (a UTC instant reads as its UTC date here).
      SHAPED_DATES = [ nil, NESTED ].flat_map do |prefix|
        (DATE_KEYS + RANGE_PAIRS.flatten + INSTANT_KEYS).uniq.map do |key|
          path = "canonical_payload::jsonb #>> '{#{[ prefix, key ].compact.join(',')}}'"
          "CASE WHEN left(#{path}, 10) ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN left(#{path}, 10) END"
        end
      end.join(", ").freeze
      # A record's span (span) runs from its earliest valid date to its
      # latest, one Guam day later at most for an instant or overnight work.
      # Its earliest and latest date-shaped strings bound that span (a
      # malformed or placeholder one only widens them), so this keeps every
      # record whose span could touch [:low + 1, :high].
      CANDIDATE_SQL = "LEAST(#{SHAPED_DATES}) <= :high AND GREATEST(#{SHAPED_DATES}) >= :low".freeze
      # Records that carry any key a date can come from, at the top level or
      # in their embedded snapshot.
      DATED_KEYS_SQL = "jsonb_exists_any(canonical_payload::jsonb, ARRAY[:keys]) OR " \
                       "jsonb_exists_any(canonical_payload::jsonb -> 'snapshot', ARRAY[:keys])"
      ISO_DATE = /\A\d{4}-\d{2}-\d{2}/
      ISO_INSTANT = /\A\d{4}-\d{2}-\d{2}T/

      Parsing = ExternalWorkforceHistory::Conversion::Parsing

      module_function

      # [first, last] Guam dates, or nil.
      def span(payload)
        dates = days(payload)
        dates.concat(days(payload[NESTED])) if payload.is_a?(Hash) && payload[NESTED].is_a?(Hash)
        dates.empty? ? nil : dates.minmax
      end

      def overlaps?(payload, from, through)
        first, last = span(payload)
        first.present? && first <= through && last >= from
      end

      # Records that could touch [from, through], read in SQL before the
      # exact check (overlaps?), always a superset of it: the record's
      # earliest date-shaped value is on or before the last day, and its
      # latest, a day later for a UTC instant or overnight work, on or after
      # the first. The same whole-span semantics as span, so a record whose
      # dates fall either side of a hold (a nested work date before it, a
      # period after it) is kept.
      def candidate_sql(from, through)
        ActiveRecord::Base.sanitize_sql_array([ CANDIDATE_SQL, { low: (from - 1).iso8601, high: through.iso8601 } ])
      end

      # The latest Guam date any of the scope's records touches, read exactly
      # as holds read it (span): only real calendar dates count, so a
      # malformed one never outranks a valid one, and only a UTC instant or
      # overnight work reaches the next Guam day. nil when none is dated.
      def latest_date(scope)
        keys = (DATE_KEYS + RANGE_PAIRS.flatten + INSTANT_KEYS).uniq
        latest = nil
        scope.where(DATED_KEYS_SQL, keys: keys).find_each(batch_size: 500) do |record|
          last = span(record.payload)&.last
          latest = last if last && (latest.nil? || last > latest)
        rescue JSON::ParserError
          next
        end
        latest
      end

      def days(payload)
        return [] unless payload.is_a?(Hash)

        dates = (DATE_KEYS + RANGE_PAIRS.flatten).uniq.filter_map { |key| date(payload[key]) }
        clock_times = date(payload["work_date"]).present?
        INSTANT_KEYS.each do |key|
          next if clock_times && CLOCK_KEYS.include?(key)

          value = payload[key].to_s
          dates << Parsing.instant(value)&.in_time_zone(Parsing.zone)&.to_date if ISO_INSTANT.match?(value)
        end
        dates.concat(overnight_days(payload))
        dates.compact
      end

      def date(value)
        ISO_DATE.match?(value.to_s) && !ISO_INSTANT.match?(value.to_s) ? Parsing.date(value) : nil
      end

      # A time entry kept as UTC clock times on its Guam work_date. Only the
      # time of day is read, as Conversion::Parsing reads it, so a
      # placeholder date never dates the work.
      def overnight_days(payload)
        work = date(payload["work_date"])
        return [] unless work

        start_seconds = Parsing.guam_seconds_of_utc_clock(payload["start_time"])
        end_seconds = Parsing.guam_seconds_of_utc_clock(payload["end_time"])
        return [] unless start_seconds && end_seconds && start_seconds != end_seconds

        from, to = Parsing.guam_interval(work, start_seconds, end_seconds)
        # Work ending exactly at midnight doesn't touch the next day.
        [ from.to_date, (to - 1.second).to_date ]
      end
    end
  end
end
