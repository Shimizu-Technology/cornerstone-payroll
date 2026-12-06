# frozen_string_literal: true

module Timekeeping
  # Reviewer views of the team: Who's Working right now and Team Activity for
  # a board week. Access matches the shift review queue exactly
  # (ShiftReview.can_review_company? plus at least one assigned review group),
  # and every worker, shift and refused clock-in shown is filtered through the
  # same review-group resolution the queue uses, so a reviewer never sees a
  # worker outside their groups or another company.
  class TeamActivity
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    WINDOW_REFUSAL_CODES = %w[clock_in_too_early scheduled_shift_ended].freeze
    REFUSALS_LIMIT = 50

    Error = Timekeeping::ShiftReview::Error
    ForbiddenError = Timekeeping::ShiftReview::ForbiddenError
    ValidationError = Timekeeping::ShiftReview::ValidationError

    def whos_working_payload(company:, actor:)
      assigned_group_ids = authorize_reader!(company: company, actor: actor, action_name: "whos_working")
      now = Time.current.floor(6)
      today = PayrollBusinessClock.date_for(now)

      active_shifts = TimekeepingShift.active.where(company_id: company.id)
        .includes(:breaks, :attendance, :work_choice_record, clock_subject: :employee)
        .order(:clocked_in_at, :id)
        .to_a
      active_shifts = visible_shifts(company, active_shifts, assigned_group_ids)

      visible_subject_ids = current_group_subject_ids(company, assigned_group_ids)
      todays_scheduled = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: visible_subject_ids, work_date: today)
        .includes(:employee)
        .ordered
        .to_a
      matched_ids = TimekeepingShiftAttendance.where(company_id: company.id, scheduled_shift_id: todays_scheduled.map(&:id))
        .distinct.pluck(:scheduled_shift_id).to_set
      working_subject_ids = active_shifts.map(&:clock_subject_id).to_set

      not_clocked_in = todays_scheduled.reject do |row|
        matched_ids.include?(row.id) || working_subject_ids.include?(row.clock_subject_id)
      end.map do |row|
        state = if row.ends_at <= now
          "missed"
        elsif row.starts_at <= now
          "late"
        else
          "upcoming"
        end
        {
          "employee_id" => row.employee_id,
          "full_name" => row.employee.full_name,
          "state" => state,
          "scheduled_shift" => Timekeeping::Attendance.serialize_scheduled_shift(row)
        }
      end

      working = active_shifts.map { |shift| serialize_active_shift(shift, now) }
      {
        "company_id" => company.id,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "as_of" => now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
        "work_date" => today.iso8601,
        "working" => working,
        "scheduled_not_clocked_in" => not_clocked_in,
        "summary" => {
          "working_count" => working.count { |row| row["status"] == "working" },
          "on_break_count" => working.count { |row| row["status"] == "on_break" },
          "late_count" => not_clocked_in.count { |row| row["state"] == "late" },
          "missed_count" => not_clocked_in.count { |row| row["state"] == "missed" },
          "upcoming_count" => not_clocked_in.count { |row| row["state"] == "upcoming" }
        }
      }
    end

    def activity_payload(company:, actor:, week_start: nil)
      assigned_group_ids = authorize_reader!(company: company, actor: actor, action_name: "activity")
      now = Time.current.floor(6)
      week = resolve_week(company, week_start)
      first_day = week.first
      last_day = week.last

      shifts = TimekeepingShift.where(company_id: company.id, clock_in_work_date: first_day..last_day)
        .includes(:breaks, :attendance, :work_choice_record, :corrections, clock_subject: :employee)
        .order(:clocked_in_at, :id)
        .to_a
      shifts = visible_shifts(company, shifts, assigned_group_ids)

      current_subject_ids = current_group_subject_ids(company, assigned_group_ids)
      scheduled = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: current_subject_ids, work_date: first_day..last_day)
        .includes(:employee)
        .to_a

      rows = {}
      add_worker = lambda do |employee|
        rows[employee.id] ||= {
          "employee_id" => employee.id,
          "full_name" => employee.full_name,
          "scheduled_seconds" => 0,
          "scheduled_count" => 0,
          "worked_seconds" => 0,
          "shift_count" => 0,
          "early_count" => 0,
          "on_time_count" => 0,
          "late_count" => 0,
          "unscheduled_count" => 0,
          "review_flag_count" => 0,
          "currently" => "off"
        }
      end

      scheduled.each do |row|
        entry = add_worker.call(row.employee)
        entry["scheduled_seconds"] += row.duration_seconds
        entry["scheduled_count"] += 1
      end

      shifts.each do |shift|
        employee = shift.clock_subject.employee
        next unless employee

        entry = add_worker.call(employee)
        effective = Timekeeping::ShiftReview.effective_shift_proxy_for(shift)
        entry["worked_seconds"] += Timekeeping::PolicyEvaluator.effective_worked_seconds(effective, now: now, breaks: shift.breaks.to_a)
        entry["shift_count"] += 1
        if (attendance = shift.attendance)
          entry["#{attendance.attendance_status}_count"] += 1
          entry["review_flag_count"] += 1 if attendance.unscheduled_review_required
        end
        entry["currently"] = shift.status if shift.active?
      end

      refusals = visible_refusals(company, assigned_group_ids, first_day, last_day)

      {
        "company_id" => company.id,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "week_start" => first_day.iso8601,
        "week_end" => last_day.iso8601,
        "previous_week_start" => (first_day - 7).iso8601,
        "next_week_start" => (first_day + 7).iso8601,
        "workers" => rows.values.sort_by { |row| [ row["full_name"].to_s.downcase, row["employee_id"] ] },
        "refused_clock_ins" => refusals,
        "summary" => {
          "worker_count" => rows.size,
          "scheduled_seconds" => rows.values.sum { |row| row["scheduled_seconds"] },
          "worked_seconds" => rows.values.sum { |row| row["worked_seconds"] },
          "late_count" => rows.values.sum { |row| row["late_count"] },
          "review_flag_count" => rows.values.sum { |row| row["review_flag_count"] },
          "refused_clock_in_count" => refusals.length
        }
      }
    end

    private

    def authorize_reader!(company:, actor:, action_name:)
      raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)

      unless Timekeeping::ShiftReview.can_review_company?(
        user: actor, company: company, request_method: "GET", action_name: action_name,
        controller_path: "api/v1/admin/timekeeping_team_views"
      )
        raise ForbiddenError.new("review_unauthorized", "You are not authorized to view team timekeeping activity for this company.")
      end

      group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
      if group_ids.empty?
        raise ForbiddenError.new("reviewer_scope_required", "You are not assigned to any timekeeping review group for this company.")
      end

      group_ids
    end

    def visible_shifts(company, shifts, assigned_group_ids)
      return [] if shifts.empty?

      history = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: shifts.map(&:clock_subject_id).uniq)
        .to_a.group_by(&:clock_subject_id)
      shifts.select do |shift|
        Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
          shift: shift,
          assigned_group_ids: assigned_group_ids,
          historical_assignments_by_subject: history
        )
      end
    end

    # Scheduled shifts have no clock record yet, so they follow the worker's
    # current assignment group.
    def current_group_subject_ids(company, assigned_group_ids)
      TimekeepingWorkerAssignment.active
        .where(company_id: company.id, review_group_id: assigned_group_ids)
        .pluck(:clock_subject_id)
    end

    def visible_refusals(company, assigned_group_ids, first_day, last_day)
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      from = zone.local(first_day.year, first_day.month, first_day.day)
      to = zone.local(last_day.year, last_day.month, last_day.day) + 1.day
      subject_ids = current_group_subject_ids(company, assigned_group_ids)
      return [] if subject_ids.empty?

      actions = TimekeepingClockAction.where(company_id: company.id, clock_subject_id: subject_ids, action_type: "clock_in", outcome_kind: "rejected")
        .where("outcome_payload ->> 'code' IN (?)", WINDOW_REFUSAL_CODES)
        .where(created_at: from...to)
        .includes(clock_subject: :employee)
        .order(created_at: :desc, id: :desc)
        .limit(REFUSALS_LIMIT)
        .to_a
      recorded = TimekeepingRecoveryEvent.where(company_id: company.id, clock_subject_id: subject_ids)
        .where("changes_summary ->> 'refused_clock_action_id' IN (?)", actions.map { |a| a.id.to_s }.presence || [ "" ])
        .pluck(Arel.sql("changes_summary ->> 'refused_clock_action_id'"))
        .to_set

      actions.map do |action|
        {
          "clock_action_id" => action.id.to_s,
          "employee_id" => action.clock_subject.employee_id,
          "full_name" => action.clock_subject.employee&.full_name,
          "attempted_at" => action.created_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
          "code" => action.outcome_payload["code"],
          "message" => action.outcome_payload["error"],
          "scheduled_shift" => action.outcome_payload["scheduled_shift"],
          "work_recorded" => recorded.include?(action.id.to_s)
        }
      end
    end

    def resolve_week(company, raw)
      date = if raw.blank?
        PayrollBusinessClock.today
      else
        text = raw.to_s.strip
        raise ValidationError.new("invalid_week_start", "Week start must be a date (YYYY-MM-DD).") unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        begin
          Date.iso8601(text)
        rescue Date::Error
          raise ValidationError.new("invalid_week_start", "Week start must be a date (YYYY-MM-DD).")
        end
      end
      start_weekday = CompanyWorkweek.for_date(company.id, date)&.starts_on_weekday || 0
      week_start = date - ((date.wday - start_weekday) % 7)
      (0..6).map { |offset| week_start + offset }
    end

    def serialize_active_shift(shift, now)
      active_break = shift.breaks.find(&:active?)
      employee = shift.clock_subject.employee
      worked = Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: shift.breaks.to_a)
      {
        "employee_id" => employee&.id,
        "full_name" => employee&.full_name,
        "shift_id" => shift.id.to_s,
        "status" => shift.status,
        "clocked_in_at" => shift.clocked_in_at.in_time_zone(shift.timezone).iso8601,
        "worked_seconds_so_far" => worked,
        "on_break_since" => active_break&.started_at&.in_time_zone(shift.timezone)&.iso8601,
        "break_type" => active_break&.break_type,
        "work_category_name" => shift.work_choice_record&.work_category_name_snapshot,
        "site_name" => shift.work_choice_record&.site_name_snapshot,
        "attendance" => Timekeeping::Attendance.shift_payload(shift.attendance)
      }
    end
  end
end
