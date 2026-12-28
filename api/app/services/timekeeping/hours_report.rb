# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  # Staff hours for one period across a company (p2.05): the one builder
  # behind the hours report's Overview, People, Daily and Review views, the
  # payroll-hours PDF, the per-employee timesheet PDF and the detailed and
  # summary CSVs, so every view and file shows the same minutes.
  #
  # Rows are allocations, counted the way the worker's own work summary
  # (p2.04) counts them: a completed clock session's current split lines (or
  # its clock-in choice when never split), any difference left after a later
  # clock correction, each Log my day line, and each time-only entry. Each row
  # keeps its review status, so pending, needs-correction and denied time is
  # never shown as approved. Open sessions are listed, not counted.
  #
  # Rows are flagged, without changing any time, when they are uncategorized,
  # have no client, overlap other time for the same person (clock sessions across midnight too), or are
  # unresolved (waiting for review, needing a correction, missing required
  # details, or a split that no longer matches its session).
  #
  # The scope is the review groups a reviewer is assigned to, plus time-only
  # contributors when they may see them; the builder never reads the actor,
  # so a saved export can be rebuilt with the scope it was made with. Callers
  # run it inside the company's tenant scope.
  class HoursReport
    MAX_RANGE_DAYS = 62
    ROW_LIMIT = 5000

    STATUSES = %w[approved pending needs_correction denied submitted].freeze
    STATUS_LABELS = {
      "approved" => "Approved",
      "pending" => "Pending review",
      "needs_correction" => "Needs correction",
      "denied" => "Denied",
      "submitted" => "Time for costing"
    }.freeze
    SOURCES = %w[clock day_log time_only].freeze
    SOURCE_LABELS = WorkSummary::SOURCE_LABELS
    FLAGS = %w[uncategorized client_less overlapping unresolved].freeze
    FLAG_LABELS = {
      "uncategorized" => "Uncategorized",
      "client_less" => "No client",
      "overlapping" => "Overlapping",
      "unresolved" => "Unresolved"
    }.freeze
    FLAG_NOTES = {
      "uncategorized" => "Clock or Log my day time with no work category.",
      "client_less" => "Clock or Log my day time with no client (Internal – Cornerstone counts as a client).",
      "overlapping" => "Time that overlaps other time recorded for the same person, including a session running past midnight.",
      "unresolved" => "Open sessions, time waiting for review or a correction, and time missing required details."
    }.freeze
    # The practice company's internal client is a firm detail; client
    # companies get the plain definition.
    CLIENT_LESS_NOTE = "Clock or Log my day time with no client."

    REASON_LABELS = {
      "pending_review" => "Waiting for shift review",
      "needs_correction" => "Shift review asked for a correction",
      "missing_details" => "Missing a required client, category or task",
      "split_total_changed" => "Session time changed after it was split",
      "day_log_pending" => "Log my day waiting for review",
      "open_session" => "Clock session still open",
      "clock_overlap" => "Clock sessions overlap",
      "day_log_and_clock" => "Log my day on a day with clock sessions",
      "repeated_day_log" => "More than one Log my day that day",
      "over_24_hours" => "More than 24 hours recorded that day"
    }.freeze
    PERIOD_SOURCE_LABELS = WorkSummary::PERIOD_SOURCE_LABELS.merge("custom" => "Custom dates").freeze

    UNASSIGNED_CLIENT = WorkSummary::UNASSIGNED_CLIENT
    NO_CATEGORY = WorkSummary::NO_CATEGORY
    ADJUSTMENT_CATEGORY = WorkSummary::ADJUSTMENT_CATEGORY

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_content, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    # Who the report covers: the review groups' workers, and time-only
    # contributors when include_time_only.
    Scope = Data.define(:group_ids, :include_time_only) do
      def self.from_h(hash)
        new(group_ids: Array(hash["group_ids"]).map(&:to_i).uniq.sort, include_time_only: hash["include_time_only"] == true)
      end

      def to_h
        { "group_ids" => group_ids.map(&:to_i).uniq.sort, "include_time_only" => include_time_only == true }
      end

      # Whether everything this scope shows is inside another one.
      def within?(other)
        (group_ids - other.group_ids).empty? && (!include_time_only || other.include_time_only)
      end

      def empty?
        group_ids.empty? && !include_time_only
      end
    end

    def self.hours(minutes)
      WorkSummary.hours(minutes)
    end

    def self.serialize_period(period, today: PayrollBusinessClock.today)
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

    def initialize(company:, period:, scope:, now: Time.current.floor(6))
      @company = company
      @period = period
      @range = period.start_date..period.end_date
      @scope = scope
      @now = now
    end

    attr_reader :period, :scope

    # The whole report, or one person's part of it (person_key), which is what
    # the timesheet prints. Raises Error when person_key isn't in the report.
    def payload(person_key: nil)
      build!
      rows = @rows
      open_sessions = @open_sessions
      person = nil
      if person_key
        person = @people[person_key]
        raise Error.new("person_not_found", "Choose a person listed in this report.", status: :not_found) unless person

        rows = rows.select { |row| row["person"]["key"] == person_key }
        open_sessions = open_sessions.select { |row| row["person"]["key"] == person_key }
      end

      targets = rows.filter_map { |row| row["target_key"] }.uniq.to_h { |key| [ key, @targets.fetch(key) ] }
      {
        "company" => { "name" => @company.name, "demo" => @company.demo? },
        "period" => self.class.serialize_period(@period),
        "person" => person,
        "statuses" => STATUSES.map { |key| { "key" => key, "label" => STATUS_LABELS.fetch(key) } },
        "sources" => SOURCES.map { |key| { "key" => key, "label" => SOURCE_LABELS.fetch(key) } },
        "flags" => FLAGS.map { |key| { "key" => key, "label" => FLAG_LABELS.fetch(key), "note" => flag_note(key) } },
        "totals" => totals(rows, open_sessions),
        "readiness" => rows.any? { |row| row["flags"].include?("unresolved") } || open_sessions.any? ? "draft" : "complete",
        "people" => people(rows, open_sessions),
        "daily" => daily(rows),
        "clients" => breakdown(rows) { |row| client_key(row) },
        "categories" => breakdown(rows) { |row| category_key(row) },
        "rows" => rows,
        "open_sessions" => open_sessions,
        "targets" => targets,
        "notes" => notes,
        "fingerprint" => fingerprint(rows, open_sessions),
        "generated_at" => @now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601
      }
    end

    # What saved exports keep, and what staleness compares: the totals, each
    # person's totals and the fingerprint.
    def self.snapshot(payload)
      {
        "totals" => payload.fetch("totals"),
        "people" => payload.fetch("people").map { |row| row.slice("key", "name", "kind", "minutes", "hours", "by_status") },
        "row_count" => payload.fetch("rows").size,
        "open_session_count" => payload.fetch("open_sessions").size,
        "readiness" => payload.fetch("readiness")
      }
    end

    private

    def flag_note(key)
      return CLIENT_LESS_NOTE if key == "client_less" && !Timekeeping::PracticeChoices.practice_company?(@company)

      FLAG_NOTES.fetch(key)
    end

    def build!
      return if @rows

      @setting = WorkLines.settings_for(@company)
      @with_tasks = WorkLines.categories_with_active_tasks(@company)
      @rows = []
      @open_sessions = []
      @targets = {}
      @people = {}
      @boundary_sessions = []
      if @scope.group_ids.any?
        add_shift_rows
        add_day_log_rows
      end
      add_time_only_rows if @scope.include_time_only
      raise too_large if @rows.size > ROW_LIMIT

      flag_overlaps!
      @rows.each { |row| finish_flags!(row) }
      @rows.sort_by! do |row|
        [ row["work_date"], row["person"]["name"].downcase, row["person"]["key"], SOURCES.index(row["source"]), row["clocked_in_at"].to_s,
          row["work_log_id"].to_i, row["key"] ]
      end
      @open_sessions.sort_by! { |row| [ row["work_date"], row["person"]["name"].downcase, row["key"] ] }
    end

    def too_large
      Error.new("report_too_large", "This period has more than #{ROW_LIMIT} entries. Choose a shorter date range.")
    end

    # The shift's review group in the report scope: the one recorded at
    # clock-in, else the assignment in effect when it began, as shift review
    # resolves it. Also selected as report_group_id, for export coverage.
    SHIFT_GROUP_SQL = "(CASE WHEN wcr.id IS NOT NULL THEN wcr.review_group_id ELSE hist_wa.review_group_id END)"

    def group_scoped_shifts(base)
      base
        .joins("LEFT JOIN timekeeping_work_choice_records wcr ON wcr.shift_id = timekeeping_shifts.id AND wcr.company_id = timekeeping_shifts.company_id")
        .joins(
          "LEFT JOIN LATERAL (SELECT wa.review_group_id FROM timekeeping_worker_assignments wa " \
          "WHERE wa.company_id = timekeeping_shifts.company_id AND wa.clock_subject_id = timekeeping_shifts.clock_subject_id " \
          "AND wa.assigned_at <= timekeeping_shifts.clocked_in_at " \
          "AND (wa.superseded_at IS NULL OR wa.superseded_at > timekeeping_shifts.clocked_in_at) " \
          "ORDER BY wa.version DESC, wa.assigned_at DESC, wa.id DESC LIMIT 1) hist_wa ON TRUE"
        )
        .where("#{SHIFT_GROUP_SQL} IN (?)", @scope.group_ids)
        .select("timekeeping_shifts.*", "#{SHIFT_GROUP_SQL} AS report_group_id")
    end

    # Sessions recorded in the period or corrected into it, in the scope's
    # review groups.
    def scoped_shifts
      corrected = TimekeepingShiftCorrection.where(company_id: @company.id, corrected_clock_in_work_date: @range).select(:shift_id)
      base = TimekeepingShift.not_withdrawn.where(company_id: @company.id)
      shifts = group_scoped_shifts(base.where(clock_in_work_date: @range).or(base.where(id: corrected)))
        .preload(:corrections, :review_decisions, clock_subject: :employee, work_attribution: %i[client_choice category_choice task_choice])
        .order(:clocked_in_at, :id).limit(ROW_LIMIT + 1).to_a
      raise too_large if shifts.size > ROW_LIMIT

      shifts
    end

    # Completed sessions that began the day before the period and run past
    # its start (an overnight shift), by their effective times. Read only to
    # find overlaps with the period's first day; their minutes belong to the
    # period they were worked in and are never counted here.
    def load_boundary_sessions(loaded_ids)
      candidates = group_scoped_shifts(
        TimekeepingShift.where(company_id: @company.id, status: "completed", clock_in_work_date: @range.first - 1).where.not(id: loaded_ids)
      ).preload(:corrections, clock_subject: :employee).order(:clocked_in_at, :id).limit(ROW_LIMIT).to_a
      period_start = @range.first.in_time_zone(PayrollBusinessClock::TIME_ZONE)
      candidates.filter_map do |shift|
        employee = shift.clock_subject&.employee
        next unless employee

        session = WorkLines.effective_session(shift, now: @now)
        next unless session[:clocked_out_at] && session[:clocked_in_at] < period_start && session[:clocked_out_at] > period_start

        { id: "boundary:#{shift.id}", person_key: "employee:#{employee.id}", in: session[:clocked_in_at], out: session[:clocked_out_at], rows: [] }
      end
    end

    # Day logs in the period whose worker's review group for that day (the
    # assignment at the end of the work date, else the current one) is in
    # scope, as work-detail review resolves it.
    def scoped_day_logs
      zone = ActiveRecord::Base.connection.quote(PayrollBusinessClock::TIME_ZONE)
      day_end = "(((timekeeping_work_logs.work_date + 1)::timestamp AT TIME ZONE #{zone}) AT TIME ZONE 'UTC')"
      logs = TimekeepingWorkLog.where(company_id: @company.id, kind: "day_log", work_date: @range)
        .joins(
          "LEFT JOIN LATERAL (SELECT wa.review_group_id FROM timekeeping_worker_assignments wa " \
          "WHERE wa.company_id = timekeeping_work_logs.company_id AND wa.clock_subject_id = timekeeping_work_logs.clock_subject_id " \
          "AND wa.assigned_at < #{day_end} AND (wa.superseded_at IS NULL OR wa.superseded_at >= #{day_end}) " \
          "ORDER BY wa.version DESC, wa.assigned_at DESC, wa.id DESC LIMIT 1) hist_wa ON TRUE"
        )
        .joins(
          "LEFT JOIN LATERAL (SELECT wa.review_group_id FROM timekeeping_worker_assignments wa " \
          "WHERE wa.company_id = timekeeping_work_logs.company_id AND wa.clock_subject_id = timekeeping_work_logs.clock_subject_id " \
          "AND wa.superseded_at IS NULL ORDER BY wa.version DESC, wa.assigned_at DESC, wa.id DESC LIMIT 1) cur_wa ON TRUE"
        )
        .where("COALESCE(hist_wa.review_group_id, cur_wa.review_group_id) IN (?)", @scope.group_ids)
        .select("timekeeping_work_logs.*", "COALESCE(hist_wa.review_group_id, cur_wa.review_group_id) AS report_group_id")
        .preload(:employee).order(:work_date, :id).limit(ROW_LIMIT + 1).to_a
      raise too_large if logs.size > ROW_LIMIT

      logs
    end

    # The revision in force for each log, with its lines, in one query.
    def current_revisions(log_ids)
      return {} if log_ids.empty?

      TimekeepingWorkLogRevision.where(company_id: @company.id, work_log_id: log_ids)
        .joins("JOIN timekeeping_work_logs wl ON wl.id = timekeeping_work_log_revisions.work_log_id " \
               "AND wl.company_id = timekeeping_work_log_revisions.company_id " \
               "AND wl.current_revision_number = timekeeping_work_log_revisions.revision_number")
        .preload(lines: %i[client_choice category_choice task_choice]).to_a.index_by(&:work_log_id)
    end

    def add_shift_rows
      shifts = scoped_shifts
      logs = TimekeepingWorkLog.where(company_id: @company.id, shift_id: shifts.map(&:id)).to_a.index_by(&:shift_id)
      revisions = current_revisions(logs.values.map(&:id))
      load_decision_currency(shifts)
      @boundary_sessions = load_boundary_sessions(shifts.map(&:id))
      short_lunches = short_lunches_by_shift_id(shifts)

      shifts.each do |shift|
        employee = shift.clock_subject&.employee
        next unless employee

        person = employee_person(employee)
        unless shift.completed?
          next unless @range.cover?(shift.clock_in_work_date)

          @open_sessions << {
            "key" => "shift:#{shift.id}", "person" => person, "work_date" => shift.clock_in_work_date.iso8601, "shift_id" => shift.id.to_s,
            "clocked_in_at" => shift.clocked_in_at.in_time_zone(shift.timezone).iso8601, "status" => shift.status,
            "reasons" => [ "open_session" ]
          }
          next
        end

        session = WorkLines.effective_session(shift, now: @now)
        next unless @range.cover?(session[:work_date]) && session[:minutes].positive?

        status = shift_status(shift)
        log = logs[shift.id]
        target_key = "shift:#{shift.id}"
        base = {
          "person" => person, "work_date" => session[:work_date].iso8601, "source" => "clock", "status" => status, "target_key" => target_key,
          "shift_id" => shift.id.to_s, "work_log_id" => log&.id&.to_s, "entry_source" => shift.entry_source,
          "clocked_in_at" => session[:clocked_in_at].in_time_zone(session[:timezone]).iso8601,
          "clocked_out_at" => session[:clocked_out_at]&.in_time_zone(session[:timezone])&.iso8601,
          "reasons" => status_reasons(status)
        }
        lines = log ? revisions[log.id]&.lines.to_a : []
        serialized = if log
          lines.each { |line| @rows << line_row(base, line, "#{target_key}:#{line.position}") }
          lines.map { |line| WorkLines.serialize_line(line, setting: @setting, categories_with_tasks: @with_tasks) }
        else
          implicit = implicit_line(shift.work_attribution, session)
          @rows << base.merge(
            "key" => "#{target_key}:1", "minutes" => session[:minutes], "client" => implicit["client"], "category" => implicit["category"],
            "task" => implicit["task"], "period_type" => nil, "period_start" => nil, "description" => nil, "adjustment" => false,
            "missing" => implicit["missing"]
          )
          [ implicit ]
        end
        remainder = log ? session[:minutes] - lines.sum(&:minutes) : 0
        if remainder.nonzero?
          @rows << base.merge(
            "key" => "#{target_key}:adjustment", "minutes" => remainder, "client" => nil,
            "category" => { "id" => nil, "name" => ADJUSTMENT_CATEGORY, "status" => nil }, "task" => nil, "period_type" => nil,
            "period_start" => nil, "description" => nil, "adjustment" => true, "missing" => [],
            "reasons" => base["reasons"] + [ "split_total_changed" ]
          )
        end
        @targets[target_key] = {
          "key" => target_key, "kind" => "shift", "shift_id" => shift.id.to_s, "work_log_id" => log&.id&.to_s,
          "work_date" => session[:work_date].iso8601, "person" => person, "entry_source" => shift.entry_source,
          "review_group_id" => shift[:report_group_id],
          "worked_minutes" => session[:minutes], "total_minutes" => session[:minutes], "version" => log&.version || 0,
          "review_status" => log&.review_status, "lines" => serialized,
          "short_lunches" => short_lunches.fetch(shift.id, [])
        }
      end
    end

    # The manager's short-lunch note (ShortLunch) for completed sessions. It
    # rides on the targets only: rows, totals, the fingerprint, saved export
    # snapshots and the CSV and PDF never read it.
    def short_lunches_by_shift_id(shifts)
      ids = shifts.select(&:completed?).map(&:id)
      return {} if ids.empty?

      ShortLunch.by_shift_id(
        TimekeepingShift.where(company_id: @company.id, id: ids).includes(:breaks, :corrections, :shift_exceptions).to_a
      )
    end

    def add_day_log_rows
      logs = scoped_day_logs
      revisions = current_revisions(logs.map(&:id))
      logs.each do |log|
        person = employee_person(log.employee)
        status = log.review_status == "approved" ? "approved" : "pending"
        target_key = "day_log:#{log.id}"
        base = {
          "person" => person, "work_date" => log.work_date.iso8601, "source" => "day_log", "status" => status, "target_key" => target_key,
          "shift_id" => nil, "work_log_id" => log.id.to_s, "entry_source" => "day_log", "clocked_in_at" => nil, "clocked_out_at" => nil,
          "reasons" => status == "pending" ? [ "day_log_pending" ] : []
        }
        lines = revisions[log.id]&.lines.to_a || []
        lines.each { |line| @rows << line_row(base, line, "#{target_key}:#{line.position}") }
        @targets[target_key] = {
          "key" => target_key, "kind" => "day_log", "shift_id" => nil, "work_log_id" => log.id.to_s, "work_date" => log.work_date.iso8601,
          "review_group_id" => log[:report_group_id],
          "person" => person, "entry_source" => "day_log", "worked_minutes" => nil, "total_minutes" => log.total_minutes,
          "version" => log.version, "review_status" => log.review_status,
          "lines" => lines.map { |line| WorkLines.serialize_line(line, setting: @setting, categories_with_tasks: @with_tasks) }
        }
      end
    end

    # Costing time from authorized contributors, on any grant, active or
    # since revoked: it was authorized when submitted. It has no client,
    # category or task by design, so those flags don't apply to it.
    def add_time_only_rows
      entries = TimekeepingTimeOnlyEntry.where(company_id: @company.id, work_date: @range).preload(:user).order(:work_date, :id)
        .limit(ROW_LIMIT + 1).to_a
      raise too_large if entries.size > ROW_LIMIT

      entries.each do |entry|
        user = entry.user
        key = "contributor:#{user.id}"
        person = @people[key] ||= { "key" => key, "name" => user.name.presence || user.email.to_s, "kind" => "time_only" }
        @rows << {
          "key" => "time_only:#{entry.id}", "person" => person, "work_date" => entry.work_date.iso8601, "source" => "time_only",
          "status" => "submitted", "target_key" => nil, "shift_id" => nil, "work_log_id" => nil, "entry_source" => "time_only",
          "clocked_in_at" => nil, "clocked_out_at" => nil, "minutes" => entry.minutes, "client" => nil, "category" => nil, "task" => nil,
          "period_type" => nil, "period_start" => nil, "description" => entry.description, "adjustment" => false, "missing" => [],
          "reasons" => []
        }
      end
    end

    def employee_person(employee)
      key = "employee:#{employee.id}"
      @people[key] ||= { "key" => key, "name" => [ employee.first_name, employee.last_name ].compact_blank.join(" "), "kind" => "employee" }
    end

    def status_reasons(status)
      case status
      when "pending" then [ "pending_review" ]
      when "needs_correction" then [ "needs_correction" ]
      else []
      end
    end

    def line_row(base, line, key)
      serialized = WorkLines.serialize_line(line, setting: @setting, categories_with_tasks: @with_tasks)
      base.merge(serialized.slice("client", "category", "task", "period_type", "period_start", "description", "missing"))
        .merge("key" => key, "minutes" => line.minutes, "adjustment" => false)
    end

    def implicit_line(attribution, session)
      missing = WorkLines.missing_details(
        client_id: attribution&.client_choice_id, category_id: attribution&.category_choice_id,
        category_source_id: attribution&.category_source_id, task_id: attribution&.task_choice_id,
        work_date: session[:work_date], setting: @setting, categories_with_tasks: @with_tasks
      )
      {
        "position" => 1, "minutes" => session[:minutes], "implicit" => true,
        "client" => attribution && { "id" => attribution.client_choice_id.to_s, "name" => attribution.client_name_snapshot,
                                     "status" => attribution.client_choice&.status, "internal" => attribution.internal_client },
        "category" => attribution&.category_choice_id && { "id" => attribution.category_choice_id.to_s, "name" => attribution.category_name_snapshot,
                                                           "status" => attribution.category_choice&.status },
        "task" => attribution&.task_choice_id && { "id" => attribution.task_choice_id.to_s, "name" => attribution.task_name_snapshot,
                                                   "status" => attribution.task_choice&.status },
        "period_type" => nil, "period_start" => nil, "description" => nil, "missing" => missing
      }
    end

    # The latest decision counts only while it still covers the latest
    # correction and the material evidence it was made on, as in shift review
    # and the worker's work summary. Anything else waits for review.
    def shift_status(shift)
      decision = decision_for_evidence_check(shift)
      return "pending" unless decision
      return decision.review_status if decision.metadata&.dig("material_evidence_fingerprint").blank?

      @decision_current[shift.id] ? decision.review_status : "pending"
    end

    # The shift's latest decision when it covers the latest correction (nil
    # when there is none, or a correction came after it).
    def decision_for_evidence_check(shift)
      correction = shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
      decision = shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }
      return nil unless decision
      return nil unless decision.target_source_revision == (correction&.revision_number || 0) &&
        decision.shift_correction_id == correction&.id

      decision
    end

    # Whether each evidence-bearing decision still covers its shift's
    # material evidence, for all of the report's shifts at once.
    def load_decision_currency(shifts)
      decided = shifts.select do |shift|
        shift.completed? && decision_for_evidence_check(shift)&.metadata&.dig("material_evidence_fingerprint").present?
      end
      ActiveRecord::Associations::Preloader.new(
        records: decided, associations: [ :breaks, :punches, :recovery_events, { shift_exceptions: :actor_user }, :work_choice_record ]
      ).call
      @decision_current = shift_review.decision_currency_for_shifts(company: @company, shifts: decided, now: @now)
    end

    def shift_review
      @shift_review ||= Timekeeping::ShiftReview.new
    end

    # Overlap, per person across the whole period (an overnight session
    # overlaps the next day's too): clock sessions whose (corrected) times
    # overlap, where touching ends (12:00 and 12:00) don't. Sessions running
    # past midnight into the period's first day count too, from the day
    # before. A Log my day on a Guam date any clock session touches, or
    # another Log my day that date (duration-only time that may repeat it),
    # and more than 24 hours in one work date.
    def flag_overlaps!
      sessions_by_person = clock_sessions_by_person
      sessions_by_person.each_value do |sessions|
        sessions.sort_by! { |session| [ session[:in], session[:id].to_s ] }
        sessions.each_with_index do |first, index|
          sessions[(index + 1)..].each do |other|
            break if other[:in] >= first[:out]

            [ first, other ].each { |session| session[:rows].each { |row| overlap!(row, "clock_overlap") } }
          end
        end
      end

      day_logs = @rows.select { |row| row["source"] == "day_log" }.group_by { |row| [ row["person"]["key"], row["work_date"] ] }
      sessions_by_person.each do |person_key, sessions|
        sessions.each do |session|
          touched_dates(session).each do |date|
            logs = day_logs[[ person_key, date ]] or next
            (logs + session[:rows]).each { |row| overlap!(row, "day_log_and_clock") }
          end
        end
      end

      @rows.group_by { |row| [ row["person"]["key"], row["work_date"] ] }.each_value do |day_rows|
        logs = day_rows.select { |row| row["source"] == "day_log" }
        logs.each { |row| overlap!(row, "repeated_day_log") } if logs.map { |row| row["work_log_id"] }.uniq.size > 1
        day_rows.each { |row| overlap!(row, "over_24_hours") } if day_rows.sum { |row| row["minutes"] } > 1440
      end
    end

    # Closed sessions by person, each with the report rows it produced (none
    # for a session from before the period).
    def clock_sessions_by_person
      sessions = Hash.new { |hash, key| hash[key] = [] }
      @rows.select { |row| row["source"] == "clock" && row["clocked_out_at"] }.group_by { |row| row["shift_id"] }.each do |shift_id, rows|
        sessions[rows.first["person"]["key"]] << {
          id: shift_id, in: Time.iso8601(rows.first["clocked_in_at"]), out: Time.iso8601(rows.first["clocked_out_at"]), rows: rows
        }
      end
      @boundary_sessions.each { |session| sessions[session[:person_key]] << session.except(:person_key) }
      sessions
    end

    # The Guam dates (ISO) a session's time touches; ending exactly at
    # midnight doesn't touch the next date.
    def touched_dates(session)
      first = PayrollBusinessClock.date_for(session[:in])
      last = PayrollBusinessClock.date_for(session[:out] - 0.000001)
      (first..[ last, first ].max).map(&:iso8601)
    end

    def overlap!(row, reason)
      row["overlap_reasons"] = ((row["overlap_reasons"] || []) + [ reason ]).uniq
    end

    def finish_flags!(row)
      reasons = row["reasons"].dup
      reasons << "missing_details" if row["missing"].any?
      row["reasons"] = reasons.uniq
      row["overlap_reasons"] ||= []
      flags = []
      if row["source"] != "time_only" && !row["adjustment"]
        flags << "uncategorized" if row["category"].nil?
        flags << "client_less" if row["client"].nil?
      end
      flags << "overlapping" if row["overlap_reasons"].any?
      flags << "unresolved" if row["reasons"].any?
      row["flags"] = flags
      row["hours"] = self.class.hours(row["minutes"])
    end

    def sums(rows)
      total = rows.sum { |row| row["minutes"] }
      {
        "minutes" => total,
        "hours" => self.class.hours(total),
        "by_status" => STATUSES.index_with do |key|
          value = rows.select { |row| row["status"] == key }.sum { |row| row["minutes"] }
          { "minutes" => value, "hours" => self.class.hours(value) }
        end
      }
    end

    def flag_counts(rows, open_sessions)
      FLAGS.index_with do |flag|
        flagged = rows.select { |row| row["flags"].include?(flag) }
        count = flagged.size + (flag == "unresolved" ? open_sessions.size : 0)
        minutes = flagged.sum { |row| row["minutes"] }
        { "count" => count, "minutes" => minutes, "hours" => self.class.hours(minutes) }
      end
    end

    def totals(rows, open_sessions)
      sums(rows).merge(
        "by_source" => SOURCES.index_with do |key|
          value = rows.select { |row| row["source"] == key }.sum { |row| row["minutes"] }
          { "minutes" => value, "hours" => self.class.hours(value) }
        end,
        "by_flag" => flag_counts(rows, open_sessions),
        "people_count" => (rows + open_sessions).map { |row| row["person"]["key"] }.uniq.size,
        "row_count" => rows.size,
        "open_session_count" => open_sessions.size
      )
    end

    def people(rows, open_sessions)
      by_person = rows.group_by { |row| row["person"]["key"] }
      open_by_person = open_sessions.group_by { |row| row["person"]["key"] }
      keys = (by_person.keys + open_by_person.keys).uniq
      keys.map do |key|
        person_rows = by_person[key] || []
        person = (person_rows.first || open_by_person[key].first)["person"]
        person.merge(sums(person_rows)).merge(
          "by_flag" => flag_counts(person_rows, open_by_person[key] || []),
          "days" => person_rows.map { |row| row["work_date"] }.uniq.size,
          "clients" => breakdown(person_rows) { |row| client_key(row) },
          "categories" => breakdown(person_rows) { |row| category_key(row) }
        )
      end.sort_by { |row| [ row["kind"] == "time_only" ? 1 : 0, row["name"].downcase, row["key"] ] }
    end

    def daily(rows)
      rows.group_by { |row| row["work_date"] }.sort.map do |date, day_rows|
        sums(day_rows).merge(
          "date" => date,
          "flagged_count" => day_rows.count { |row| row["flags"].any? },
          "people" => day_rows.group_by { |row| row["person"]["key"] }.map do |_, person_rows|
            person_rows.first["person"].merge(sums(person_rows)).merge(
              "flags" => FLAGS.select { |flag| person_rows.any? { |row| row["flags"].include?(flag) } }
            )
          end.sort_by { |row| [ row["name"].downcase, row["key"] ] }
        )
      end
    end

    # Rows grouped by the key the block returns ([name, sort rank]), largest first.
    def breakdown(rows)
      rows.group_by { |row| yield(row) }.map do |(name, rank), group|
        { "name" => name, "unassigned" => rank == 2, "internal" => rank == 1 }.merge(sums(group))
      end.sort_by { |row| [ -row["minutes"], row["name"].downcase ] }
    end

    def client_key(row)
      return [ "Time for costing", 2 ] if row["source"] == "time_only"
      return [ UNASSIGNED_CLIENT, 2 ] unless row["client"]

      [ row["client"]["name"], row["client"]["internal"] ? 1 : 0 ]
    end

    def category_key(row)
      return [ "Time for costing", 2 ] if row["source"] == "time_only"
      return [ NO_CATEGORY, 2 ] unless row["category"]

      [ row["category"]["name"], row["adjustment"] ? 2 : 0 ]
    end

    # The time and review state behind the report: each row's minutes, status,
    # session times, description and allocation, and the open sessions. Flags follow from the rules in
    # force, so a rule change alone doesn't make a saved export stale.
    def fingerprint(rows, open_sessions)
      canonical = rows.map do |row|
        [ row["key"], row["person"]["key"], row["work_date"], row["minutes"], row["status"], row["source"],
          row.dig("client", "id"), row.dig("category", "id"), row.dig("task", "id"), row["period_type"], row["period_start"],
          row["clocked_in_at"], row["clocked_out_at"], row["description"] ]
      end.sort_by(&:first)
      Digest::SHA256.hexdigest(JSON.generate("rows" => canonical, "open" => open_sessions.map { |row| row["key"] }.sort))
    end

    def notes
      [
        "Totals include clock sessions, Log my day and time for costing in this period, by review status. Only approved time has been reviewed.",
        "Time for costing is not paid time and has no client, category or task.",
        "Open clock sessions are listed but not counted until they close.",
        "Flags mark time to check. They never change the recorded time."
      ]
    end
  end
end
