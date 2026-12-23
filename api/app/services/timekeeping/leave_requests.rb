# frozen_string_literal: true

module Timekeeping
  # Worker leave requests and their reviewer decisions (#878). A request is
  # availability only: nothing here reads, creates or changes a leave or PTO
  # balance, and nothing reaches payroll.
  #
  # Workers submit, cancel (while pending) and undo their own cancellation
  # through PhoneClock's fenced worker write path. A different authorized
  # reviewer approves, declines with a reason, undoes their own initial
  # decision within the undo window, or changes any decision with a reason.
  # Every status change appends one TimekeepingLeaveRequestEvent; prior
  # decisions are never rewritten.
  #
  # Reviewer writes lock Organization (FOR SHARE) -> Company (FOR UPDATE) ->
  # module switch -> Employee, User and company assignments (FOR SHARE) ->
  # clock subject and request (FOR UPDATE), so a decision serializes with
  # every weekly schedule board write in the same company. An approval whose
  # window overlaps a scheduled shift is refused unless a schedule manager
  # confirms exactly which shifts to clear; the database refuses the overlap
  # in both directions as well.
  class LeaveRequests
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    STAFF_CONTROLLER_PATH = "api/v1/admin/timekeeping_leave_requests"

    Error = Timekeeping::Assignments::Error
    AuthorizationError = Timekeeping::Assignments::AuthorizationError
    ForbiddenError = Timekeeping::Assignments::ForbiddenError
    NotFoundError = Timekeeping::Assignments::NotFoundError
    ValidationError = Timekeeping::Assignments::ValidationError
    ConflictError = Timekeeping::Assignments::ConflictError

    DECISION_UNDO_WINDOW = 15.minutes
    CANCELLATION_UNDO_WINDOW = 15.minutes
    MAX_SPAN_DAYS = 31
    MAX_PAST_DAYS = 30
    MAX_FUTURE_DAYS = 366
    MAX_NOTE_LENGTH = 500
    MAX_OTHER_DESCRIPTION_LENGTH = 120
    MAX_REASON_LENGTH = 500
    WORKER_LIST_LIMIT = 50
    REVIEW_LIST_LIMIT = 200
    REVIEW_STATUS_FILTERS = %w[open pending approved declined cancelled all].freeze
    DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
    STATUS_LABELS = {
      "pending" => "Waiting for review",
      "approved" => "Approved",
      "declined" => "Declined",
      "cancelled" => "Cancelled"
    }.freeze
    EVENT_LABELS = {
      "submitted" => "Requested",
      "cancelled" => "Cancelled",
      "cancellation_undone" => "Cancellation undone",
      "approved" => "Approved",
      "declined" => "Declined",
      "decision_undone" => "Decision undone",
      "decision_changed" => "Decision changed"
    }.freeze
    LEAVE_CONFLICT_MESSAGE = "Approved leave conflicts"

    # Dark gate (#878): an active, operating company, not a practice copy, with
    # the phone clock switch open. A real company also needs Cutoff notices on
    # (Timekeeping::RealCompanyRollout); the phone clock alone isn't enough.
    def self.available?(company)
      company.is_a?(Company) && company.active? && company.operating? &&
        !company.practice_copy? && ModuleSwitch.on?(company, SWITCH_KEY) &&
        Timekeeping::RealCompanyRollout.opted_in?(company)
    end

    # ---------------------------------------------------------------- worker

    def worker_payload(company:, employee:)
      require_module_on!(company)
      now = Time.current
      requests = TimekeepingLeaveRequest.where(company_id: company.id, employee_id: employee.id)
        .includes(:decided_by_user, events: :actor_user)
        .order(start_date: :desc, id: :desc)
        .limit(WORKER_LIST_LIMIT)
        .to_a

      {
        leave_types: leave_type_options,
        limits: {
          max_span_days: MAX_SPAN_DAYS,
          max_past_days: MAX_PAST_DAYS,
          max_future_days: MAX_FUTURE_DAYS,
          cancellation_undo_minutes: (CANCELLATION_UNDO_WINDOW / 60).to_i
        },
        today: PayrollBusinessClock.today.iso8601,
        server_time: now.iso8601,
        requests: requests.map { |request| serialize_for_worker(request, now: now) }
      }
    end

    def submit!(phone_clock:, params:)
      input = normalize_request_input!(params)
      with_worker_locks(phone_clock) do |locked_company, _activation, fresh_employee, _link, fresh_user, subject|
        if fresh_employee.termination_date && fresh_employee.termination_date <= input[:end_date]
          raise ValidationError.new("employee_terminated", "Leave can only be requested for days you are still employed.")
        end

        starts_at, ends_at = window_for(input)
        ensure_no_active_overlap!(locked_company, subject, starts_at, ends_at)
        now = Time.current.floor(6)
        request = translate_database_errors do
          created = TimekeepingLeaveRequest.create!(
            company: locked_company,
            clock_subject: subject,
            employee: fresh_employee,
            requested_by_user: fresh_user,
            leave_type: input[:leave_type],
            other_description: input[:other_description],
            note: input[:note],
            start_date: input[:start_date],
            end_date: input[:end_date],
            partial_day: input[:partial_day],
            start_time_minutes: input[:start_time_minutes],
            end_time_minutes: input[:end_time_minutes],
            timezone: PayrollBusinessClock::TIME_ZONE,
            starts_at: starts_at,
            ends_at: ends_at,
            status: "pending",
            version: 0,
            created_at: now,
            updated_at: now
          )
          append_event!(created, event_type: "submitted", from_status: nil, actor: fresh_user, role: "worker", now: now)
          created
        end
        audit!(locked_company, fresh_user, request, action: "timekeeping_leave_request#submit",
          metadata: { from: nil, to: "pending", leave_type: request.leave_type })
        serialize_for_worker(reload_for_serialization(request), now: now)
      end
    end

    def cancel!(phone_clock:, id:, expected_version:)
      request_id = parse_id!(id)
      version = parse_version!(expected_version)
      with_worker_locks(phone_clock) do |locked_company, _activation, _employee, _link, fresh_user, subject|
        request = find_worker_request!(locked_company, subject, request_id)
        require_version!(request, version)
        unless request.pending?
          raise ConflictError.new("leave_request_not_cancellable", "Only a request that is still waiting for review can be cancelled.")
        end
        unless request.requested_by_user_id == fresh_user.id
          raise ForbiddenError.new("leave_request_not_yours", "Only the worker who asked for this time off can cancel it.")
        end

        now = Time.current.floor(6)
        translate_database_errors do
          transition!(request, to: "cancelled", event_type: "cancelled", actor: fresh_user, role: "worker", now: now)
        end
        audit!(locked_company, fresh_user, request, action: "timekeeping_leave_request#cancel", metadata: { from: "pending", to: "cancelled" })
        serialize_for_worker(reload_for_serialization(request), now: now)
      end
    end

    def undo_cancel!(phone_clock:, id:, expected_version:)
      request_id = parse_id!(id)
      version = parse_version!(expected_version)
      with_worker_locks(phone_clock) do |locked_company, _activation, _employee, _link, fresh_user, subject|
        request = find_worker_request!(locked_company, subject, request_id)
        require_version!(request, version)
        now = Time.current.floor(6)
        unless cancellation_undoable?(request, user_id: fresh_user.id, now: now)
          raise ValidationError.new("undo_cancel_unavailable", "This cancellation can no longer be undone. Request the time off again.")
        end

        ensure_no_active_overlap!(locked_company, subject, request.starts_at, request.ends_at, except_id: request.id)
        translate_database_errors do
          transition!(request, to: "pending", event_type: "cancellation_undone", actor: fresh_user, role: "worker", now: now)
        end
        audit!(locked_company, fresh_user, request, action: "timekeeping_leave_request#undo_cancel", metadata: { from: "cancelled", to: "pending" })
        serialize_for_worker(reload_for_serialization(request), now: now)
      end
    end

    # The worker's approved leave in one date range, for My Schedule. Empty
    # unless leave requests are available for the company (demo only).
    def self.approved_leave_for(company:, clock_subject_id:, from_date:, to_date:)
      return [] unless clock_subject_id && available?(company)

      TimekeepingLeaveRequest.approved
        .where(company_id: company.id, clock_subject_id: clock_subject_id)
        .where("start_date <= ? AND end_date >= ?", to_date, from_date)
        .order(:starts_at, :id)
        .map { |request| summary(request) }
    end

    # Approved and waiting leave by employee for one board week (staff only).
    # Empty unless leave requests are available for the company (demo only).
    def self.board_leave_by_employee(company:, from_date:, to_date:)
      return {} unless available?(company)

      TimekeepingLeaveRequest.active
        .where(company_id: company.id)
        .where("start_date <= ? AND end_date >= ?", to_date, from_date)
        .order(:starts_at, :id)
        .group_by(&:employee_id)
        .transform_values { |rows| rows.map { |request| summary(request).merge(status: request.status) } }
    end

    def self.summary(request)
      {
        id: request.id,
        leave_type: request.leave_type,
        leave_type_label: request.leave_type_label,
        start_date: request.start_date.iso8601,
        end_date: request.end_date.iso8601,
        partial_day: request.partial_day?,
        starts_at: request.starts_at.in_time_zone(request.timezone).iso8601,
        ends_at: request.ends_at.in_time_zone(request.timezone).iso8601
      }
    end

    # -------------------------------------------------------------- reviewer

    def review_payload(company:, actor:, filters: {}, controller_path: STAFF_CONTROLLER_PATH)
      require_module_on!(company)
      ensure_reviewer_access!(company: company, actor: actor, request_method: "GET", action_name: "index", controller_path: controller_path)
      status_filter = filters[:status].presence || "open"
      unless REVIEW_STATUS_FILTERS.include?(status_filter)
        raise ValidationError.new("invalid_status", "Choose a valid status filter.")
      end

      now = Time.current
      scope = TimekeepingLeaveRequest.where(company_id: company.id)
      scope = scope.where(employee_id: reviewable_employee_ids(company, actor)) if actor.time_supervisor?
      if filters[:employee_id].present?
        scope = scope.where(employee_id: Timekeeping::Assignments.parse_positive_id(filters[:employee_id], code: "invalid_employee", message: "Invalid worker ID."))
      end
      scope = case status_filter
      when "open" then scope.where(status: "pending").or(scope.where(status: %w[approved declined], decided_at: (now - DECISION_UNDO_WINDOW)..))
      when "all" then scope
      else scope.where(status: status_filter)
      end

      requests = scope.includes(:employee, :decided_by_user, events: :actor_user)
        .order(Arel.sql("CASE WHEN status = 'pending' THEN 0 ELSE 1 END, starts_at ASC, id ASC"))
        .limit(REVIEW_LIST_LIMIT)
        .to_a
      self_employee_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
      conflicts = schedule_conflicts_by_request(company, requests.reject { |request| request.approved? || request.cancelled? })
      can_manage_schedule = schedule_manager?(actor, company)

      {
        company_id: company.id,
        status_filter: status_filter,
        supervisor_view: actor.time_supervisor?,
        can_resolve_schedule_conflicts: can_manage_schedule,
        undo_minutes: (DECISION_UNDO_WINDOW / 60).to_i,
        leave_types: leave_type_options,
        server_time: now.iso8601,
        requests: requests.map do |request|
          serialize_for_reviewer(request, actor: actor, now: now, self_review: self_review?(request, actor, self_employee_ids),
            conflicts: conflicts.fetch(request.id, []))
        end
      }
    end

    def approve!(company:, actor:, id:, expected_version:, reason: nil, resolve_conflicting_shift_ids: nil, controller_path: STAFF_CONTROLLER_PATH)
      version = parse_version!(expected_version)
      note = normalize_optional_reason!(reason)
      confirm_ids = parse_confirmed_shift_ids!(resolve_conflicting_shift_ids)
      with_reviewer_lock(company: company, actor: actor, id: id, action_name: "approve", controller_path: controller_path) do |locked_company, fresh_actor, request|
        require_version!(request, version)
        raise ConflictError.new("leave_request_not_pending", "Only a request that is waiting for review can be approved. Refresh to see its current status.") unless request.pending?

        now = Time.current.floor(6)
        cleared = resolve_schedule_conflicts!(locked_company, fresh_actor, request, confirm_ids, now: now)
        translate_database_errors do
          transition!(request, to: "approved", event_type: "approved", actor: fresh_actor, role: "reviewer", reason: note,
            cleared_shift_ids: cleared, now: now)
        end
        audit!(locked_company, fresh_actor, request, action: "timekeeping_leave_request#approve",
          metadata: { from: "pending", to: "approved", reason: note, cleared_scheduled_shift_ids: cleared })
        review_result(locked_company, fresh_actor, request, now: now)
      end
    end

    def decline!(company:, actor:, id:, expected_version:, reason:, controller_path: STAFF_CONTROLLER_PATH)
      version = parse_version!(expected_version)
      text = normalize_required_reason!(reason, message: "Give the worker a short reason for declining (up to #{MAX_REASON_LENGTH} characters).")
      with_reviewer_lock(company: company, actor: actor, id: id, action_name: "decline", controller_path: controller_path) do |locked_company, fresh_actor, request|
        require_version!(request, version)
        raise ConflictError.new("leave_request_not_pending", "Only a request that is waiting for review can be declined. Refresh to see its current status.") unless request.pending?

        now = Time.current.floor(6)
        translate_database_errors do
          transition!(request, to: "declined", event_type: "declined", actor: fresh_actor, role: "reviewer", reason: text, now: now)
        end
        audit!(locked_company, fresh_actor, request, action: "timekeeping_leave_request#decline", metadata: { from: "pending", to: "declined", reason: text })
        review_result(locked_company, fresh_actor, request, now: now)
      end
    end

    # Returns the reviewer's own initial approval or decline to waiting,
    # within the undo window. Shifts cleared by that approval stay cleared.
    def undo_decision!(company:, actor:, id:, expected_version:, controller_path: STAFF_CONTROLLER_PATH)
      version = parse_version!(expected_version)
      with_reviewer_lock(company: company, actor: actor, id: id, action_name: "undo_decision", controller_path: controller_path) do |locked_company, fresh_actor, request|
        require_version!(request, version)
        now = Time.current.floor(6)
        unless decision_undoable?(request, actor_id: fresh_actor.id, now: now)
          raise ValidationError.new(
            "undo_unavailable",
            "Undo is only for your own first decision within #{(DECISION_UNDO_WINDOW / 60).to_i} minutes. Use Change decision with a reason instead."
          )
        end

        from = request.status
        translate_database_errors do
          transition!(request, to: "pending", event_type: "decision_undone", actor: fresh_actor, role: "reviewer", now: now)
        end
        audit!(locked_company, fresh_actor, request, action: "timekeeping_leave_request#undo_decision", metadata: { from: from, to: "pending" })
        review_result(locked_company, fresh_actor, request, now: now)
      end
    end

    def change_decision!(company:, actor:, id:, expected_version:, to_status:, reason:, resolve_conflicting_shift_ids: nil,
      controller_path: STAFF_CONTROLLER_PATH)
      version = parse_version!(expected_version)
      target = to_status.to_s.strip
      unless %w[approved declined pending].include?(target)
        raise ValidationError.new("invalid_decision", "Choose Approved, Declined or Waiting for review.")
      end

      text = normalize_required_reason!(reason, message: "Give a short reason for changing the decision (up to #{MAX_REASON_LENGTH} characters).")
      confirm_ids = parse_confirmed_shift_ids!(resolve_conflicting_shift_ids)
      with_reviewer_lock(company: company, actor: actor, id: id, action_name: "change_decision", controller_path: controller_path) do |locked_company, fresh_actor, request|
        require_version!(request, version)
        unless request.approved? || request.declined?
          raise ConflictError.new("leave_request_not_decided", "Only an approved or declined request can have its decision changed.")
        end
        raise ValidationError.new("same_decision", "Choose a different decision.") if request.status == target

        now = Time.current.floor(6)
        cleared = target == "approved" ? resolve_schedule_conflicts!(locked_company, fresh_actor, request, confirm_ids, now: now) : []
        from = request.status
        translate_database_errors do
          transition!(request, to: target, event_type: "decision_changed", actor: fresh_actor, role: "reviewer", reason: text,
            cleared_shift_ids: cleared, now: now)
        end
        audit!(locked_company, fresh_actor, request, action: "timekeeping_leave_request#change_decision",
          metadata: { from: from, to: target, reason: text, cleared_scheduled_shift_ids: cleared })
        review_result(locked_company, fresh_actor, request, now: now)
      end
    end

    private

    def require_module_on!(company)
      raise ModuleSwitch::Off, "Leave requests are off for this company" unless self.class.available?(company)
    end

    # PhoneClock's fenced worker write path, plus the rollout gate on the
    # company row it locked. Time off is for employees: a 1099 contractor's
    # locked employee row refuses every worker write, as if leave didn't
    # exist for them (the controller already answers 404).
    def with_worker_locks(phone_clock, &block)
      phone_clock.with_worker_write_locks(create_subject: true) do |locked_company, *rest|
        raise ModuleSwitch::Off, "Leave requests are off for this company" if locked_company.practice_copy?
        _activation, fresh_employee = rest
        raise NotFoundError.new("leave_unavailable", "Leave requests are not available.") if fresh_employee&.contractor?

        with_rollout_lock(locked_company) { block.call(locked_company, *rest) }
      end
    end

    def with_rollout_lock(locked_company, &)
      Timekeeping::RealCompanyRollout.with_opt_in!(locked_company, &)
    end

    def leave_type_options
      TimekeepingLeaveRequest::LEAVE_TYPES.map do |key|
        { key: key, label: TimekeepingLeaveRequest::LEAVE_TYPE_LABELS.fetch(key), requires_description: key == "other" }
      end
    end

    # ----------------------------------------------------------- input

    def normalize_request_input!(params)
      leave_type = params[:leave_type].to_s.strip
      unless TimekeepingLeaveRequest::LEAVE_TYPES.include?(leave_type)
        raise ValidationError.new("invalid_leave_type", "Choose a type of leave.")
      end

      other_description = params[:other_description].to_s.strip
      if leave_type == "other"
        reject_null_byte!(other_description, code: "other_description_required", message: "Describe the leave in a few words.")
        if other_description.empty? || other_description.length > MAX_OTHER_DESCRIPTION_LENGTH
          raise ValidationError.new("other_description_required", "Describe the leave in a few words (up to #{MAX_OTHER_DESCRIPTION_LENGTH} characters).")
        end
      else
        other_description = nil
      end

      note = params[:note].to_s.strip.presence
      reject_null_byte!(note, code: "invalid_note", message: "The note can't contain that character.")
      raise ValidationError.new("invalid_note", "Keep the note to #{MAX_NOTE_LENGTH} characters.") if note && note.length > MAX_NOTE_LENGTH

      start_date = parse_date!(params[:start_date], code: "invalid_start_date", message: "Choose the first day of leave.")
      end_date = params[:end_date].blank? ? start_date : parse_date!(params[:end_date], code: "invalid_end_date", message: "Choose the last day of leave.")
      raise ValidationError.new("invalid_end_date", "The last day must be on or after the first day.") if end_date < start_date
      if (end_date - start_date).to_i + 1 > MAX_SPAN_DAYS
        raise ValidationError.new("leave_too_long", "Request at most #{MAX_SPAN_DAYS} days at a time.")
      end

      today = PayrollBusinessClock.today
      if start_date < today - MAX_PAST_DAYS || end_date > today + MAX_FUTURE_DAYS
        raise ValidationError.new("invalid_start_date", "Choose days from the last #{MAX_PAST_DAYS} days up to a year ahead.")
      end

      partial_day = strict_boolean(params[:partial_day])
      start_minutes = end_minutes = nil
      if partial_day
        raise ValidationError.new("partial_day_single_date", "Part of a day covers one date only.") unless start_date == end_date

        start_minutes = parse_minutes!(params[:start_time_minutes], max: 1439, code: "invalid_start_time", message: "Choose a start time.")
        end_minutes = parse_minutes!(params[:end_time_minutes], max: 1440, code: "invalid_end_time", message: "Choose an end time.")
        raise ValidationError.new("invalid_end_time", "The end time must be after the start time.") unless end_minutes > start_minutes
      end

      {
        leave_type: leave_type,
        other_description: other_description,
        note: note,
        start_date: start_date,
        end_date: end_date,
        partial_day: partial_day,
        start_time_minutes: start_minutes,
        end_time_minutes: end_minutes
      }
    end

    def window_for(input)
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      if input[:partial_day]
        midnight = zone.local(input[:start_date].year, input[:start_date].month, input[:start_date].day)
        [ (midnight + input[:start_time_minutes].minutes).utc, (midnight + input[:end_time_minutes].minutes).utc ]
      else
        first = zone.local(input[:start_date].year, input[:start_date].month, input[:start_date].day)
        after = input[:end_date] + 1
        [ first.utc, zone.local(after.year, after.month, after.day).utc ]
      end
    end

    def strict_boolean(raw)
      return raw if raw == true || raw == false
      return false if raw.nil? || raw.to_s.strip.empty? || raw == "false"
      return true if raw == "true"

      raise ValidationError.new("invalid_partial_day", "Choose full day or part of a day.")
    end

    def parse_minutes!(raw, max:, code:, message:)
      text = raw.to_s.strip
      raise ValidationError.new(code, message) unless text.match?(/\A\d{1,4}\z/)

      value = text.to_i
      raise ValidationError.new(code, message) if value > max

      value
    end

    def parse_date!(raw, code:, message:)
      text = raw.to_s.strip
      raise ValidationError.new(code, message) unless text.match?(DATE_PATTERN)

      Date.iso8601(text)
    rescue Date::Error
      raise ValidationError.new(code, message)
    end

    def parse_id!(raw)
      Timekeeping::Assignments.parse_positive_id(raw, code: "invalid_leave_request", message: "Invalid leave request ID.")
    end

    def parse_version!(raw)
      text = raw.to_s.strip
      unless text.match?(/\A\d{1,9}\z/)
        raise ValidationError.new("invalid_expected_version", "Refresh the request and try again.")
      end

      text.to_i
    end

    def parse_confirmed_shift_ids!(raw)
      return nil if raw.nil?
      raise ValidationError.new("invalid_conflicting_shifts", "Confirm which scheduled shifts to clear.") unless raw.is_a?(Array)

      raw.map do |value|
        Timekeeping::Assignments.parse_positive_id(value, code: "invalid_conflicting_shifts", message: "Confirm which scheduled shifts to clear.")
      end.uniq.sort
    end

    # PostgreSQL text cannot hold a NUL byte; refuse it before it reaches the driver.
    def reject_null_byte!(text, code:, message:)
      raise ValidationError.new(code, message) if text.to_s.include?("\0")
    end

    def normalize_optional_reason!(raw)
      text = raw.to_s.strip
      reject_null_byte!(text, code: "invalid_reason", message: "The note can't contain that character.")
      return nil if text.empty?
      raise ValidationError.new("invalid_reason", "Keep the note to #{MAX_REASON_LENGTH} characters.") if text.length > MAX_REASON_LENGTH

      text
    end

    def normalize_required_reason!(raw, message:)
      text = raw.to_s.strip
      reject_null_byte!(text, code: "reason_required", message: message)
      raise ValidationError.new("reason_required", message) if text.empty? || text.length > MAX_REASON_LENGTH

      text
    end

    def require_version!(request, version)
      return if request.version == version

      raise ConflictError.new(
        "leave_request_changed",
        "This request changed since you opened it. Refresh to see its current status.",
        details: { "current_version" => request.version, "current_status" => request.status }
      )
    end

    # ----------------------------------------------------------- worker helpers

    def find_worker_request!(company, subject, request_id)
      request = TimekeepingLeaveRequest.where(company_id: company.id, clock_subject_id: subject.id).lock("FOR UPDATE").find_by(id: request_id)
      raise NotFoundError.new("leave_request_not_found", "Leave request not found.") unless request

      request
    end

    def ensure_no_active_overlap!(company, subject, starts_at, ends_at, except_id: nil)
      scope = TimekeepingLeaveRequest.active.where(company_id: company.id, clock_subject_id: subject.id).overlapping(starts_at, ends_at)
      scope = scope.where.not(id: except_id) if except_id
      return unless scope.exists?

      raise ConflictError.new("leave_overlap", "You already have time off waiting or approved during those days.")
    end

    def cancellation_undoable?(request, user_id:, now:)
      request.cancelled? && request.cancelled_by_user_id == user_id && request.cancelled_at.present? &&
        now < request.cancelled_at + CANCELLATION_UNDO_WINDOW
    end

    # ----------------------------------------------------------- reviewer helpers

    def ensure_reviewer_access!(company:, actor:, request_method:, action_name:, controller_path:)
      return if Timekeeping::ShiftReview.can_review_company?(
        user: actor, company: company, request_method: request_method, action_name: action_name, controller_path: controller_path
      )

      raise ForbiddenError.new("leave_review_unauthorized", "You are not authorized to review leave requests for this company.")
    end

    # A time supervisor decides leave only for workers whose current
    # assignment is in one of their review groups. Firm staff with client
    # configuration access decide for every worker in the company.
    def reviewable_employee_ids(company, actor, lock: nil)
      group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor, lock: lock)
      return [] if group_ids.empty?

      TimekeepingWorkerAssignment.active.where(company_id: company.id, review_group_id: group_ids).pluck(:employee_id)
    end

    def schedule_manager?(actor, company)
      !actor.time_supervisor? &&
        StaffRolePolicy.allowed?(actor, :manage_client_administration, company: company) &&
        TestWorkspaceAccessPolicy.allowed?(user: actor, company: company, request_method: "POST", capability: :manage_client_administration)
    end

    def self_review?(request, actor, self_employee_ids)
      request.requested_by_user_id == actor.id || self_employee_ids.include?(request.employee_id)
    end

    def with_reviewer_lock(company:, actor:, id:, action_name:, controller_path:)
      raise ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      request_id = parse_id!(id)
      result = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            # FOR UPDATE, not FOR SHARE: a decision serializes with every
            # weekly schedule board write (Timekeeping::Assignments operator
            # lock) and every worker clock or leave write in this company.
            locked_company = Company.lock("FOR UPDATE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_organization.id
            raise ForbiddenError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |_activation|
              with_rollout_lock(locked_company) do
                probe = TimekeepingLeaveRequest.where(company_id: locked_company.id, id: request_id).pick(:employee_id, :clock_subject_id)
                locked_employee = probe && Employee.lock("FOR SHARE").find_by(id: probe.first, company_id: locked_company.id)

                fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
                raise ForbiddenError unless fresh_actor

                locked_company.company_assignments.where(user_id: fresh_actor.id).lock("FOR SHARE").load
                fresh_actor.association(:organization).target = locked_organization if fresh_actor.organization_id == locked_organization.id
                fresh_actor.association(:company).target = locked_company if fresh_actor.company_id == locked_company.id

                ensure_reviewer_access!(company: locked_company, actor: fresh_actor, request_method: "POST", action_name: action_name,
                  controller_path: controller_path)
                raise NotFoundError.new("leave_request_not_found", "Leave request not found.") unless probe && locked_employee

                if fresh_actor.time_supervisor?
                  worker_group_id = TimekeepingWorkerAssignment.active
                    .where(company_id: locked_company.id, employee_id: locked_employee.id)
                    .lock("FOR SHARE")
                    .pick(:review_group_id)
                  group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: locked_company, actor: fresh_actor, lock: "FOR SHARE")
                  unless worker_group_id && group_ids.include?(worker_group_id)
                    raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group.")
                  end
                end

                if EmployeeAccountLink.where(company_id: locked_company.id, employee_id: locked_employee.id, user_id: fresh_actor.id).exists?
                  raise ForbiddenError.new("self_review_forbidden", "A worker cannot decide their own leave request. Another reviewer must act.")
                end

                subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by!(id: probe.last, company_id: locked_company.id)
                request = TimekeepingLeaveRequest.where(company_id: locked_company.id, clock_subject_id: subject.id)
                  .lock("FOR UPDATE")
                  .find_by(id: request_id)
                raise NotFoundError.new("leave_request_not_found", "Leave request not found.") unless request
                if request.requested_by_user_id == fresh_actor.id
                  raise ForbiddenError.new("self_review_forbidden", "A worker cannot decide their own leave request. Another reviewer must act.")
                end

                result = yield(locked_company, fresh_actor, request)
              end
            end
          end
        end
      end
      result
    end

    def decision_undoable?(request, actor_id:, now:)
      return false unless request.approved? || request.declined?

      events = TimekeepingLeaveRequestEvent.where(company_id: request.company_id, leave_request_id: request.id).order(:version).to_a
      first_decision_undoable?(events, actor_id: actor_id, now: now)
    end

    # The reason-free undo covers a reviewer's FIRST decision only: the latest
    # event is that reviewer's approve or decline, and no earlier event is a
    # reviewer's (so approve, undo, approve again needs Change decision with a
    # reason). Worker submit, cancel and restore events before it don't count.
    # One predicate for the write guard and the serialized can_undo flag.
    def first_decision_undoable?(events, actor_id:, now:)
      last = events.last
      return false unless last && %w[approved declined].include?(last.event_type) && last.actor_user_id == actor_id
      return false unless events[0...-1].all? { |event| event.actor_role == "worker" }

      now < last.created_at + DECISION_UNDO_WINDOW
    end

    def conflicting_scheduled_shifts(company, request, lock: nil)
      scope = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: request.clock_subject_id)
        .where("starts_at < ? AND ends_at > ?", request.ends_at, request.starts_at)
        .order(:starts_at, :id)
      scope = scope.lock(lock) if lock
      scope.to_a
    end

    def schedule_conflicts_by_request(company, requests)
      return {} if requests.empty?

      shifts = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: requests.map(&:clock_subject_id).uniq)
        .where("starts_at < ? AND ends_at > ?", requests.map(&:ends_at).max, requests.map(&:starts_at).min)
        .order(:starts_at, :id)
        .to_a
      return {} if shifts.empty?

      worked = Timekeeping::ScheduleBoard.new.worked_shift_ids(company: company, shifts: shifts)
      by_subject = shifts.group_by(&:clock_subject_id)
      requests.to_h do |request|
        overlapping = (by_subject[request.clock_subject_id] || []).select do |shift|
          shift.starts_at < request.ends_at && shift.ends_at > request.starts_at
        end
        [ request.id, overlapping.map { |shift| serialize_conflict(shift, worked: worked.include?(shift.id)) } ]
      end
    end

    # Clears exactly the scheduled shifts the reviewer confirmed, or refuses.
    # Never leaves an active shift overlapping the approved window.
    def resolve_schedule_conflicts!(company, actor, request, confirm_ids, now:)
      conflicts = conflicting_scheduled_shifts(company, request, lock: "FOR UPDATE")
      return [] if conflicts.empty?

      worked = Timekeeping::ScheduleBoard.new.worked_shift_ids(company: company, shifts: conflicts)
      can_resolve = schedule_manager?(actor, company)
      details = {
        "conflicts" => conflicts.map { |shift| serialize_conflict(shift, worked: worked.include?(shift.id)) },
        "can_resolve" => can_resolve
      }
      count = conflicts.length
      if confirm_ids.nil?
        raise ConflictError.new(
          "leave_schedule_conflict",
          "This worker has #{count} scheduled #{'shift'.pluralize(count)} during this leave. " \
          "Clear #{count == 1 ? 'it' : 'them'} to approve, or decline instead.",
          details: details
        )
      end
      if worked.any?
        raise ConflictError.new(
          "leave_conflicts_worked_shift",
          "A scheduled shift during this leave already has recorded work, so it cannot be cleared. Decline or ask the worker to change the request.",
          details: details
        )
      end
      unless can_resolve
        raise ForbiddenError.new(
          "schedule_change_unauthorized",
          "Ask someone who manages the weekly schedule to clear these shifts before approving."
        )
      end
      unless confirm_ids == conflicts.map(&:id).sort
        raise ConflictError.new(
          "leave_schedule_conflict_changed",
          "The schedule changed since you reviewed it. Check the conflicting shifts again.",
          details: details
        )
      end

      reason = "Cleared for approved leave request ##{request.id}"
      conflicts.each do |shift|
        shift.update!(status: "cleared", cleared_at: now, cleared_by_user: actor, clear_reason: reason)
      end
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_scheduled_shift#clear_for_leave",
        record_type: "TimekeepingScheduledShift",
        record_id: conflicts.first.id,
        metadata: { leave_request_id: request.id, employee_id: request.employee_id, cleared_scheduled_shift_ids: conflicts.map(&:id), reason: reason }
      )
      conflicts.map(&:id)
    end

    # ----------------------------------------------------------- writes

    def transition!(request, to:, event_type:, actor:, role:, now:, reason: nil, cleared_shift_ids: [])
      from = request.status
      attributes = { status: to, version: request.version + 1, updated_at: now }
      case to
      when "pending"
        attributes.merge!(decided_at: nil, decided_by_user_id: nil, decision_reason: nil, cancelled_at: nil, cancelled_by_user_id: nil)
      when "approved", "declined"
        attributes.merge!(decided_at: now, decided_by_user_id: actor.id, decision_reason: reason, cancelled_at: nil, cancelled_by_user_id: nil)
      when "cancelled"
        attributes.merge!(cancelled_at: now, cancelled_by_user_id: actor.id, decided_at: nil, decided_by_user_id: nil, decision_reason: nil)
      end
      request.update_columns(attributes)
      append_event!(request, event_type: event_type, from_status: from, actor: actor, role: role, reason: reason,
        cleared_shift_ids: cleared_shift_ids, now: now)
    end

    def append_event!(request, event_type:, from_status:, actor:, role:, now:, reason: nil, cleared_shift_ids: [])
      TimekeepingLeaveRequestEvent.create!(
        company_id: request.company_id,
        leave_request: request,
        version: request.version,
        event_type: event_type,
        from_status: from_status,
        to_status: request.status,
        actor_user: actor,
        actor_role: role,
        reason: reason,
        cleared_scheduled_shift_ids: cleared_shift_ids,
        created_at: now
      )
    end

    # Writes run inside the caller's lock block, so a database refusal is
    # turned into a clear error here, before PhoneClock or the reviewer lock
    # would misread it.
    def translate_database_errors
      yield
    rescue ActiveRecord::StatementInvalid => error
      case error.cause
      when PG::ExclusionViolation
        raise ConflictError.new("leave_overlap", "This worker already has time off waiting or approved during those days.")
      when PG::CheckViolation
        if error.message.include?(LEAVE_CONFLICT_MESSAGE)
          raise ConflictError.new("leave_schedule_conflict", "This leave overlaps a scheduled shift. Refresh and review the schedule conflicts.")
        end
      end
      raise
    end

    def audit!(company, actor, request, action:, metadata:)
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: action,
        record_type: "TimekeepingLeaveRequest",
        record_id: request.id,
        metadata: metadata.merge(employee_id: request.employee_id, version: request.version)
      )
    end

    # ----------------------------------------------------------- serialization

    def reload_for_serialization(request)
      TimekeepingLeaveRequest.includes(:employee, :decided_by_user, events: :actor_user).find(request.id)
    end

    def review_result(company, actor, request, now:)
      fresh = reload_for_serialization(request)
      self_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
      conflicts = fresh.approved? || fresh.cancelled? ? {} : schedule_conflicts_by_request(company, [ fresh ])
      { leave_request: serialize_for_reviewer(fresh, actor: actor, now: now, self_review: self_review?(fresh, actor, self_ids),
        conflicts: conflicts.fetch(fresh.id, [])) }
    end

    def base_fields(request)
      self.class.summary(request).merge(
        version: request.version,
        other_description: request.other_description,
        note: request.note,
        start_time_minutes: request.start_time_minutes,
        end_time_minutes: request.end_time_minutes,
        timezone: request.timezone,
        status: request.status,
        status_label: STATUS_LABELS.fetch(request.status),
        decision_reason: request.decision_reason,
        decided_at: request.decided_at&.iso8601,
        decided_by_name: request.decided_by_user&.name,
        cancelled_at: request.cancelled_at&.iso8601,
        submitted_at: request.created_at.iso8601,
        day_count: (request.end_date - request.start_date).to_i + 1
      )
    end

    def serialize_for_worker(request, now:)
      undo_cancel = cancellation_undoable?(request, user_id: request.requested_by_user_id, now: now)
      base_fields(request).merge(
        can_cancel: request.pending?,
        can_undo_cancel: undo_cancel,
        undo_cancel_until: undo_cancel ? (request.cancelled_at + CANCELLATION_UNDO_WINDOW).iso8601 : nil,
        history: request.events.sort_by(&:version).map do |event|
          serialize_event(event).merge(actor_label: event.actor_role == "worker" ? "You" : event.actor_user&.name)
        end
      )
    end

    def serialize_for_reviewer(request, actor:, now:, self_review:, conflicts:)
      events = request.events.sort_by(&:version)
      last = events.last
      undo_until = if (request.approved? || request.declined?) && first_decision_undoable?(events, actor_id: actor.id, now: now)
        (last.created_at + DECISION_UNDO_WINDOW).iso8601
      end
      base_fields(request).merge(
        employee: { id: request.employee_id, full_name: request.employee&.full_name },
        self_review_blocked: self_review,
        can_decide: !self_review && request.pending?,
        can_change_decision: !self_review && (request.approved? || request.declined?),
        can_undo_decision: !self_review && undo_until.present?,
        undo_decision_until: undo_until,
        schedule_conflicts: conflicts,
        history: events.map { |event| serialize_event(event).merge(actor_label: event.actor_user&.name) }
      )
    end

    def serialize_event(event)
      {
        version: event.version,
        event_type: event.event_type,
        label: EVENT_LABELS.fetch(event.event_type),
        from_status: event.from_status,
        to_status: event.to_status,
        actor_role: event.actor_role,
        reason: event.reason,
        cleared_shift_count: event.cleared_scheduled_shift_ids.length,
        at: event.created_at.iso8601
      }
    end

    def serialize_conflict(shift, worked:)
      {
        id: shift.id,
        work_date: shift.work_date.iso8601,
        starts_at: shift.starts_at.in_time_zone(shift.timezone).iso8601,
        ends_at: shift.ends_at.in_time_zone(shift.timezone).iso8601,
        worked: worked
      }
    end
  end
end
