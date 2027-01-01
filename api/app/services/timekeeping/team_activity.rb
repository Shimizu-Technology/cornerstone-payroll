# frozen_string_literal: true

module Timekeeping
  # Reviewer views of the team: Who's Working right now and Team Activity for
  # a board week. Access matches the shift review queue exactly
  # (ShiftReview.can_review_company? plus at least one assigned review group),
  # and every worker, shift and refused clock-in shown is filtered through the
  # same review-group resolution the queue uses, so a reviewer never sees a
  # worker outside their groups or another company.
  #
  # One exception, on the live board only: a firm owner or admin
  # (whole_team_viewer?) also sees who outside their groups is clocked in now.
  # Those rows carry "view_only" and just VIEW_ONLY_FIELDS, and nothing can be
  # done from them: every write and Team Activity still ask for the review
  # group. Schedules, and who is late or not in, stay with the review groups.
  class TeamActivity
    include ManagementAudience

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    WINDOW_REFUSAL_CODES = %w[clock_in_too_early scheduled_shift_ended].freeze
    # p3.02's required-schedule refusal, listed only where clock rules are available.
    CLOCK_RULE_REFUSAL_CODES = %w[schedule_required].freeze

    REFUSALS_LIMIT = 50

    # All a view-only row says about someone clocked in: who, since when, on
    # what, and working or on a break. The kind of break, its name and its
    # times are left out (a company can name a break anything, such as a health
    # check), and so are the site, the attendance evidence and the stale flag,
    # which can come from their schedule. Add a field here only on purpose.
    #
    # A shift open past StuckShifts::THRESHOLD adds the forgotten clock-out flag
    # (it comes from the clock-in time already on the row, never the schedule)
    # and the names of who can fix it, so the viewer knows who to ask.
    VIEW_ONLY_FIELDS = %w[
      employee_id full_name shift_id status clocked_in_at elapsed_seconds work_category_name
    ].freeze
    OVERDUE_REASON = "overdue_auto_close"
    REVIEWERS_TO_ASK = 3

    Error = Timekeeping::ShiftReview::Error
    ForbiddenError = Timekeeping::ShiftReview::ForbiddenError
    ValidationError = Timekeeping::ShiftReview::ValidationError

    # The refused clock-ins a reviewer sees and may record work against.
    def self.refusal_codes(company)
      Timekeeping::ClockRules.available?(company) ? WINDOW_REFUSAL_CODES + CLOCK_RULE_REFUSAL_CODES : WINDOW_REFUSAL_CODES
    end

    # A firm owner or admin looking at a company they already passed
    # ShiftReview.can_review_company? for. Never in a support session.
    def self.whole_team_viewer?(actor)
      actor.is_a?(User) && !Current.impersonated_session? &&
        StaffRolePolicy.allowed?(actor, :view_whole_team_clocked_in)
    end

    def whos_working_payload(company:, actor:)
      whole_team = @audience == :staff && self.class.whole_team_viewer?(actor)
      assigned_group_ids = authorize_reader!(company: company, actor: actor, action_name: "whos_working", group_required: !whole_team)
      whos_working_for_groups(company: company, assigned_group_ids: assigned_group_ids, whole_team: whole_team, actor: actor)
    end

    # Live, uncached Who's Working board for a caller's already-authorized
    # review groups. Shared by staff Team Activity, Today attention, and the
    # company-scoped time supervisor workspace (#881). `whole_team` adds
    # everyone clocked in outside those groups as view-only rows; the caller
    # decides it with whole_team_viewer?. `actor` marks their own shift, which
    # nobody can clock out for themselves here.
    def whos_working_for_groups(company:, assigned_group_ids:, whole_team: false, actor: nil, now: Time.current.floor(6))
      today = PayrollBusinessClock.date_for(now)
      group_ids = Array(assigned_group_ids).uniq

      if group_ids.empty? && !whole_team && !client_manager_company_scope?
        return empty_whos_working_payload(company: company, now: now, today: today, review_groups_assigned: false)
      end

      ActiveRecord::Base.uncached do
        active_shifts = TimekeepingShift.active.where(company_id: company.id)
          .includes(:breaks, :attendance, :work_category_switches,
            work_choice_record: :schedule, clock_subject: :employee)
          .order(:clocked_in_at, :id)
          .to_a
        reviewable_shifts = visible_shifts(company, active_shifts, group_ids)
        reviewable_shift_ids = reviewable_shifts.to_set(&:id)
        active_shifts = reviewable_shifts unless whole_team

        # Yesterday's overnight shifts still running count as today's.
        todays_scheduled = TimekeepingScheduledShift.scheduled
          .where(company_id: company.id, work_date: (today - 1)..today)
          .includes(:employee)
          .ordered
          .to_a
          .select { |row| row.work_date == today || row.ends_at > now }
        todays_scheduled = visible_scheduled(company, todays_scheduled, group_ids)
        covered_ids = covered_scheduled_shift_ids(company, todays_scheduled)
        rules = Timekeeping::ClockRules.for(company)
        policy = Timekeeping::PolicySettings.for(company)

        # A scheduled shift is covered if attendance matched it (including early
        # phone clock-ins) or if any non-undone active or completed clock shift
        # for the worker overlaps its window. An earlier split shift that ended
        # before a later clock-in still shows as missed.
        not_clocked_in = todays_scheduled.reject do |row|
          covered_ids.include?(row.id)
        end.map do |row|
          {
            "employee_id" => row.employee_id,
            "full_name" => row.employee.full_name,
            "state" => scheduled_state(row, now, rules),
            "scheduled_shift" => Timekeeping::Attendance.serialize_scheduled_shift(row, rules)
          }
        end

        # Category switches (p3.02): wherever clock rules are available, the
        # row shows the worker's current category, to staff and client
        # managers alike; elsewhere it shows the clock-in category, as before.
        # Staff and client portal managers (AP-5) get the categories to switch
        # to wherever clock rules are available.
        switches_open = Timekeeping::ClockRules.available?(company)
        categories_by_subject = if switches_open
          assigned_categories_by_subject(company, active_shifts.map(&:clock_subject_id))
        end
        own_employee_ids = actor ? EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set : Set.new
        rows = active_shifts.map do |shift|
          [ shift, serialize_active_shift(shift, now, categories_by_subject, policy: policy, switches_open: switches_open) ]
        end
        ask_names = reviewer_names_by_shift(
          company, rows.filter_map { |shift, row| shift if row["stale_reason"] == OVERDUE_REASON && !reviewable_shift_ids.include?(shift.id) }, actor
        )
        working = rows.map do |shift, row|
          if reviewable_shift_ids.include?(shift.id)
            own_employee_ids.include?(row["employee_id"]) ? row.merge("own_record" => true) : row
          else
            view_only = row.slice(*VIEW_ONLY_FIELDS).merge("view_only" => true)
            next view_only unless ask_names.key?(shift.id)

            view_only.merge("stale" => true, "stale_reason" => OVERDUE_REASON, "ask_names" => ask_names.fetch(shift.id))
          end
        end
        reviews_here = group_ids.any? || client_manager_company_scope?
        # What a reviewer needs to start or end someone's break. It names the
        # company's own breaks, so someone who can only look doesn't get it.
        break_settings = if reviews_here
          {
            **policy.break_configuration(Timekeeping::PolicySettings.break_types_for(company), company: company),
            # The company's long-break limits, so a clock-out for someone still
            # on break can say how that break will be paid (ShiftClosure).
            "long_break_limits" => TimekeepingBreak::BREAK_TYPES.index_with { |type| policy.break_limit_seconds(type) }
          }
        end
        {
          **break_settings.to_h,
          "company_id" => company.id,
          "timezone" => PayrollBusinessClock::TIME_ZONE,
          "as_of" => now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
          "work_date" => today.iso8601,
          "review_groups_assigned" => reviews_here,
          "whole_team" => whole_team,
          "working" => working,
          "scheduled_not_clocked_in" => not_clocked_in,
          "summary" => {
            "total_clocked_in" => working.size,
            "working_count" => working.count { |row| row["status"] == "working" },
            "on_break_count" => working.count { |row| row["status"] == "on_break" },
            "stale_count" => working.count { |row| row["stale"] },
            "starting_count" => not_clocked_in.count { |row| row["state"] == "starting" },
            "late_count" => not_clocked_in.count { |row| row["state"] == "late" },
            "missed_count" => not_clocked_in.count { |row| row["state"] == "missed" },
            "upcoming_count" => not_clocked_in.count { |row| row["state"] == "upcoming" }
          }
        }
      end
    end

    def activity_payload(company:, actor:, week_start: nil)
      assigned_group_ids = authorize_reader!(company: company, actor: actor, action_name: "activity")
      now = Time.current.floor(6)
      week = resolve_week(company, week_start)
      first_day = week.first
      last_day = week.last

      shifts = TimekeepingShift.not_undone
        .where(company_id: company.id)
        .joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT c.corrected_clock_in_work_date " \
          "  FROM timekeeping_shift_corrections c " \
          "  WHERE c.company_id = timekeeping_shifts.company_id " \
          "    AND c.shift_id = timekeeping_shifts.id " \
          "  ORDER BY c.revision_number DESC, c.id DESC " \
          "  LIMIT 1" \
          ") latest_corr ON TRUE"
        )
        .where(
          "COALESCE(latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date) BETWEEN ? AND ?",
          first_day,
          last_day
        )
        .includes(:breaks, :attendance, :work_choice_record, :corrections, :shift_exceptions, clock_subject: :employee)
        .order(:clocked_in_at, :id)
        .to_a
      shifts = visible_shifts(company, shifts, assigned_group_ids)

      scheduled = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, work_date: first_day..last_day)
        .includes(:employee)
        .to_a
      scheduled = visible_scheduled(company, scheduled, assigned_group_ids)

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
          "short_lunches" => [],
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
        # Manager-only note (ShortLunch); it never changes the hours above.
        entry["short_lunches"].concat(
          Timekeeping::ShortLunch.for_shift(effective, breaks: shift.breaks.reject(&:undone?), exceptions: shift.shift_exceptions.to_a)
        )
        entry["shift_count"] += 1
        if (attendance = shift.attendance)
          entry["#{attendance.attendance_status}_count"] += 1
          entry["review_flag_count"] += 1 if attendance.unscheduled_review_required
        end
        entry["currently"] = shift.status if shift.active?
      end

      refusals, refusals_truncated = visible_refusals(company, assigned_group_ids, first_day, last_day)

      {
        **Timekeeping::PolicySettings.for(company).break_configuration(Timekeeping::PolicySettings.break_types_for(company), company: company),
        "company_id" => company.id,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "week_start" => first_day.iso8601,
        "week_end" => last_day.iso8601,
        "previous_week_start" => (first_day - 7).iso8601,
        "next_week_start" => (first_day + 7).iso8601,
        "workers" => rows.values.sort_by { |row| [ row["full_name"].to_s.downcase, row["employee_id"] ] },
        "recordable_workers" => recordable_workers(company, actor, assigned_group_ids),
        "refused_clock_ins" => refusals,
        "summary" => {
          "worker_count" => rows.size,
          "scheduled_seconds" => rows.values.sum { |row| row["scheduled_seconds"] },
          "worked_seconds" => rows.values.sum { |row| row["worked_seconds"] },
          "late_count" => rows.values.sum { |row| row["late_count"] },
          "review_flag_count" => rows.values.sum { |row| row["review_flag_count"] },
          "refused_clock_in_count" => refusals.length,
          "refused_clock_ins_truncated" => refusals_truncated
        }
      }
    end

    private

    def authorize_reader!(company:, actor:, action_name:, group_required: true)
      raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)

      unless Timekeeping::ShiftReview.can_review_company?(
        audience: @audience,
        user: actor, company: company, request_method: "GET", action_name: action_name,
        controller_path: "api/v1/admin/timekeeping_team_views"
      )
        raise ForbiddenError.new("review_unauthorized", "You are not authorized to view team timekeeping activity for this company.")
      end

      group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
      if group_ids.empty? && group_required && !client_manager_company_scope?
        raise ForbiddenError.new("reviewer_scope_required", "You are not assigned to any timekeeping review group for this company.")
      end

      group_ids
    end

    def visible_shifts(company, shifts, assigned_group_ids)
      return shifts if client_manager_company_scope?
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

    # Who can fix each of these clock-outs: the active reviewers of the shift's
    # review group, resolved the way the review queue does, who may still review
    # this company. Never the worker themselves, even when they review that
    # group. An empty list means nobody can fix it yet.
    def reviewer_names_by_shift(company, shifts, actor)
      return {} if shifts.empty?

      history = assignment_history(company, shifts.map(&:clock_subject_id))
      group_by_shift = shifts.to_h do |shift|
        [ shift.id, Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, historical_assignments_by_subject: history) ]
      end
      reviewers = TimekeepingReviewGroupReviewer.active
        .where(company_id: company.id, review_group_id: group_by_shift.values.compact.uniq)
        .where.not(user_id: actor&.id)
        .joins(:user)
        .order("users.name", :id)
        .pluck(:review_group_id, :user_id, "users.name")
      able = Timekeeping::ShiftReview.user_ids_able_to_review(company: company, user_ids: reviewers.map(&:second).uniq)
      reviewers_by_group = reviewers.select { |_group_id, user_id, _name| able.include?(user_id) }.group_by(&:first)
      own_user_ids = EmployeeAccountLink.where(company_id: company.id, user_id: able.to_a)
        .pluck(:employee_id, :user_id).group_by(&:first).transform_values { |rows| rows.map(&:second) }
      shifts.to_h do |shift|
        own = own_user_ids.fetch(shift.clock_subject.employee_id, [])
        names = reviewers_by_group.fetch(group_by_shift[shift.id], [])
          .filter_map { |_group_id, user_id, name| name unless own.include?(user_id) }
        [ shift.id, names.uniq.first(REVIEWERS_TO_ASK) ]
      end
    end

    # A scheduled shift belongs to the review group of the worker's
    # assignment in effect when it starts (the current one for future
    # shifts), so a transfer never moves past schedule rows between groups.
    def visible_scheduled(company, rows, assigned_group_ids)
      return rows if client_manager_company_scope?
      return [] if rows.empty?

      history = assignment_history(company, rows.map(&:clock_subject_id))
      rows.select { |row| assigned_group_ids.include?(group_at(history, row.clock_subject_id, row.starts_at)) }
    end

    def covered_scheduled_shift_ids(company, scheduled)
      return Set.new if scheduled.empty?

      covered = TimekeepingShiftAttendance.counted.where(company_id: company.id, scheduled_shift_id: scheduled.map(&:id))
        .distinct.pluck(:scheduled_shift_id).to_set
      remaining = scheduled.reject { |row| covered.include?(row.id) }
      return covered if remaining.empty?

      clock_shifts = TimekeepingShift.not_undone
        .where(company_id: company.id, clock_subject_id: remaining.map(&:clock_subject_id).uniq)
        .where("clocked_in_at < ? AND COALESCE(clocked_out_at, clocked_in_at + interval '24 hours') > ?",
          remaining.map(&:ends_at).max, remaining.map(&:starts_at).min)
        .pluck(:id, :clock_subject_id, :clocked_in_at, :clocked_out_at)
        .group_by(&:second)

      overlap_used = Set.new
      remaining.each do |row|
        overlapping = (clock_shifts[row.clock_subject_id] || []).select do |(_, _, clocked_in_at, clocked_out_at)|
          clocked_in_at < row.ends_at && (clocked_out_at || clocked_in_at + Timekeeping::ScheduleBoard::OPEN_SHIFT_COVERAGE) > row.starts_at
        end
        next if overlapping.empty?

        covered << row.id
        overlap_used.merge(overlapping.map(&:first))
      end
      covered.merge(worked_and_left_scheduled_ids(company, scheduled.reject { |row| covered.include?(row.id) }, exclude_shift_ids: overlap_used))
    end

    # A worker who already worked and clocked out on the scheduled date, before
    # the scheduled start (an early clock-in and out), is never "Starting now".
    # Each finished shift covers at most one scheduled block, the earliest one
    # still uncovered for that worker and date, and never one it already
    # overlapped or that attendance matched it to elsewhere, so a split shift's
    # later half still shows. Dates and clock-outs use the latest correction.
    def worked_and_left_scheduled_ids(company, rows, exclude_shift_ids: Set.new)
      return Set.new if rows.empty?

      effective_date = "COALESCE(latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date)"
      effective_out = "COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at)"
      finished = TimekeepingShift.not_undone
        .joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT c.corrected_clock_in_work_date, c.corrected_clocked_out_at " \
          "  FROM timekeeping_shift_corrections c " \
          "  WHERE c.company_id = timekeeping_shifts.company_id AND c.shift_id = timekeeping_shifts.id " \
          "  ORDER BY c.revision_number DESC, c.id DESC LIMIT 1" \
          ") latest_corr ON TRUE"
        )
        .where(company_id: company.id, clock_subject_id: rows.map(&:clock_subject_id).uniq)
        .where("#{effective_date} IN (?)", rows.map(&:work_date).uniq)
        .where("#{effective_out} IS NOT NULL AND #{effective_out} <= ?", rows.map(&:starts_at).max)
        .where.not(id: exclude_shift_ids.to_a)
        .pluck(Arel.sql("timekeeping_shifts.id"), :clock_subject_id, Arel.sql(effective_date), Arel.sql(effective_out))
        .sort_by { |(id, _, _, clocked_out_at)| [ clocked_out_at, id ] }
      return Set.new if finished.empty?

      matched = TimekeepingShiftAttendance.where(company_id: company.id, shift_id: finished.map(&:first))
        .where.not(scheduled_shift_id: nil)
        .pluck(:shift_id, :scheduled_shift_id)
        .to_h
      row_ids = rows.to_set(&:id)
      ordered_rows = rows.sort_by { |row| [ row.starts_at, row.id ] }
      finished.each_with_object(Set.new) do |(shift_id, subject_id, work_date, clocked_out_at), ids|
        target = matched[shift_id]
        next if target && !row_ids.include?(target)

        row = ordered_rows.find do |candidate|
          !ids.include?(candidate.id) && (target.nil? || candidate.id == target) &&
            candidate.clock_subject_id == subject_id && candidate.work_date == work_date && clocked_out_at <= candidate.starts_at
        end
        ids << row.id if row
      end
    end

    # Active non-terminated workers currently assigned to one of this reviewer's
    # review groups (excluding the reviewer's own linked employee record), so
    # staff can record assisted work even for workers with no activity yet.
    def recordable_workers(company, actor, assigned_group_ids)
      self_employee_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id)
      scope = Employee.where(company_id: company.id)
        .where.not(status: "terminated")
      unless client_manager_company_scope?
        assigned = TimekeepingWorkerAssignment.active.where(company_id: company.id, review_group_id: assigned_group_ids)
        scope = scope.where(id: assigned.select(:employee_id))
      end
      scope = scope.where.not(id: self_employee_ids) if self_employee_ids.any?

      employees = scope.distinct.to_a
      choices_by_employee = worker_work_choices_by_employee(company, employees.map(&:id), assigned_group_ids)
      employees
        .map do |employee|
          row = { "employee_id" => employee.id, "full_name" => employee.full_name }
          choices = choices_by_employee[employee.id]
          row["work_choices"] = choices if choices
          row
        end
        .sort_by { |row| [ row["full_name"].to_s.downcase, row["employee_id"] ] }
    end

    # Active and recent historical assigned sites and work categories per worker,
    # for staff-assisted manual entries (#1324). Enforces the caller's
    # review-group scope on the bulk assignment query itself so a concurrent
    # transfer or cross-group history can never leak another group's choices.
    # Names and IDs only — never pay rates or wages.
    def worker_work_choices_by_employee(company, employee_ids, assigned_group_ids)
      return {} if employee_ids.empty?

      cutoff = Time.current - Timekeeping::StaffAssistedEntry::MAX_LOOKBACK
      scope = TimekeepingWorkerAssignment
        .where(company_id: company.id, employee_id: employee_ids)
        .where("superseded_at IS NULL OR superseded_at > ?", cutoff)
      scope = scope.where(review_group_id: assigned_group_ids) unless client_manager_company_scope?

      assignments_by_employee = scope
        .order(version: :desc, assigned_at: :desc, id: :desc)
        .includes(assignment_sites: :site, assignment_categories: :work_category)
        .to_a
        .group_by(&:employee_id)

      assignments_by_employee.each_with_object({}) do |(employee_id, rows), map|
        snapshots = rows
          .first(Timekeeping::Assignments::HISTORY_LIMIT)
          .map { |assignment| Timekeeping::Assignments.serialize_choice_snapshot(assignment) }
        next unless snapshots.any? { |snap| snap["allowed_sites"].any? || snap["allowed_work_categories"].any? }

        active_snapshot = snapshots.find { |snap| snap["effective_to"].nil? }
        map[employee_id] = {
          "assignment_version" => active_snapshot&.fetch("assignment_version"),
          "allowed_sites" => active_snapshot ? active_snapshot["allowed_sites"] : [],
          "allowed_work_categories" => active_snapshot ? active_snapshot["allowed_work_categories"] : [],
          "history" => snapshots
        }
      end
    end

    def assignment_history(company, subject_ids)
      TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject_ids.uniq)
        .to_a.group_by(&:clock_subject_id)
    end

    def group_at(history, subject_id, instant)
      (history[subject_id] || [])
        .select { |row| row.assigned_at <= instant && (row.superseded_at.nil? || row.superseded_at > instant) }
        .max_by { |row| [ row.version, row.assigned_at, row.id ] }
        &.review_group_id
    end

    def scheduled_state(row, now, rules)
      if row.ends_at <= now
        "missed"
      elsif now > row.starts_at + Timekeeping::Attendance.early_clock_in_minutes(row, rules).minutes
        # Same boundary Attendance uses between on time and late.
        "late"
      elsif row.starts_at <= now
        "starting"
      else
        "upcoming"
      end
    end

    # A refused clock-in belongs to the review group of the worker's
    # assignment in effect when it was attempted, matching shift visibility
    # and the staff-assisted entry check.
    def visible_refusals(company, assigned_group_ids, first_day, last_day)
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      from = zone.local(first_day.year, first_day.month, first_day.day)
      to = zone.local(last_day.year, last_day.month, last_day.day) + 1.day

      effective_group = <<~SQL.squish
        (SELECT a.review_group_id FROM timekeeping_worker_assignments a
          WHERE a.company_id = timekeeping_clock_actions.company_id
            AND a.clock_subject_id = timekeeping_clock_actions.clock_subject_id
            AND a.assigned_at <= timekeeping_clock_actions.created_at
            AND (a.superseded_at IS NULL OR a.superseded_at > timekeeping_clock_actions.created_at)
          ORDER BY a.version DESC, a.assigned_at DESC, a.id DESC
          LIMIT 1)
      SQL
      actions = TimekeepingClockAction.where(company_id: company.id, action_type: "clock_in", outcome_kind: "rejected")
        .where("outcome_payload ->> 'code' IN (?)", self.class.refusal_codes(company))
        .where(created_at: from...to)
      actions = actions.where("#{effective_group} IN (?)", assigned_group_ids) unless client_manager_company_scope?
      actions = actions
        .includes(clock_subject: :employee)
        .order(created_at: :desc, id: :desc)
        .limit(REFUSALS_LIMIT + 1)
        .to_a
      return [ [], false ] if actions.empty?

      truncated = actions.length > REFUSALS_LIMIT
      actions = actions.first(REFUSALS_LIMIT)

      recorded = TimekeepingRecoveryEvent.where(company_id: company.id, clock_subject_id: actions.map(&:clock_subject_id).uniq)
        .where("changes_summary ->> 'refused_clock_action_id' IN (?)", actions.map { |a| a.id.to_s })
        .pluck(Arel.sql("changes_summary ->> 'refused_clock_action_id'"))
        .to_set

      items = actions.map do |action|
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
      [ items, truncated ]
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

    # The active work categories on each worker's current assignment, for a
    # reviewer recording a missed switch (p3.02). Names only, never pay.
    def assigned_categories_by_subject(company, subject_ids)
      return {} if subject_ids.empty?

      TimekeepingWorkerAssignment.active.where(company_id: company.id, clock_subject_id: subject_ids.uniq)
        .includes(assignment_categories: :work_category)
        .to_h do |assignment|
          categories = assignment.assignment_categories.filter_map(&:work_category).select(&:active?).sort_by { |row| [ row.name.downcase, row.id ] }
          [ assignment.clock_subject_id, categories.map { |row| { "id" => row.id.to_s, "name" => row.name } } ]
        end
    end

    def empty_whos_working_payload(company:, now:, today:, review_groups_assigned:)
      {
        "company_id" => company.id,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "as_of" => now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
        "work_date" => today.iso8601,
        "review_groups_assigned" => review_groups_assigned,
        "whole_team" => false,
        "working" => [],
        "scheduled_not_clocked_in" => [],
        "summary" => {
          "total_clocked_in" => 0,
          "working_count" => 0,
          "on_break_count" => 0,
          "stale_count" => 0,
          "starting_count" => 0,
          "late_count" => 0,
          "missed_count" => 0,
          "upcoming_count" => 0
        }
      }
    end

    # `switches_open`: category switches are open, so the row shows the
    # current category. `categories_by_subject`: the categories a staff
    # reviewer can switch the worker to, nil when not offered.
    def serialize_active_shift(shift, now, categories_by_subject = nil, policy: nil, switches_open: !categories_by_subject.nil?)
      active_break = shift.breaks.find(&:active?)
      employee = shift.clock_subject.employee
      worked = Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: shift.breaks.to_a)
      # Display only: during an open unpaid lunch, the worked time as of the lunch's start, so the
      # Team page can hold it still while the lunch runs. Pay math reads none of this.
      worked_before_break = if active_break&.unpaid_meal?
        Timekeeping::PolicyEvaluator.worked_seconds_for(
          clocked_in_at: shift.clocked_in_at,
          clocked_out_at: [ active_break.started_at, shift.clocked_in_at ].max,
          breaks: shift.breaks.to_a
        )[:worked_seconds]
      end
      elapsed_seconds = [ (now.to_r - shift.clocked_in_at.to_r).floor, 0 ].max
      break_elapsed_seconds = active_break ? [ (now.to_r - active_break.started_at.to_r).floor, 0 ].max : nil
      stale_flag, stale_reason = evaluate_open_clock_risk(shift: shift, now: now, elapsed_seconds: elapsed_seconds, policy: policy)
      {
        "employee_id" => employee&.id,
        "full_name" => employee&.full_name,
        "shift_id" => shift.id.to_s,
        "status" => shift.status,
        "clocked_in_at" => shift.clocked_in_at.in_time_zone(shift.timezone).iso8601,
        "elapsed_seconds" => elapsed_seconds,
        "worked_seconds_so_far" => worked,
        "worked_seconds_before_break" => worked_before_break,
        "on_break_since" => active_break&.started_at&.in_time_zone(shift.timezone)&.iso8601,
        "break_elapsed_seconds" => break_elapsed_seconds,
        "break_type" => active_break&.break_type,
        # The company's name for the break (W-B1), so Today says what the worker's phone says.
        "break_type_label" => active_break&.break_type_label.presence,
        **work_category_fields(shift, categories_by_subject, switches_open),
        "site_name" => shift.work_choice_record&.site_name_snapshot,
        "stale" => stale_flag,
        "stale_reason" => stale_reason,
        "attendance" => Timekeeping::Attendance.shift_payload(shift.attendance)
      }
    end

    def evaluate_open_clock_risk(shift:, now:, elapsed_seconds:, policy:)
      if elapsed_seconds >= Timekeeping::StuckShifts::THRESHOLD.to_i
        return [ true, OVERDUE_REASON ]
      end

      if policy
        check = Timekeeping::StaleShiftCheck.call(shift: shift, at: now, policy: policy)
        return [ true, check[:reason] ] if Timekeeping::StaleShiftCheck.stale?(check)
        return [ true, "long_unscheduled" ] if Timekeeping::StaleShiftCheck.long_unscheduled?(check)
      end

      if elapsed_seconds >= (Timekeeping::StuckShifts::THRESHOLD - 2.hours).to_i
        return [ true, "approaching_auto_close" ]
      end

      [ false, nil ]
    end

    def work_category_fields(shift, categories_by_subject, switches_open)
      return { "work_category_name" => shift.work_choice_record&.work_category_name_snapshot } unless switches_open

      current_category_id, current_category_name = Timekeeping::CategorySwitches.current_category(shift)
      fields = { "work_category_id" => current_category_id&.to_s, "work_category_name" => current_category_name }
      fields["allowed_work_categories"] = categories_by_subject.fetch(shift.clock_subject_id, []) if categories_by_subject
      fields
    end
  end
end
