# frozen_string_literal: true

module PayrollSubmissions
  # Which pay periods a company is offered for submissions.
  #
  # The company's active pay schedule decides. Weekly, anchored biweekly,
  # and semimonthly rules can supply their own periods. Manual or incomplete
  # rules offer the regular pay periods Cornerstone has created. Periods
  # already used for a submission stay listed either way.
  class Catalog
    TIME_ZONE = "Pacific/Guam"
    DERIVED_PAST_PERIODS = 4
    CREATED_PERIOD_LOOKBACK = 120.days
    LIST_LIMIT = 12

    Entry = Struct.new(:start_date, :end_date, :pay_date, :pay_period, :schedule, :source, :record, keyword_init: true) do
      def ref
        record ? record.id.to_s : PayrollSubmissionPeriod.ref_for(start_date, end_date)
      end
    end

    WorkbookPeriod = Struct.new(:company, :start_date, :end_date, :pay_date, :company_pay_schedule, keyword_init: true) do
      def company_id = company.id
      def resolved_company_workweek = CompanyWorkweek.for_date(company.id, start_date)
    end

    def self.today
      Time.current.in_time_zone(TIME_ZONE).to_date
    end

    # today: fixed local date for tests; otherwise each period opens on its
    # schedule's own local date.
    def initialize(company:, today: nil)
      @company = company
      @fixed_today = today
      @today = today || self.class.today
    end

    attr_reader :today, :company

    def schedule
      return @schedule if defined?(@schedule)

      @schedule = CompanyPaySchedule.for_date(@company.id, @today)
    end

    def derives_from_schedule?
      derivable?(schedule)
    end

    def derivable?(target)
      return false unless target

      case target.period_rule
      when "weekly" then target.period_anchor_date.present? || (0..6).cover?(target.period_start_weekday)
      when "biweekly" then target.period_anchor_date.present?
      when "semimonthly" then true
      when "semimonthly_nth_weekdays" then PaySchedule::NthWeekdayCalendar.configured?(target)
      else false
      end
    end

    def next_scheduled_entry(on_or_after:)
      target = CompanyPaySchedule.for_date(company.id, on_or_after)
      return unless derivable?(target)

      reference = on_or_after
      loop do
        start_date, end_date = derived_ranges(target, reference).first
        return if target.ends_on && end_date > target.ends_on
        if start_date >= target.effective_on
          return Entry.new(start_date: start_date, end_date: end_date,
            pay_date: PaydayRule.proposed_pay_date(target, end_date), schedule: target, source: "schedule")
        end

        reference = end_date.next_day
      end
    end

    # Derived cycles of one schedule that overlap from..through, oldest first.
    # Reads only the given schedule, so callers can preload schedules for many
    # companies (the firm run board) without a query per company.
    def scheduled_cycles(target, from:, through:)
      return [] unless derivable?(target)

      ranges = []
      reference = through
      loop do
        batch = derived_ranges(target, reference)
        ranges.concat(batch)
        oldest_start = batch.map(&:first).min
        break if oldest_start <= from

        reference = oldest_start - 1
      end
      ranges.uniq.filter_map do |start_date, end_date|
        next if end_date < from || start_date > through
        next if start_date < target.effective_on || (target.ends_on && end_date > target.ends_on)

        Entry.new(start_date: start_date, end_date: end_date, schedule: target, source: "schedule",
          pay_date: target.scheduled_pay_date_for(end_date))
      end.sort_by(&:end_date)
    end

    # Newest first: saved periods and offered ones, without duplicates.
    def entries
      records = PayrollSubmissionPeriod.includes(:pay_period, :company_pay_schedule).where(company_id: @company.id).order(end_date: :desc, id: :desc).limit(LIST_LIMIT).to_a
      offered = offered_entries
      by_dates = records.index_by { |record| [ record.start_date, record.end_date ] }
      offered.each { |entry| entry.record ||= by_dates.delete([ entry.start_date, entry.end_date ]) }
      saved = by_dates.values.map { |record| entry_for_record(record) }
      (offered + saved).sort_by { |entry| [ -entry.end_date.jd, -(entry.record&.id || 0) ] }.first(LIST_LIMIT)
    end

    # A period ref is a saved id, or start_end dates the catalog offers now.
    def resolve(ref)
      ref = ref.to_s
      if ref.match?(/\A[1-9]\d*\z/)
        record = PayrollSubmissionPeriod.find_by(id: ref.to_i, company_id: @company.id)
        return record && entry_for_record(record)
      end

      match = ref.match(/\A(\d{4}-\d{2}-\d{2})_(\d{4}-\d{2}-\d{2})\z/)
      return unless match

      start_date = Date.iso8601(match[1])
      end_date = Date.iso8601(match[2])
      record = PayrollSubmissionPeriod.find_by(company_id: @company.id, start_date: start_date, end_date: end_date)
      return entry_for_record(record) if record

      offered_entries.find { |entry| entry.start_date == start_date && entry.end_date == end_date }
    rescue Date::Error
      nil
    end

    # Saves an offered period on first use. Safe under concurrent first use.
    def materialize!(entry)
      return entry.record if entry.record

      PayrollSubmissionPeriod.create_or_find_by!(company_id: @company.id, start_date: entry.start_date, end_date: entry.end_date) do |record|
        record.pay_date = entry.pay_date
        record.company_pay_schedule = entry.schedule
        record.source = entry.source
      end.tap { |record| entry.record = record }
    end

    # Uses the period's own schedule timezone, so a company behind Guam does
    # not open early.
    def open_for_files?(entry)
      local_today(entry.schedule || schedule) >= entry.end_date
    end

    def pay_date_for(entry)
      pay_period = live_pay_period(entry)
      pay_period&.pay_date || entry.record&.pay_date || entry.pay_date
    end

    def preload_live_pay_periods(entries)
      @candidates_by_dates = unclaimed_pay_periods.where(start_date: entries.map(&:start_date), end_date: entries.map(&:end_date))
        .order(:id).to_a.group_by { |period| [ period.start_date, period.end_date ] }
      @voided_by_dates = VoidedDates.scope(company.id).where(start_date: entries.map(&:start_date), end_date: entries.map(&:end_date))
        .to_a.group_by { |period| [ period.start_date, period.end_date ] }
    end

    def live_pay_period(entry)
      # A retained explicit link must never switch to a different run by dates.
      linked = entry.record ? entry.record.pay_period : entry.pay_period
      return linked.correction_status == "voided" ? nil : linked if linked

      matching_pay_period(entry.start_date, entry.end_date)
    end

    # A live run keeps its pinned schedule. Before a run exists, both the
    # workbook template and upload check use the portal period's schedule.
    def workbook_period(entry)
      live_pay_period(entry) || WorkbookPeriod.new(
        company: company, start_date: entry.start_date, end_date: entry.end_date,
        pay_date: entry.record&.pay_date || entry.pay_date, company_pay_schedule: entry.schedule
      )
    end

    # Every pay period that exists for this entry: the linked one, voided or
    # not, or all the unclaimed ones with its dates. Empty means Cornerstone
    # hasn't created the pay period yet.
    def existing_pay_periods(entry)
      linked = entry.record ? entry.record.pay_period : entry.pay_period
      linked ? [ linked ] : matching_candidates(entry.start_date, entry.end_date)
    end

    def voided_pay_period?(entry)
      (entry.record&.pay_period || entry.pay_period)&.correction_status == "voided"
    end

    # A voided run for these dates, linked or not, and no live run to use:
    # say where the pay goes instead (see VoidedDates).
    def retired_link_warning(entry)
      return if live_pay_period(entry)

      runs = @voided_by_dates&.fetch([ entry.start_date, entry.end_date ], [])
      VoidedDates.find(company_id: company.id, start_date: entry.start_date, end_date: entry.end_date,
        linked: entry.record&.pay_period, runs: runs)&.message
    end

    def ambiguous_pay_period_ids(entry)
      return [] if entry.record&.pay_period_id || (!entry.record && entry.pay_period)

      candidates = matching_candidates(entry.start_date, entry.end_date)
      candidates.many? ? candidates.map(&:id) : []
    end

    private

    def entry_for_record(record)
      Entry.new(start_date: record.start_date, end_date: record.end_date, pay_date: record.pay_date,
        pay_period: record.pay_period, schedule: record.company_pay_schedule, source: record.source, record: record)
    end

    def local_today(target)
      return @fixed_today if @fixed_today

      zone = ActiveSupport::TimeZone[target&.timezone.to_s] || ActiveSupport::TimeZone[TIME_ZONE]
      Time.current.in_time_zone(zone).to_date
    end

    # The current schedule's periods, plus periods that ended before it took
    # effect: created pay periods and, when the preceding schedule had a
    # derivable rule, its derived periods. A schedule change never hides a
    # period that still needs files. Duplicates keep the linked pay period.
    def offered_entries
      @offered_entries ||= begin
        list = derivable?(schedule) ? derived_entries_for(schedule, @today) : created_entries
        if schedule
          cutoff = schedule.effective_on
          list += created_entries.select { |entry| entry.end_date < cutoff } if derivable?(schedule)
          previous = CompanyPaySchedule.for_date(@company.id, cutoff - 1)
          if derivable?(previous)
            list += derived_entries_for(previous, cutoff - 1)
              .select { |entry| entry.end_date < cutoff && entry.end_date >= @today - CREATED_PERIOD_LOOKBACK }
          end
        end
        list.group_by { |entry| [ entry.start_date, entry.end_date ] }.values
          .map { |same| same.find(&:pay_period) || same.first }
          .sort_by { |entry| -entry.end_date.jd }
      end
    end

    def derived_entries_for(target, reference)
      derived_ranges(target, reference).filter_map do |start_date, end_date|
        next if start_date < target.effective_on || (target.ends_on && end_date > target.ends_on)

        pay_period = matching_pay_period(start_date, end_date)
        next if pay_period.nil? && target.payday_exception_expired_for?(end_date)

        Entry.new(start_date: start_date, end_date: end_date, schedule: target, source: "schedule", pay_period: pay_period,
          pay_date: pay_period&.pay_date || PaydayRule.proposed_pay_date(target, end_date))
      end
    end

    def derived_ranges(target, reference)
      if target.period_rule == "semimonthly_nth_weekdays"
        ranges = []
        cursor = reference
        (DERIVED_PAST_PERIODS + 1).times do
          period = PaySchedule::NthWeekdayCalendar.period_containing(target, cursor)
          break unless period

          ranges << period
          cursor = period.first - 1
        end
        return ranges
      end

      if target.period_rule == "semimonthly"
        cursor = reference.day <= 15 ? reference.beginning_of_month : reference.change(day: 16)
        ranges = []
        (DERIVED_PAST_PERIODS + 1).times do
          ranges << [ cursor, cursor.day == 1 ? cursor.change(day: 15) : cursor.end_of_month ]
          cursor = cursor.day == 1 ? cursor.prev_month.change(day: 16) : cursor.change(day: 1)
        end
        return ranges
      end

      length = target.period_rule == "weekly" ? 7 : 14
      # A weekday fixes the start of every weekly cycle. Biweekly rules
      # still need an anchor to identify which of the two weeks starts it.
      anchor = target.period_anchor_date || (reference - ((reference.wday - target.period_start_weekday) % 7))
      current = anchor + (((reference - anchor).to_i / length).floor * length)
      (0..DERIVED_PAST_PERIODS).map do |offset|
        start_date = current - (offset * length)
        [ start_date, start_date + (length - 1) ]
      end
    end

    def created_entries
      @created_entries ||= begin
        created = created_pay_periods.to_a
        candidates = unclaimed_pay_periods.where(start_date: created.map(&:start_date), end_date: created.map(&:end_date))
          .order(:id).to_a.group_by { |run| [ run.start_date, run.end_date ] }
        @matching_candidates ||= {}
        created.group_by { |run| [ run.start_date, run.end_date ] }.map do |key, runs|
          @matching_candidates[key] = candidates.fetch(key, [])
          pay_period = runs.first
          Entry.new(start_date: pay_period.start_date, end_date: pay_period.end_date, pay_date: pay_period.pay_date,
            pay_period: matching_pay_period(pay_period.start_date, pay_period.end_date), schedule: pay_period.company_pay_schedule, source: "pay_period")
        end
      end
    end

    def created_pay_periods
      offerable_pay_periods.where("end_date >= ?", @today - CREATED_PERIOD_LOOKBACK).order(end_date: :desc, id: :desc).limit(LIST_LIMIT)
    end

    def matching_candidates(start_date, end_date)
      key = [ start_date, end_date ]
      return @candidates_by_dates[key] if @candidates_by_dates&.key?(key)

      @matching_candidates ||= {}
      @matching_candidates[key] ||= unclaimed_pay_periods.where(start_date: start_date, end_date: end_date).order(:id).to_a
    end

    def matching_pay_period(start_date, end_date)
      candidates = matching_candidates(start_date, end_date)
      candidates.first if candidates.one?
    end

    def unclaimed_pay_periods
      offerable_pay_periods.where.not(id: PayrollSubmissionPeriod.where.not(pay_period_id: nil).select(:pay_period_id))
    end

    def offerable_pay_periods
      PayPeriod.portal_submission_runs.where(company_id: @company.id)
    end
  end
end
