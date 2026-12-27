# frozen_string_literal: true

module Timekeeping
  # A worker's own hours for one pay period, grouped by client, category and
  # task (p2.04). The one builder behind the screen, the CSV and the PDF, so
  # the three always show the same minutes.
  #
  # A linked employee's hours are their completed clock sessions (the split
  # lines when the session was split, otherwise the clock-in choice, or
  # Unassigned) and their Log my day submissions. A time-only contributor's
  # hours are the entries on their grant, which have no client or task. Each
  # minute carries its review status, so pending, needs-correction and denied
  # time is never shown as approved. Nothing here reads pay, rates or stubs.
  #
  # The subject always comes from the caller's own link or grant, never from
  # a request parameter. Callers run it inside the company's tenant scope.
  class WorkSummary
    MAX_RECORDED_PERIODS = 26
    MAX_SCHEDULED_PERIODS = 6
    MAX_LINEAGE_DEPTH = 5
    ACTIVE_RUN_STATUSES = %w[draft calculated approved committed].freeze
    FALLBACK_MONTHS = 6
    PERIOD_KEY = /\A(\d{4}-\d{2}-\d{2})\.\.(\d{4}-\d{2}-\d{2})\z/

    STATUS_LABELS = {
      "approved" => "Approved",
      "pending" => "Pending review",
      "needs_correction" => "Needs correction",
      "denied" => "Denied",
      "submitted" => "Submitted"
    }.freeze
    SOURCE_LABELS = {
      "clock" => "Clock sessions",
      "day_log" => "Log my day",
      "time_only" => "Time for costing"
    }.freeze
    PERIOD_SOURCE_LABELS = {
      "pay_run" => "Pay period",
      "schedule" => "Scheduled pay period",
      "open" => "Since the last pay period",
      "month" => "Calendar month"
    }.freeze

    UNASSIGNED_CLIENT = "Unassigned"
    NO_CATEGORY = "Uncategorized"
    NO_TASK = "No task"
    ADJUSTMENT_CATEGORY = "Clock correction"
    ADJUSTMENT_TASK = "Not yet re-split"

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status:)
        @code = code
        @status = status
        super(message)
      end
    end

    Period = Data.define(:start_date, :end_date, :source) do
      def key
        "#{start_date.iso8601}..#{end_date.iso8601}"
      end

      def covers?(date)
        date.between?(start_date, end_date)
      end

      def label
        same_year = start_date.year == end_date.year
        from = start_date.strftime(same_year ? "%b %-d" : "%b %-d, %Y")
        "#{from} – #{end_date.strftime('%b %-d, %Y')}"
      end
    end

    # One allocation of minutes: where it went, how settled it is, and where
    # it came from.
    Entry = Data.define(:client, :category, :task, :minutes, :status, :source, :adjustment)

    def self.for_employee(link:)
      new(company: link.company, worker_name: link.employee.display_name, kind: "employee", employee: link.employee)
    end

    def self.for_time_only(grant:, user:)
      new(company: grant.company, worker_name: user.name.presence || user.email, kind: "time_only", grant: grant, user: user)
    end

    # "This pay period" and "Last pay period" for the team hours views: the
    # same periods a worker's own hours use (pay runs, then the pay
    # schedule), dates only. Nil for either when the company has neither, so
    # a calendar fallback is never called a pay period.
    def self.quick_pay_periods(company, today: PayrollBusinessClock.today)
      summary = new(company: company, worker_name: "", kind: "employee")
      periods = summary.available_periods(today)
        .select { |row| %w[pay_run schedule].include?(row.source) }
        .sort_by { |row| [ row.start_date, row.end_date ] }.reverse
      current = periods.find { |row| row.covers?(today) }
      last = periods.find { |row| row.end_date < (current&.start_date || today) && row.end_date >= row.start_date }
      # The first pay run already on record has no run before it: the pay
      # schedule still knows the period that came first.
      last ||= current && summary.scheduled_period_before(current.start_date, today)
      { "current" => current, "last" => last }.compact.transform_values do |row|
        { "start_date" => row.start_date.iso8601, "end_date" => row.end_date.iso8601 }
      end
    end

    def self.hours(minutes)
      format("%.2f", minutes.to_r / 60)
    end

    # One row per task, in the payload's order: what the CSV and PDF list.
    def self.rows(payload)
      payload.fetch("clients").flat_map do |client|
        client.fetch("categories").flat_map do |category|
          category.fetch("tasks").map do |task|
            task.slice("minutes", "hours", "by_status").merge("client" => client["name"], "category" => category["name"], "task" => task["name"])
          end
        end
      end
    end

    def self.export_filename(payload, extension)
      period = payload.fetch("period")
      "work-summary-#{period['start_date']}-to-#{period['end_date']}.#{extension}"
    end

    def initialize(company:, worker_name:, kind:, employee: nil, grant: nil, user: nil)
      @company = company
      @worker_name = worker_name
      @kind = kind
      @employee = employee
      @grant = grant
      @user = user
    end

    # The summary for the requested period (its key), or the period that
    # covers today when none is named.
    def payload(period_key: nil, today: PayrollBusinessClock.today, now: Time.current)
      periods = available_periods(today)
      period = select_period!(periods, period_key, today)
      entries, open_sessions, adjusted = time_only? ? time_only_entries(period) : employee_entries(period, now)

      {
        "worker" => { "name" => @worker_name, "kind" => @kind },
        "company" => { "name" => @company.name, "demo" => @company.demo? },
        "period" => serialize_period(period, today),
        "periods" => periods.map { |row| serialize_period(row, today) },
        "statuses" => statuses.map { |key| { "key" => key, "label" => STATUS_LABELS.fetch(key) } },
        "sources" => sources.map { |key| { "key" => key, "label" => SOURCE_LABELS.fetch(key) } },
        "clients" => group(entries),
        "totals" => totals(entries),
        "notes" => notes(open_sessions, adjusted),
        "generated_at" => now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601
      }
    end

    # Regular pay runs (a void-and-redo counts once), then the pay schedule's
    # periods after the last run, then whatever still leaves today uncovered.
    # Newest first. A time-only contributor never sees pay runs: their list
    # comes from the pay schedule or calendar months alone.
    def available_periods(today)
      recorded = time_only? ? [] : recorded_periods(today)
      latest_end = recorded.map(&:end_date).max
      periods = scheduled_periods(today, latest_end) + recorded
      return periods if periods.any? { |row| row.covers?(today) }

      if latest_end && latest_end < today
        [ Period.new(start_date: latest_end + 1, end_date: today, source: "open") ] + periods
      elsif periods.empty?
        (0...FALLBACK_MONTHS).map do |back|
          month = today.beginning_of_month << back
          Period.new(start_date: month, end_date: month.end_of_month, source: "month")
        end
      else
        periods
      end
    end

    # The pay schedule's period that ends the day before date, or nil.
    def scheduled_period_before(date, today)
      schedule = CompanyPaySchedule.for_date(@company.id, today)
      schedule && scheduled_period_covering(schedule, date - 1)
    end

    private

    # Regular runs that still stand, each date range once: the original
    # regular run, or the correction run that replaced a voided one (a redo
    # is run_purpose "correction" but its lineage is a regular run). Voided
    # runs and retired history are never listed.
    def recorded_periods(today)
      scope = PayPeriod.where(company_id: @company.id, cycle: "regular", status: ACTIVE_RUN_STATUSES,
        test_workspace_role: nil, parallel_run: false, voided_at: nil)
        .where(start_date: ..today).where("end_date >= start_date")
      originals = scope.where(run_purpose: "regular", correction_status: nil)
        .order(start_date: :desc, end_date: :desc).limit(MAX_RECORDED_PERIODS).pluck(:start_date, :end_date)
      redos = scope.where(run_purpose: %w[regular correction], correction_status: "correction")
        .order(start_date: :desc, end_date: :desc).limit(MAX_RECORDED_PERIODS)
        .pluck(:start_date, :end_date, :source_pay_period_id)
        .select { |_, _, source_id| regular_lineage?(source_id) }.map { |start_date, end_date, _| [ start_date, end_date ] }

      (originals + redos).uniq.sort_by { |start_date, end_date| [ start_date, end_date ] }.reverse.first(MAX_RECORDED_PERIODS)
        .map { |start_date, end_date| Period.new(start_date: start_date, end_date: end_date, source: "pay_run") }
    end

    # Whether a correction's source chain starts at a regular pay run (a
    # redo of a redo walks back through the voided corrections).
    def regular_lineage?(source_id)
      MAX_LINEAGE_DEPTH.times do
        return false if source_id.nil?

        row = PayPeriod.where(company_id: @company.id, id: source_id).pick(:cycle, :run_purpose, :correction_status, :source_pay_period_id)
        return false unless row

        cycle, run_purpose, correction_status, parent_id = row
        return false unless cycle == "regular"
        return correction_status.in?([ nil, "voided" ]) if run_purpose == "regular"
        return false unless run_purpose == "correction"

        source_id = parent_id
      end
      false
    end

    def time_only?
      @kind == "time_only"
    end

    def statuses
      time_only? ? %w[submitted] : %w[approved pending needs_correction denied]
    end

    def sources
      time_only? ? %w[time_only] : %w[clock day_log]
    end

    def select_period!(periods, period_key, today)
      if period_key.nil? || period_key == ""
        return periods.find { |row| row.covers?(today) } || periods.first
      end

      period = period_key.is_a?(String) && period_key.match?(PERIOD_KEY) && periods.find { |row| row.key == period_key }
      raise Error.new("invalid_pay_period", "Choose one of the listed pay periods.", status: :unprocessable_content) unless period

      period
    end

    # The automatic schedule's periods from the one covering today back to
    # the last recorded run. A manual-dates schedule has none.
    def scheduled_periods(today, latest_end)
      schedule = CompanyPaySchedule.for_date(@company.id, today)
      return [] unless schedule

      rows = []
      current = scheduled_period_covering(schedule, today)
      while current && rows.size < MAX_SCHEDULED_PERIODS && (latest_end.nil? || current.start_date > latest_end)
        rows << current
        current = scheduled_period_covering(schedule, current.start_date - 1)
      end
      rows
    end

    def scheduled_period_covering(schedule, date)
      case schedule.period_rule
      when "weekly"
        return nil if schedule.period_start_weekday.nil?

        start = date - ((date.wday - schedule.period_start_weekday) % 7)
        Period.new(start_date: start, end_date: start + 6, source: "schedule")
      when "biweekly"
        anchor = schedule.period_anchor_date
        return nil if anchor.nil?

        start = anchor + (((date - anchor).to_i / 14) * 14)
        Period.new(start_date: start, end_date: start + 13, source: "schedule")
      when "semimonthly"
        if date.day <= 15
          Period.new(start_date: date.beginning_of_month, end_date: date.change(day: 15), source: "schedule")
        else
          Period.new(start_date: date.change(day: 16), end_date: date.end_of_month, source: "schedule")
        end
      when "semimonthly_nth_weekdays"
        start_date, end_date = PaySchedule::NthWeekdayCalendar.period_containing(schedule, date)
        start_date && Period.new(start_date: start_date, end_date: end_date, source: "schedule")
      end
    end

    def serialize_period(period, today)
      {
        "key" => period.key,
        "start_date" => period.start_date.iso8601,
        "end_date" => period.end_date.iso8601,
        "label" => period.label,
        "source" => period.source,
        "source_label" => PERIOD_SOURCE_LABELS.fetch(period.source),
        "current" => period.covers?(today)
      }
    end

    # Completed sessions counted on their (corrected) work date, then Log my
    # day. Returns the entries, the sessions still open and whether a split
    # no longer matches its session.
    def employee_entries(period, now)
      range = period.start_date..period.end_date
      subject = TimekeepingClockSubject.find_by(company_id: @company.id, subject_kind: "employee", employee_id: @employee.id)
      entries = []
      open_sessions = 0
      adjusted = false

      if subject
        shifts = subject_shifts(subject, range)
        open_sessions = shifts.count { |shift| !shift.completed? && shift.clock_in_work_date.between?(range.first, range.last) }
        completed = shifts.select(&:completed?).filter_map do |shift|
          session = WorkLines.effective_session(shift, now: now)
          [ shift, session ] if range.cover?(session[:work_date]) && session[:minutes].positive?
        end
        logs = TimekeepingWorkLog.where(company_id: @company.id, shift_id: completed.map { |shift, _| shift.id }).to_a
        revisions = WorkLines.current_lines_by_log(logs)
        logs_by_shift = logs.index_by(&:shift_id)

        completed.each do |shift, session|
          status = shift_status(shift, now)
          log = logs_by_shift[shift.id]
          if log
            lines = revisions[log.id]&.lines.to_a || []
            lines.each { |line| entries << line_entry(line, status, "clock") }
            remainder = session[:minutes] - lines.sum(&:minutes)
            if remainder.nonzero?
              adjusted = true
              entries << Entry.new(client: nil, category: [ :adjustment, ADJUSTMENT_CATEGORY ], task: [ :adjustment, ADJUSTMENT_TASK ],
                minutes: remainder, status: status, source: "clock", adjustment: true)
            end
          else
            entries << attribution_entry(shift.work_attribution, session[:minutes], status)
          end
        end
      end

      day_logs = TimekeepingWorkLog.where(company_id: @company.id, employee_id: @employee.id, kind: "day_log", work_date: range).to_a
      day_revisions = WorkLines.current_lines_by_log(day_logs)
      day_logs.each do |log|
        # A worker's day log is always created pending (only split lines are
        # "not_required"), so anything but approved is still in the review queue.
        status = log.review_status == "approved" ? "approved" : "pending"
        (day_revisions[log.id]&.lines.to_a || []).each { |line| entries << line_entry(line, status, "day_log") }
      end

      [ entries, open_sessions, adjusted ]
    end

    # The subject's sessions recorded in the period, or corrected into it.
    def subject_shifts(subject, range)
      scope = TimekeepingShift.not_withdrawn.where(company_id: @company.id, clock_subject_id: subject.id)
      corrected_ids = TimekeepingShiftCorrection.where(company_id: @company.id, clock_subject_id: subject.id,
        corrected_clock_in_work_date: range).distinct.pluck(:shift_id)
      scope.where(clock_in_work_date: range).or(scope.where(id: corrected_ids))
        .preload(:corrections, :review_decisions, :work_attribution).order(:clocked_in_at, :id).to_a
    end

    # The latest decision counts only while it still covers the latest
    # correction and the material evidence it was made on (neighboring
    # shifts, exceptions, profile), as in shift review. Anything else waits
    # for review.
    def shift_status(shift, now)
      correction = shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
      decision = shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }
      return "pending" unless decision
      return "pending" unless decision.target_source_revision == (correction&.revision_number || 0) &&
        decision.shift_correction_id == correction&.id
      return decision.review_status if decision.metadata&.dig("material_evidence_fingerprint").blank?

      snapshot = shift_review.effective_review_snapshot_for_shift(company: @company, shift: shift, now: now)
      snapshot[:decision_current] ? decision.review_status : "pending"
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      "pending"
    end

    def shift_review
      @shift_review ||= Timekeeping::ShiftReview.new
    end

    def line_entry(line, status, source)
      Entry.new(
        client: line.client_choice_id && [ line.client_choice_id, line.client_name_snapshot, line.internal_client ],
        category: line.category_choice_id && [ line.category_choice_id, line.category_name_snapshot ],
        task: line.task_choice_id && [ line.task_choice_id, line.task_name_snapshot ],
        minutes: line.minutes, status: status, source: source, adjustment: false
      )
    end

    def attribution_entry(attribution, minutes, status)
      Entry.new(
        client: attribution && [ attribution.client_choice_id, attribution.client_name_snapshot, attribution.internal_client ],
        category: attribution&.category_choice_id && [ attribution.category_choice_id, attribution.category_name_snapshot ],
        task: attribution&.task_choice_id && [ attribution.task_choice_id, attribution.task_name_snapshot ],
        minutes: minutes, status: status, source: "clock", adjustment: false
      )
    end

    def time_only_entries(period)
      minutes = TimekeepingTimeOnlyEntry.where(company_id: @company.id, grant_id: @grant.id, user_id: @user.id,
        work_date: period.start_date..period.end_date).pluck(:minutes)
      entries = minutes.map do |value|
        Entry.new(client: nil, category: nil, task: nil, minutes: value, status: "submitted", source: "time_only", adjustment: false)
      end
      [ entries, 0, false ]
    end

    # Client -> category -> task, each with its minutes by status. Names are
    # the ones recorded with the work, so an archived, merged or renamed
    # choice keeps its original attribution. Clients sort by name, then
    # internal work, then Unassigned.
    def group(entries)
      entries.group_by(&:client).map do |client, client_entries|
        categories = client_entries.group_by(&:category).map do |category, category_entries|
          tasks = category_entries.group_by(&:task).map do |task, task_entries|
            sums(task_entries).merge("name" => task ? task[1] : NO_TASK, "unassigned" => task.nil?,
              "adjustment" => task_entries.first.adjustment)
          end
          sums(category_entries).merge("name" => category ? category[1] : NO_CATEGORY, "unassigned" => category.nil?,
            "tasks" => tasks.sort_by { |row| sort_key(row) })
        end
        sums(client_entries).merge("name" => client ? client[1] : UNASSIGNED_CLIENT, "internal" => client ? client[2] == true : false,
          "unassigned" => client.nil?, "categories" => categories.sort_by { |row| sort_key(row) })
      end.sort_by { |row| [ row["unassigned"] ? 2 : (row["internal"] ? 1 : 0), row["name"].downcase, row["name"] ] }
    end

    def sort_key(row)
      [ row["adjustment"] ? 2 : (row["unassigned"] ? 1 : 0), row["name"].downcase, row["name"] ]
    end

    def sums(entries)
      total = entries.sum(&:minutes)
      by_status = statuses.index_with { |key| entries.select { |entry| entry.status == key }.sum(&:minutes) }
      {
        "minutes" => total,
        "hours" => self.class.hours(total),
        "by_status" => by_status.transform_values { |value| { "minutes" => value, "hours" => self.class.hours(value) } }
      }
    end

    def totals(entries)
      sums(entries).merge(
        "by_source" => sources.index_with do |key|
          value = entries.select { |entry| entry.source == key }.sum(&:minutes)
          { "minutes" => value, "hours" => self.class.hours(value) }
        end
      )
    end

    def notes(open_sessions, adjusted)
      if time_only?
        return [
          "Time for costing only. It isn't paid time and has no review step.",
          "Entries have no client, category or task, so they are listed under Unassigned."
        ]
      end

      rows = [
        "Includes your finished clock sessions and your Log my day submissions in this period.",
        "Only approved time has been reviewed. Pending, needs-correction and denied time is not approved.",
        "This is a work summary, not a pay statement."
      ]
      if open_sessions.positive?
        rows << "#{open_sessions} #{open_sessions == 1 ? 'session is' : 'sessions are'} still open and not included until you clock out."
      end
      if adjusted
        rows << "A manager changed a session's worked time after it was split. The difference is listed under Unassigned until the split is corrected."
      end
      rows << "Lines saved on your device but not submitted are not included."
      rows
    end
  end
end
