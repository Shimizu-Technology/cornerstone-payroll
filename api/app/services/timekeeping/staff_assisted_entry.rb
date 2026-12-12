# frozen_string_literal: true

module Timekeeping
  # An authorized reviewer records a completed shift for a worker whose clock
  # action was refused (or who could not clock at all), so known worked time is
  # never lost. The entry is written with the same evidence rows as a worker's
  # own outage recovery (shift, manual-recovery punches, recovery event and
  # clock action), authored by the reviewer with their reason, plus attendance
  # evidence and an audit log row. It then goes through normal shift review.
  #
  # Lock order matches ShiftReview's reviewer writes and PhoneClock:
  #   Organization (FOR SHARE) -> Company (FOR SHARE)
  #     -> CompanyModuleSwitch (FOR SHARE via ModuleSwitch.with_open!)
  #     -> Employee (FOR SHARE) -> actor User (FOR SHARE)
  #     -> CompanyAssignment + review group reviewer rows (FOR SHARE)
  #     -> TimekeepingClockSubject (FOR UPDATE) -> assignment history (FOR SHARE)
  class StaffAssistedEntry
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    CHANNEL = "manual_recovery"
    ACTION_TYPE = "manual_recovery"
    MAX_LOOKBACK = 45.days
    REFUSAL_MATCH_WINDOW = 24.hours
    WINDOW_REFUSAL_CODES = Timekeeping::TeamActivity::WINDOW_REFUSAL_CODES

    Error = Timekeeping::ShiftReview::Error
    ForbiddenError = Timekeeping::ShiftReview::ForbiddenError
    NotFoundError = Timekeeping::ShiftReview::NotFoundError
    ValidationError = Timekeeping::ShiftReview::ValidationError
    ConflictError = Timekeeping::ShiftReview::ConflictError

    Result = Data.define(:status_code, :payload, :replayed)

    # `impersonated` is true for a Clerk "Sign in as" session (an "act"
    # claim); like View As, it can never record time for a worker.
    def record!(company:, actor:, employee_id:, action_key:, clocked_in_at:, clocked_out_at:, reason:, recovery_source:,
      refused_clock_action_id: nil, impersonated: false)
      if impersonated || Current.view_as_grant.present?
        raise ForbiddenError.new("impersonation_forbidden", "Exit Sign in as or View As before recording time for workers.")
      end

      key = normalize_action_key!(action_key)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Choose a worker.")
      parsed_in = parse_instant!(clocked_in_at, code: "invalid_clock_in_time", message: "Enter when the worker started.")
      parsed_out = parse_instant!(clocked_out_at, code: "invalid_clock_out_time", message: "Enter when the worker stopped.")
      normalized_reason = normalize_reason!(reason)
      source = recovery_source.to_s.strip
      unless TimekeepingRecoveryEvent::RECOVERY_SOURCES.include?(source)
        raise ValidationError.new("invalid_recovery_source", "Choose why the clock could not be used: outage, missed punch or device offline.")
      end
      refused_id = refused_clock_action_id.present? ? parse_positive_id!(refused_clock_action_id, code: "invalid_refused_clock_action", message: "Invalid refused clock-in.") : nil

      if parsed_out <= parsed_in
        raise ValidationError.new("invalid_recovery_interval", "The end time must be after the start time.")
      end
      if parsed_out - parsed_in > Timekeeping::PhoneClock::MAX_RECOVERY_SHIFT_SECONDS
        raise ValidationError.new("invalid_recovery_interval", "A recorded shift cannot be longer than 24 hours.")
      end

      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: parsed_in) do |ctx|
        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: { clocked_in_at: parsed_in.iso8601(6), clocked_out_at: parsed_out.iso8601(6), reason: normalized_reason,
                    recovery_source: source, refused_clock_action_id: refused_id }
        )
        existing = TimekeepingClockAction.find_by(company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, action_key: key)
        if existing
          unless existing.action_type == ACTION_TYPE && existing.actor_user_id == ctx[:actor].id &&
              existing.request_fingerprint.is_a?(String) &&
              ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
            raise ConflictError.new("action_key_conflict", "This action key was already used for a different entry.")
          end

          next Result.new(status_code: existing.response_status, payload: existing.outcome_payload, replayed: true)
        end

        now = Time.current.floor(6)
        if parsed_out > now
          raise ValidationError.new("future_recovery_time", "A recorded shift cannot end in the future.")
        end
        if parsed_in < now - MAX_LOOKBACK
          raise ValidationError.new("invalid_recovery_interval", "Record shifts from the last #{MAX_LOOKBACK.in_days.to_i} days here. Older time needs a payroll correction.")
        end
        termination = ctx[:employee].termination_date
        if termination && termination <= PayrollBusinessClock.date_for(parsed_in)
          raise ValidationError.new("employee_terminated", "This worker was not employed on that date.")
        end

        refused_action = validate_refused_action!(ctx, refused_id, clocked_in_at: parsed_in)

        overlapping = ctx[:subject].shifts.where(company_id: ctx[:company].id)
          .overlapping_raw_or_effective_interval(parsed_in, parsed_out)
          .order(:id)
          .first
        if overlapping
          # Name the shift only when this reviewer could open it in review.
          accessible = Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
            shift: overlapping, assigned_group_ids: ctx[:assigned_group_ids]
          )
          raise ConflictError.new(
            "overlapping_shift",
            "This time overlaps a shift the worker already has. Correct that shift in review instead.",
            details: accessible ? { "conflicting_shift_id" => overlapping.id.to_s } : {}
          )
        end

        create_entry!(ctx, key: key, fingerprint: fingerprint, clocked_in_at: parsed_in, clocked_out_at: parsed_out,
          reason: normalized_reason, source: source, refused_action: refused_action, now: now)
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      raise unless error.is_a?(ActiveRecord::RecordNotUnique) || error.cause.is_a?(PG::ExclusionViolation)
      if error.message.include?("action_key")
        raise ConflictError.new("action_key_conflict", "This action key was already used. Refresh and try again.")
      end

      raise ConflictError.new("overlapping_shift", "This time overlaps a shift the worker already has. Refresh and try again.")
    end

    private

    def with_locked_context(company:, actor:, employee_id:, clocked_in_at:)
      raise ForbiddenError if Current.view_as_grant.present?
      raise ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      TimekeepingShift.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_organization.id
            raise ForbiddenError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              locked_employee = Employee.lock("FOR SHARE").find_by(id: employee_id, company_id: locked_company.id)
              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).lock("FOR SHARE").load
              raise ForbiddenError unless fresh_actor
              fresh_actor.association(:organization).target = locked_organization if fresh_actor.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor.company_id == locked_company.id

              unless Timekeeping::ShiftReview.can_review_company?(
                user: fresh_actor, company: locked_company, request_method: "POST", action_name: "create_staff_assisted_entry",
                controller_path: "api/v1/admin/timekeeping_team_views"
              )
                raise ForbiddenError.new("review_unauthorized", "You are not authorized to record time for workers in this company.")
              end

              assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: locked_company, actor: fresh_actor, lock: "FOR SHARE")
              if assigned_group_ids.empty?
                raise ForbiddenError.new("reviewer_scope_required", "You are not assigned to any timekeeping review group for this company.")
              end

              raise NotFoundError.new("employee_not_found", "Worker not found.") unless locked_employee

              if EmployeeAccountLink.where(company_id: locked_company.id, employee_id: locked_employee.id, user_id: fresh_actor.id).exists?
                raise ForbiddenError.new("self_review_forbidden", "You cannot record time for yourself. Ask another reviewer.")
              end

              subject = lock_or_create_subject!(locked_company, locked_employee)
              group_id = TimekeepingWorkerAssignment
                .where(company_id: locked_company.id, clock_subject_id: subject.id)
                .where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", clocked_in_at, clocked_in_at)
                .order(version: :desc, assigned_at: :desc, id: :desc)
                .lock("FOR SHARE")
                .pick(:review_group_id)
              unless group_id && assigned_group_ids.include?(group_id)
                raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group for that time.")
              end

              yield(
                company: locked_company,
                activation: activation,
                actor: fresh_actor,
                employee: locked_employee,
                subject: subject,
                review_group_id: group_id,
                assigned_group_ids: assigned_group_ids
              )
            end
          end
        end
      end
    end

    def lock_or_create_subject!(company, employee)
      subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
      return subject if subject

      begin
        TimekeepingClockSubject.transaction(requires_new: true) do
          TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
        end
      rescue ActiveRecord::RecordNotUnique
        nil
      end
      TimekeepingClockSubject.lock("FOR UPDATE").find_by!(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
    end

    # Runs under the worker's TimekeepingClockSubject FOR UPDATE lock, so two
    # reviewers cannot both record work against the same refusal.
    def validate_refused_action!(ctx, refused_id, clocked_in_at:)
      return nil unless refused_id

      action = TimekeepingClockAction.find_by(id: refused_id, company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id)
      unless action && action.outcome_kind == "rejected" && action.action_type == "clock_in" &&
          WINDOW_REFUSAL_CODES.include?(action.outcome_payload&.dig("code"))
        raise ValidationError.new("invalid_refused_clock_action", "That refused clock-in does not belong to this worker.")
      end

      refusal_group_id = TimekeepingWorkerAssignment
        .where(company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id)
        .where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", action.created_at, action.created_at)
        .order(version: :desc, assigned_at: :desc, id: :desc)
        .lock("FOR SHARE")
        .pick(:review_group_id)
      unless refusal_group_id && ctx[:assigned_group_ids].include?(refusal_group_id)
        raise ValidationError.new("invalid_refused_clock_action", "That refused clock-in does not belong to this worker.")
      end

      if (clocked_in_at - action.created_at).abs > REFUSAL_MATCH_WINDOW
        raise ValidationError.new(
          "refused_clock_action_date_mismatch",
          "Recorded start time must be within 24 hours of the refused clock-in. Record unrelated work separately."
        )
      end

      already = TimekeepingRecoveryEvent.where(company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id)
        .where("changes_summary ->> 'refused_clock_action_id' = ?", action.id.to_s)
        .exists?
      if already
        raise ConflictError.new("refused_clock_action_already_recorded", "Work for this refused clock-in was already recorded. Refresh to see it.")
      end

      action
    end

    def create_entry!(ctx, key:, fingerprint:, clocked_in_at:, clocked_out_at:, reason:, source:, refused_action:, now:)
      company = ctx[:company]
      subject = ctx[:subject]
      employee = ctx[:employee]
      actor = ctx[:actor]
      in_calendar = resolve_calendar(company.id, clocked_in_at)
      out_calendar = resolve_calendar(company.id, clocked_out_at)
      computed = Timekeeping::PolicyEvaluator.worked_seconds_for(clocked_in_at: clocked_in_at, clocked_out_at: clocked_out_at, breaks: [])
      evaluation = Timekeeping::Attendance.evaluate_clock_in(company: company, clock_subject: subject, at: clocked_in_at, enforce_window: false)

      shift = TimekeepingShift.create!(
        company: company,
        clock_subject: subject,
        module_switch: ctx[:activation],
        status: "completed",
        entry_source: "manual_recovery",
        timezone: in_calendar[:timezone],
        clocked_in_at: clocked_in_at,
        clocked_out_at: clocked_out_at,
        clock_in_work_date: in_calendar[:work_date],
        clock_out_work_date: out_calendar[:work_date],
        workweek_started_on: in_calendar[:workweek_started_on],
        worked_seconds: computed[:worked_seconds],
        paid_break_seconds: computed[:paid_break_seconds],
        unpaid_break_seconds: computed[:unpaid_break_seconds]
      )

      punch_metadata = { "recovery_source" => source, "reason" => reason, "staff_assisted" => true }
      punch_in = create_punch!(ctx, shift, "clock_in", clocked_in_at, in_calendar, derived_punch_key(key, "in"), punch_metadata)
      punch_out = create_punch!(ctx, shift, "clock_out", clocked_out_at, out_calendar, derived_punch_key(key, "out"), punch_metadata)

      attendance = Timekeeping::Attendance.record!(
        company: company, clock_subject: subject, shift: shift, evaluation: evaluation, capture_channel: "staff_assisted"
      )

      recovery = TimekeepingRecoveryEvent.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        module_switch: ctx[:activation],
        actor_user: actor,
        employee_account_link: nil,
        recovery_kind: "outage_shift",
        recovery_source: source,
        reason: reason,
        occurred_at: now,
        work_date: shift.clock_in_work_date,
        workweek_started_on: shift.workweek_started_on,
        timezone: shift.timezone,
        client_action_key: key,
        changes_summary: {
          "summary" => "Staff recorded shift (#{source})",
          "staff_assisted" => true,
          "refused_clock_action_id" => refused_action&.id&.to_s,
          "before" => nil,
          "after" => {
            "status" => "completed",
            "clocked_in_at" => format_instant(shift.clocked_in_at),
            "clocked_out_at" => format_instant(shift.clocked_out_at),
            "worked_seconds" => shift.worked_seconds
          }
        }
      )

      payload = {
        "action" => "staff_assisted_entry",
        "action_key" => key,
        "saved" => true,
        "employee_id" => employee.id,
        "shift" => {
          "id" => shift.id.to_s,
          "status" => shift.status,
          "entry_source" => shift.entry_source,
          "clocked_in_at" => format_instant(shift.clocked_in_at),
          "clocked_out_at" => format_instant(shift.clocked_out_at),
          "clock_in_work_date" => shift.clock_in_work_date.iso8601,
          "worked_seconds" => shift.worked_seconds,
          "punch_ids" => [ punch_in.id.to_s, punch_out.id.to_s ]
        },
        "recovery" => {
          "id" => recovery.id.to_s,
          "recovery_kind" => recovery.recovery_kind,
          "recovery_source" => recovery.recovery_source,
          "reason" => recovery.reason,
          "actor_name" => actor.name.presence || actor.email,
          "refused_clock_action_id" => refused_action&.id&.to_s
        },
        "attendance" => Timekeeping::Attendance.shift_payload(attendance)
      }

      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        punch: nil,
        actor_user: actor,
        employee_account_link: nil,
        capture_channel: CHANNEL,
        action_type: ACTION_TYPE,
        action_key: key,
        request_fingerprint: fingerprint,
        outcome_kind: "succeeded",
        response_status: 201,
        outcome_payload: payload
      )

      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_shift#staff_assisted_entry",
        record_type: "TimekeepingShift",
        record_id: shift.id,
        metadata: {
          shift_id: shift.id,
          clock_subject_id: subject.id,
          employee_id: employee.id,
          recovery_event_id: recovery.id,
          recovery_source: source,
          reason: reason,
          refused_clock_action_id: refused_action&.id,
          review_group_id: ctx[:review_group_id],
          attendance_status: attendance.attendance_status,
          unscheduled_review_required: attendance.unscheduled_review_required
        }
      )

      Result.new(status_code: 201, payload: payload, replayed: false)
    end

    def create_punch!(ctx, shift, punch_type, occurred_at, calendar, action_key, metadata)
      TimekeepingPunch.create!(
        company: ctx[:company],
        clock_subject: ctx[:subject],
        employee: ctx[:employee],
        shift: shift,
        module_switch: ctx[:activation],
        actor_user: ctx[:actor],
        employee_account_link: nil,
        punch_type: punch_type,
        capture_channel: CHANNEL,
        occurred_at: occurred_at,
        work_date: calendar[:work_date],
        workweek_started_on: calendar[:workweek_started_on],
        timezone: calendar[:timezone],
        client_action_key: action_key,
        metadata: metadata
      )
    end

    def resolve_calendar(company_id, instant)
      work_date = PayrollBusinessClock.date_for(instant)
      start_weekday = CompanyWorkweek.for_date(company_id, work_date)&.starts_on_weekday || 0
      {
        timezone: PayrollBusinessClock::TIME_ZONE,
        work_date: work_date,
        workweek_started_on: work_date - ((work_date.wday - start_weekday) % 7)
      }
    end

    # Child punch keys live in an internal namespace containing "/", which
    # client action keys can never contain, so they never collide with one.
    def derived_punch_key(key, suffix)
      "staff-assisted/#{suffix}/#{Digest::SHA256.hexdigest("#{key}/#{suffix}")}"
    end

    def build_fingerprint(company_id:, clock_subject_id:, actor_user_id:, params:)
      payload = { version: 1, channel: "staff_assisted", company_id: company_id, clock_subject_id: clock_subject_id,
                  actor_user_id: actor_user_id, params: params }
      Digest::SHA256.hexdigest(JSON.generate(payload))
    end

    def normalize_action_key!(raw)
      text = raw.to_s.strip
      unless text.match?(Timekeeping::PhoneClock::ACTION_KEY_PATTERN) && text.length <= Timekeeping::PhoneClock::MAX_ACTION_KEY_LENGTH
        raise ValidationError.new("invalid_action_key", "Supply a valid action key.")
      end

      text
    end

    def normalize_reason!(raw)
      text = raw.to_s.strip
      if text.empty? || text.length > Timekeeping::PhoneClock::MAX_REASON_LENGTH
        raise ValidationError.new("invalid_reason", "Give the reason you are recording this time.")
      end

      text
    end

    def parse_positive_id!(raw, code:, message:)
      text = raw.to_s.strip
      raise ValidationError.new(code, message) unless text.match?(Timekeeping::PhoneClock::POSITIVE_ID_PATTERN)

      text.to_i
    end

    def parse_instant!(raw, code:, message:)
      text = raw.to_s.strip
      match = text.match(/\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,6})?)?(Z|([+-])(\d{2}):(\d{2}))\z/)
      raise ValidationError.new(code, message) unless match

      year, month, day, hour, minute = match[1..5].map(&:to_i)
      second = match[6] ? match[6].to_i : 0
      unless Date.valid_date?(year, month, day) && hour.between?(0, 23) && minute.between?(0, 59) && second.between?(0, 59)
        raise ValidationError.new(code, message)
      end

      if match[8]
        tz_hour = match[9].to_i
        tz_minute = match[10].to_i
        raise ValidationError.new(code, message) unless tz_hour.between?(0, 23) && tz_minute.between?(0, 59)
      end

      ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE].iso8601(text).utc.floor(6)
    rescue ArgumentError
      raise ValidationError.new(code, message)
    end

    def format_instant(instant)
      instant&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.iso8601
    end
  end
end
