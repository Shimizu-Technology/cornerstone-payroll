# frozen_string_literal: true

module Timekeeping
  # An authorized reviewer records a completed shift for a worker whose clock
  # action was refused (or who could not clock at all), so known worked time is
  # never lost. The entry is written with the same evidence rows as a worker's
  # own outage recovery (shift, manual-recovery punches, recovery event and
  # clock action), authored by the reviewer with their reason, plus attendance
  # evidence and an audit log row. It then goes through normal shift review.
  # The reviewer can name the shift's site and work category (from the
  # worker's current assignment, as a live clock-in does) and its breaks,
  # which are paid or unpaid by the company's break rules, exactly as a
  # worker's own recovered breaks are.
  #
  # The same reviewer can also punch for a worker live (p2.09): clock them in
  # (#clock_in!) or clock out their open shift at the corrected time they
  # actually stopped (#clock_out!). Each punch is a manual-recovery punch
  # authored by the reviewer with their reason, and the shift is reviewed like
  # any other. A clock-out takes the worker's clock subject and shift FOR
  # UPDATE, so it can't also complete a shift the worker, a kiosk or the
  # 12-hour automatic close already completed. No staff path writes time in a
  # locked period.
  #
  # Lock order matches ShiftReview's reviewer writes and PhoneClock:
  #   Organization (FOR SHARE) -> Company (FOR SHARE)
  #     -> CompanyModuleSwitch (FOR SHARE via ModuleSwitch.with_open!)
  #     -> Employee (FOR SHARE) -> actor User (FOR SHARE)
  #     -> CompanyAssignment + review group reviewer rows (FOR SHARE)
  #     -> TimekeepingClockSubject (FOR UPDATE) -> assignment history (FOR SHARE)
  class StaffAssistedEntry
    include ManagementAudience

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    CHANNEL = "manual_recovery"
    ACTION_TYPE = "manual_recovery"
    MAX_LOOKBACK = 45.days
    REFUSAL_MATCH_WINDOW = 24.hours
    MAX_BREAKS = 10
    SETTLED_RUN_STATUSES = %w[approved committed].freeze
    MAX_RUN_LINEAGE_DEPTH = 5

    Error = Timekeeping::ShiftReview::Error
    ForbiddenError = Timekeeping::ShiftReview::ForbiddenError
    NotFoundError = Timekeeping::ShiftReview::NotFoundError
    ValidationError = Timekeeping::ShiftReview::ValidationError
    ConflictError = Timekeeping::ShiftReview::ConflictError

    Result = Data.define(:status_code, :payload, :replayed)

    # `impersonated` is true for a Clerk "Sign in as" session (an "act"
    # claim); like View As, it can never record time for a worker.
    def record!(company:, actor:, employee_id:, action_key:, clocked_in_at:, clocked_out_at:, reason:, recovery_source:,
      refused_clock_action_id: nil, site_id: nil, work_category_id: nil, assignment_version: nil, breaks: nil,
      impersonated: false)
      refuse_impersonation!(impersonated)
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
      requested_choice = parse_work_choice!(site_id, work_category_id, assignment_version)
      parsed_breaks = parse_breaks!(breaks, parsed_in, parsed_out)

      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: parsed_in) do |ctx|
        fingerprint_params = { clocked_in_at: parsed_in.iso8601(6), clocked_out_at: parsed_out.iso8601(6), reason: normalized_reason,
                               recovery_source: source, refused_clock_action_id: refused_id }
        # Only when present, so entries without them keep their fingerprints.
        fingerprint_params[:work_choice] = requested_choice if requested_choice
        if parsed_breaks.any?
          fingerprint_params[:breaks] = parsed_breaks.map do |brk|
            brk.merge(started_at: brk[:started_at].iso8601(6), ended_at: brk[:ended_at].iso8601(6))
          end
        end
        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: fingerprint_params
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

        Timekeeping::PeriodLocks.assert_unlocked!(company_id: ctx[:company].id, from: PayrollBusinessClock.date_for(parsed_in),
          to: PayrollBusinessClock.date_for(parsed_out), error_class: ConflictError)
        refuse_fenced_dates!(ctx, [ parsed_in, parsed_out ].map { |at| PayrollBusinessClock.date_for(at) }, kind: :open)
        refused_action = validate_refused_action!(ctx, refused_id, clocked_in_at: parsed_in)

        overlapping = ctx[:subject].shifts.where(company_id: ctx[:company].id)
          .overlapping_raw_or_effective_interval(parsed_in, parsed_out)
          .order(:id)
          .first
        if overlapping
          # Name the shift only when this reviewer could open it in review.
          accessible = Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
            shift: overlapping, assigned_group_ids: ctx[:assigned_group_ids], allow_unassigned: client_manager_company_scope?
          )
          raise ConflictError.new(
            "overlapping_shift",
            "This time overlaps a shift the worker already has. Correct that shift in review instead.",
            details: accessible ? { "conflicting_shift_id" => overlapping.id.to_s } : {}
          )
        end

        selection = validate_work_choice!(ctx, requested_choice, at: parsed_in)
        create_entry!(ctx, key: key, fingerprint: fingerprint, clocked_in_at: parsed_in, clocked_out_at: parsed_out,
          reason: normalized_reason, source: source, refused_action: refused_action, now: now,
          selection: selection, parsed_breaks: parsed_breaks)
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      raise unless error.is_a?(ActiveRecord::RecordNotUnique) || error.cause.is_a?(PG::ExclusionViolation)
      if error.message.include?("action_key")
        raise ConflictError.new("action_key_conflict", "This action key was already used. Refresh and try again.")
      end

      raise ConflictError.new("overlapping_shift", "This time overlaps a shift the worker already has. Refresh and try again.")
    end

    # Opens a shift for the worker at `clocked_in_at` (now, or earlier today
    # when they forgot to clock in), authored by the reviewer with a reason.
    def clock_in!(company:, actor:, employee_id:, action_key:, clocked_in_at:, reason:, impersonated: false)
      refuse_impersonation!(impersonated)
      key = normalize_action_key!(action_key)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Choose a worker.")
      parsed_in = parse_instant!(clocked_in_at, code: "invalid_clock_in_time", message: "Enter when the worker started.")
      normalized_reason = normalize_reason!(reason)

      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: parsed_in) do |ctx|
        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: { action: "clock_in", clocked_in_at: parsed_in.iso8601(6), reason: normalized_reason }
        )
        if (replayed = replay_or_conflict!(ctx, key, "clock_in", fingerprint))
          next replayed
        end

        now = Time.current.floor(6)
        raise ValidationError.new("future_clock_time", "A clock-in can't be in the future.") if parsed_in > now
        if parsed_in < now - Timekeeping::PhoneClock::MAX_RECOVERY_SHIFT_SECONDS
          raise ValidationError.new("invalid_clock_in_time", "Clock a worker in from the last 24 hours here. Record older time as a staff entry.")
        end
        termination = ctx[:employee].termination_date
        if termination && termination <= PayrollBusinessClock.date_for(parsed_in)
          raise ValidationError.new("employee_terminated", "This worker was not employed on that date.")
        end
        calendar = resolve_calendar(ctx[:company].id, parsed_in)
        Timekeeping::PeriodLocks.assert_unlocked!(company_id: ctx[:company].id, from: calendar[:work_date], to: [ calendar[:work_date], PayrollBusinessClock.today ].max,
          error_class: ConflictError)
        refuse_fenced_dates!(ctx, [ calendar[:work_date], PayrollBusinessClock.date_for(parsed_in) ], kind: :open)

        subject_shifts = ctx[:subject].shifts.where(company_id: ctx[:company].id)
        if (active = subject_shifts.active.first)
          raise ConflictError.new("already_clocked_in", "This worker is already clocked in. Clock them out first.",
            details: accessible_shift_details(ctx, active))
        end
        if (overlapping = subject_shifts.overlapping_raw_or_effective_interval(parsed_in, nil).order(:id).first)
          raise ConflictError.new("overlapping_shift", "This clock-in overlaps a shift the worker already has. Correct that shift in review instead.",
            details: accessible_shift_details(ctx, overlapping))
        end

        create_clock_in!(ctx, key: key, fingerprint: fingerprint, clocked_in_at: parsed_in, calendar: calendar, reason: normalized_reason)
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      handle_write_conflict!(error)
    end

    # Clocks the worker out of their open shift at `clocked_out_at`: now, or the
    # corrected earlier time they actually stopped. An open break ends then too.
    def clock_out!(company:, actor:, employee_id:, shift_id:, action_key:, clocked_out_at:, reason:, impersonated: false)
      refuse_impersonation!(impersonated)
      key = normalize_action_key!(action_key)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Choose a worker.")
      parsed_shift_id = parse_positive_id!(shift_id, code: "invalid_shift_id", message: "Choose the open shift to clock out.")
      parsed_out = parse_instant!(clocked_out_at, code: "invalid_clock_out_time", message: "Enter when the worker stopped.")
      normalized_reason = normalize_reason!(reason)
      # The shift is read and authorized under the subject and shift locks, by
      # the review group the shift itself records. An unknown shift is
      # reported only to a reviewer assigned to the worker today.
      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: nil) do |ctx|
        shift = ctx[:subject].shifts.where(company_id: ctx[:company].id).lock("FOR UPDATE").find_by(id: parsed_shift_id)
        unless shift
          authorize_worker_group!(ctx[:company], ctx[:subject], ctx[:assigned_group_ids], Time.current)
          raise NotFoundError.new("shift_not_found", "That shift wasn't found for this worker.")
        end
        unless Timekeeping::ShiftReview.shift_accessible_to_reviewer?(shift: shift, assigned_group_ids: ctx[:assigned_group_ids], allow_unassigned: client_manager_company_scope?, lock: "FOR SHARE")
          raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group for that time.")
        end
        ctx = ctx.merge(review_group_id: Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE"))

        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: { action: "clock_out", shift_id: shift.id, clocked_out_at: parsed_out.iso8601(6), reason: normalized_reason }
        )
        if (replayed = replay_or_conflict!(ctx, key, "clock_out", fingerprint))
          next replayed
        end

        unless shift.active?
          auto_closed = TimekeepingShiftAutoClosure.where(company_id: ctx[:company].id, shift_id: shift.id).exists?
          raise ConflictError.new(
            "shift_not_active",
            auto_closed ? "The system already closed this shift after 12 hours. Correct its clock-out in review." : "This shift was already clocked out. Refresh to see it.",
            details: { "shift_id" => shift.id.to_s, "status" => shift.status, "auto_closed" => auto_closed }
          )
        end

        now = Time.current.floor(6)
        raise ValidationError.new("future_clock_time", "A clock-out can't be in the future.") if parsed_out > now
        # A clock-out at the clock-in instant would close a shift of no time at all.
        if parsed_out <= shift.clocked_in_at || parsed_out < Timekeeping::ShiftClosure.earliest_close_at(shift)
          raise ValidationError.new("invalid_clock_out_time", "The clock-out must be after the clock-in, every recorded break and every work category switch.")
        end
        if parsed_out - shift.clocked_in_at > Timekeeping::PhoneClock::MAX_RECOVERY_SHIFT_SECONDS
          raise ValidationError.new("invalid_clock_out_time", "A shift can't be longer than 24 hours. Enter when the worker actually stopped.")
        end
        out_date = PayrollBusinessClock.date_for(parsed_out)
        Timekeeping::PeriodLocks.assert_unlocked!(company_id: ctx[:company].id, from: shift.clock_in_work_date, to: out_date, error_class: ConflictError)
        refuse_finished_payroll!(ctx, from: shift.clock_in_work_date, to: out_date)
        refuse_fenced_dates!(ctx, [ shift.clock_in_work_date, out_date ], kind: :close)
        if (overlapping = Timekeeping::ShiftClosure.overlapping_shift(shift, parsed_out))
          raise ConflictError.new("overlapping_shift", "This clock-out overlaps a shift the worker already has. Correct that shift in review instead.",
            details: accessible_shift_details(ctx, overlapping))
        end

        create_clock_out!(ctx, shift: shift, key: key, fingerprint: fingerprint, clocked_out_at: parsed_out, reason: normalized_reason, now: now)
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      handle_write_conflict!(error)
    end

    # Records the work category switch a worker missed on their open shift
    # (p3.02, #875), at `switched_at` (now, or when they actually changed
    # work), authored by the reviewer with a reason. The shift is read and
    # authorized like a staff clock-out. Staff and, since AP-5, client portal
    # managers of their own company (a client viewer never reaches here), only
    # where clock rules are available; timekeeping.clock_rules is held FOR
    # SHARE right after Phone clock until the switch commits.
    def switch_work_category!(company:, actor:, employee_id:, shift_id:, action_key:, work_category_id:, switched_at:, reason:,
      impersonated: false)
      refuse_impersonation!(impersonated)
      key = normalize_action_key!(action_key)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Choose a worker.")
      parsed_shift_id = parse_positive_id!(shift_id, code: "invalid_shift_id", message: "Choose the open shift.")
      parsed_at = parse_instant!(switched_at, code: "invalid_switch_time", message: "Enter when the worker changed work.")
      normalized_reason = normalize_reason!(reason)
      requested_category = work_category_id.to_s.strip

      raise ModuleSwitch::Off, "Work category switches are off for this company" unless Timekeeping::ClockRules.available?(company)

      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: nil, hold_clock_rules: true) do |ctx|
        shift = ctx[:subject].shifts.where(company_id: ctx[:company].id).lock("FOR UPDATE").find_by(id: parsed_shift_id)
        unless shift
          authorize_worker_group!(ctx[:company], ctx[:subject], ctx[:assigned_group_ids], Time.current)
          raise NotFoundError.new("shift_not_found", "That shift wasn't found for this worker.")
        end
        unless Timekeeping::ShiftReview.shift_accessible_to_reviewer?(shift: shift, assigned_group_ids: ctx[:assigned_group_ids], allow_unassigned: client_manager_company_scope?, lock: "FOR SHARE")
          raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group for that time.")
        end

        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: { action: "switch_work_category", shift_id: shift.id, work_category_id: requested_category,
                    switched_at: parsed_at.iso8601(6), reason: normalized_reason }
        )
        existing = TimekeepingWorkCategorySwitch.find_by(company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, client_action_key: key)
        if existing
          unless existing.capture_channel == CHANNEL && existing.actor_user_id == ctx[:actor].id &&
              ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
            raise ConflictError.new("action_key_conflict", "This action key was already used for a different entry.")
          end

          next Result.new(status_code: 201, payload: switch_payload(existing.shift, existing, ctx), replayed: true)
        end

        raise ValidationError.new("future_switch_time", "A switch can't be in the future.") if parsed_at > Time.current.floor(6)
        refuse_fenced_dates!(ctx, [ shift.clock_in_work_date, PayrollBusinessClock.date_for(parsed_at) ], kind: :open)

        row = Timekeeping::CategorySwitches.record!(
          company: ctx[:company], subject: ctx[:subject], shift: shift, employee: ctx[:employee], work_category_id: requested_category,
          at: parsed_at, channel: CHANNEL, actor: ctx[:actor], key: key, fingerprint: fingerprint, reason: normalized_reason,
          errors: self.class
        )
        Result.new(status_code: 201, payload: switch_payload(shift, row, ctx), replayed: false)
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      raise error unless error.is_a?(ActiveRecord::RecordNotUnique) || error.cause.is_a?(PG::CheckViolation)

      raise ConflictError.new("switch_conflict", "This shift changed while you were switching. Refresh and try again.")
    end

    # Starts a break (rest, unpaid meal, or on-duty meal) on a worker's active
    # shift, authored by an authorized reviewer (staff or client portal manager)
    # with a required reason and idempotent action_key.
    def start_break!(company:, actor:, employee_id:, shift_id:, action_key:, reason:, break_type: nil, started_at: nil,
      notes: nil, impersonated: false, company_break_type_id: nil)
      refuse_impersonation!(impersonated)
      key = normalize_action_key!(action_key)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Choose a worker.")
      parsed_shift_id = parse_positive_id!(shift_id, code: "invalid_shift_id", message: "Choose the open shift.")
      requested_type_id = if blank_input?(company_break_type_id)
        nil
      else
        parse_positive_id!(company_break_type_id, code: "invalid_break_type", message: "Choose a break this company offers.")
      end
      normalized_break_type = break_type.is_a?(String) ? break_type.strip : ""
      normalized_break_type = nil if requested_type_id && normalized_break_type.empty?
      unless normalized_break_type.nil? || TimekeepingBreak::BREAK_TYPES.include?(normalized_break_type)
        raise ValidationError.new("invalid_break_type", "Choose a valid break type: paid_rest, unpaid_meal, or on_duty_meal.")
      end
      parsed_started_at = blank_input?(started_at) ? nil : parse_instant!(started_at, code: "invalid_break_time", message: "Enter when the break started.")
      normalized_reason = normalize_reason!(reason)
      normalized_notes = notes.is_a?(String) ? notes.strip.presence : nil
      if normalized_notes && normalized_notes.length > Timekeeping::PhoneClock::MAX_NOTES_LENGTH
        raise ValidationError.new("invalid_notes", "Notes must be #{Timekeeping::PhoneClock::MAX_NOTES_LENGTH} characters or fewer.")
      end

      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: nil) do |ctx|
        shift = ctx[:subject].shifts.where(company_id: ctx[:company].id).lock("FOR UPDATE").find_by(id: parsed_shift_id)
        unless shift
          authorize_worker_group!(ctx[:company], ctx[:subject], ctx[:assigned_group_ids], Time.current)
          raise NotFoundError.new("shift_not_found", "That shift wasn't found for this worker.")
        end
        unless Timekeeping::ShiftReview.shift_accessible_to_reviewer?(shift: shift, assigned_group_ids: ctx[:assigned_group_ids], allow_unassigned: client_manager_company_scope?, lock: "FOR SHARE")
          raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group for that time.")
        end
        ctx = ctx.merge(review_group_id: Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE"))

        fp_params = {
          action: "break_start",
          shift_id: shift.id,
          break_type: normalized_break_type,
          started_at: parsed_started_at&.iso8601(6),
          reason: normalized_reason
        }
        fp_params[:notes] = normalized_notes if normalized_notes
        fp_params[:company_break_type_id] = requested_type_id if requested_type_id
        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: fp_params
        )
        if (replayed = replay_or_conflict!(ctx, key, "break_start", fingerprint))
          next replayed
        end

        unless shift.active?
          auto_closed = TimekeepingShiftAutoClosure.where(company_id: ctx[:company].id, shift_id: shift.id).exists?
          raise ConflictError.new(
            "shift_not_active",
            auto_closed ? "The system already closed this shift after 12 hours. Correct its breaks in review." : "This shift is no longer active. Refresh to see it.",
            details: { "shift_id" => shift.id.to_s, "status" => shift.status, "auto_closed" => auto_closed }
          )
        end
        if shift.on_break?
          raise ConflictError.new(
            "already_on_break",
            "This worker is already on a break. End the active break first.",
            details: { "shift_id" => shift.id.to_s, "status" => shift.status }
          )
        end

        now = Time.current.floor(6)
        occurred_at = parsed_started_at || now
        raise ValidationError.new("future_break_time", "A break start can't be in the future.") if occurred_at > now
        if occurred_at < shift.clocked_in_at
          raise ValidationError.new("invalid_break_time", "The break start must be after the worker clocked in.")
        end
        if occurred_at - shift.clocked_in_at > Timekeeping::PhoneClock::MAX_RECOVERY_SHIFT_SECONDS
          raise ValidationError.new("invalid_break_time", "A break can't start more than 24 hours after clock-in.")
        end
        start = Timekeeping::BreakTypes.resolve_start!(
          company: ctx[:company], break_type: normalized_break_type, company_break_type_id: requested_type_id,
          policy: Timekeeping::PolicySettings.for(ctx[:company]), error_class: ValidationError
        )

        calendar = resolve_calendar(ctx[:company].id, occurred_at)
        Timekeeping::PeriodLocks.assert_unlocked!(company_id: ctx[:company].id, from: shift.clock_in_work_date, to: calendar[:work_date], error_class: ConflictError)
        refuse_fenced_dates!(ctx, [ shift.clock_in_work_date, calendar[:work_date] ], kind: :open)

        overlapping_break = shift.breaks.where(company_id: ctx[:company].id).not_undone
          .overlapping_interval(occurred_at, nil).first
        if overlapping_break
          raise ConflictError.new("overlapping_break", "This break overlaps an existing break on this shift.")
        end

        create_break_start!(
          ctx,
          shift: shift,
          key: key,
          fingerprint: fingerprint,
          start: start,
          started_at: occurred_at,
          calendar: calendar,
          reason: normalized_reason,
          notes: normalized_notes
        )
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      handle_break_write_conflict!(error)
    end

    # Ends the worker's active break on their open shift, evaluating meal
    # compensation (fully_relieved + the break's recorded minimum) and the
    # long-break pay rule, authored by the reviewer with a required reason and
    # idempotent action_key.
    def end_break!(company:, actor:, employee_id:, shift_id:, action_key:, reason:, ended_at: nil,
      fully_relieved: nil, interrupted: nil, impersonated: false)
      refuse_impersonation!(impersonated)
      key = normalize_action_key!(action_key)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Choose a worker.")
      parsed_shift_id = parse_positive_id!(shift_id, code: "invalid_shift_id", message: "Choose the open shift.")
      parsed_ended_at = blank_input?(ended_at) ? nil : parse_instant!(ended_at, code: "invalid_break_time", message: "Enter when the break ended.")
      normalized_reason = normalize_reason!(reason)
      requested_relief = parse_break_relief!(fully_relieved, interrupted)

      with_locked_context(company: company, actor: actor, employee_id: parsed_employee_id, clocked_in_at: nil) do |ctx|
        shift = ctx[:subject].shifts.where(company_id: ctx[:company].id).lock("FOR UPDATE").find_by(id: parsed_shift_id)
        unless shift
          authorize_worker_group!(ctx[:company], ctx[:subject], ctx[:assigned_group_ids], Time.current)
          raise NotFoundError.new("shift_not_found", "That shift wasn't found for this worker.")
        end
        unless Timekeeping::ShiftReview.shift_accessible_to_reviewer?(shift: shift, assigned_group_ids: ctx[:assigned_group_ids], allow_unassigned: client_manager_company_scope?, lock: "FOR SHARE")
          raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group for that time.")
        end
        ctx = ctx.merge(review_group_id: Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE"))

        fp_params = {
          action: "break_end",
          shift_id: shift.id,
          ended_at: parsed_ended_at&.iso8601(6),
          reason: normalized_reason
        }
        fp_params[:fully_relieved] = requested_relief unless requested_relief.nil?
        fingerprint = build_fingerprint(
          company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, actor_user_id: ctx[:actor].id,
          params: fp_params
        )
        if (replayed = replay_or_conflict!(ctx, key, "break_end", fingerprint))
          next replayed
        end

        unless shift.active?
          auto_closed = TimekeepingShiftAutoClosure.where(company_id: ctx[:company].id, shift_id: shift.id).exists?
          raise ConflictError.new(
            "shift_not_active",
            auto_closed ? "The system already closed this shift after 12 hours. Correct its breaks in review." : "This shift is no longer active. Refresh to see it.",
            details: { "shift_id" => shift.id.to_s, "status" => shift.status, "auto_closed" => auto_closed }
          )
        end

        brk = shift.breaks.where(company_id: ctx[:company].id).active.lock("FOR UPDATE").first
        unless shift.on_break? && brk
          raise ConflictError.new(
            "not_on_break",
            "This worker is not currently on a break. Refresh to see their status.",
            details: { "shift_id" => shift.id.to_s, "status" => shift.status }
          )
        end

        if brk.on_duty_meal? && requested_relief == true
          raise ValidationError.new("invalid_break_relief", "An on-duty meal cannot be marked as fully relieved of duty.")
        end

        now = Time.current.floor(6)
        occurred_at = parsed_ended_at || now
        raise ValidationError.new("future_break_time", "A break end can't be in the future.") if occurred_at > now
        if occurred_at < brk.started_at
          raise ValidationError.new("invalid_break_time", "The break end must be after the break start.")
        end
        if occurred_at - shift.clocked_in_at > Timekeeping::PhoneClock::MAX_RECOVERY_SHIFT_SECONDS
          raise ValidationError.new("invalid_break_time", "A break can't end more than 24 hours after clock-in.")
        end

        calendar = resolve_calendar(ctx[:company].id, occurred_at)
        Timekeeping::PeriodLocks.assert_unlocked!(company_id: ctx[:company].id, from: shift.clock_in_work_date, to: calendar[:work_date], error_class: ConflictError)
        refuse_fenced_dates!(ctx, [ shift.clock_in_work_date, brk.start_work_date, calendar[:work_date] ], kind: :close)

        overlapping_break = shift.breaks.where(company_id: ctx[:company].id).not_undone.where.not(id: brk.id)
          .overlapping_interval(brk.started_at, occurred_at).first
        if overlapping_break
          raise ConflictError.new("overlapping_break", "This break overlaps an existing break on this shift.")
        end

        complete_break_end!(
          ctx,
          shift: shift,
          brk: brk,
          key: key,
          fingerprint: fingerprint,
          ended_at: occurred_at,
          calendar: calendar,
          requested_relief: requested_relief,
          reason: normalized_reason,
          now: now
        )
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      handle_break_write_conflict!(error)
    end

    private

    def switch_payload(shift, row, ctx)
      fresh = TimekeepingShift.where(company_id: shift.company_id, id: shift.id)
        .includes(:breaks, :corrections, :work_category_switches, :work_choice_record).first
      {
        "action" => "staff_assisted_switch_work_category",
        "action_key" => row.client_action_key,
        "saved" => true,
        "employee_id" => ctx[:employee].id,
        "actor_name" => ctx[:actor].name.presence || ctx[:actor].email,
        "switch" => Timekeeping::CategorySwitches.serialize_switch(row, fresh.timezone),
        "work_category" => Timekeeping::CategorySwitches.payload(fresh, now: Time.current)
      }
    end

    # The dated period ownership fence (p3.16, #889): a staff-recorded entry
    # is a native write like a worker's own punch, so it opens only for dates
    # native timekeeping owns right now (a rollback lets a clock-out drain an
    # open native shift). The Company FOR SHARE lock from with_locked_context
    # orders this against a first fence row. A company without a fence is
    # untouched.
    def refuse_fenced_dates!(ctx, work_dates, kind:)
      block = Timekeeping::PeriodOwnershipFence.native_block(company: ctx[:company].id, work_dates: work_dates.compact.uniq, kind: kind)
      raise ConflictError.new(block.code, block.message, details: block.details) if block
    end

    # A real payroll that is approved or finished (committed) and covers any
    # date of the shift. A clock-out dated in one would add hours to a payroll
    # that is already settled, so it is refused in plain words: staff
    # unapprove it or make a payroll correction; others ask whoever runs
    # payroll. Only the regular cycle counts, and only two kinds of run:
    #   - a regular pay run, or the redo that replaced a voided one, settles
    #     the dates for everyone;
    #   - a final paycheck, or its redo, settles them only for a worker it
    #     actually paid (a PayrollItem that wasn't reversed), so one person's
    #     last paycheck never blocks the rest of the team.
    # Voided, comparison (parallel), test-workspace, bonus, off-cycle and
    # supplemental runs never stop a clock-out. Read under the Company FOR
    # SHARE lock taken by with_locked_context; the payroll's own source
    # freshness check still catches a run approved in the same instant.
    def refuse_finished_payroll!(ctx, from:, to:)
      candidates = PayPeriod.where(company_id: ctx[:company].id, status: SETTLED_RUN_STATUSES, cycle: "regular", parallel_run: false,
        test_workspace_role: nil, voided_at: nil, run_purpose: %w[regular final correction])
        .where("correction_status IS NULL OR correction_status = 'correction'")
        .where("start_date <= ? AND end_date >= ?", to, from)
        .order(:start_date, :id)
        .to_a
      run = candidates.find do |row|
        case settled_run_root(ctx[:company].id, row)
        when "regular" then true
        when "final" then paid_on_run?(ctx[:company].id, row, ctx[:employee])
        else false
        end
      end
      return unless run

      dates = format_run_dates(run.start_date, run.end_date)
      state = run.status == "approved" ? "is approved" : "is finished"
      next_step = if supervisor_audience? || client_manager_company_scope?
        "Ask whoever runs your payroll to fix this time."
      elsif run.status == "approved"
        "Unapprove that payroll first, or fix the time with a payroll correction."
      else
        "Fix the time with a payroll correction."
      end
      raise ConflictError.new(
        "payroll_finished",
        "The payroll for #{dates} #{state}, so this shift can't be clocked out here. #{next_step}",
        details: { "pay_period" => { "start_date" => run.start_date.iso8601, "end_date" => run.end_date.iso8601, "status" => run.status } }
      )
    end

    # "regular" or "final": the kind of run at the root of this run's redo
    # chain (a redo walks back through the voided runs it replaced), or nil
    # for anything else. Timekeeping::WorkSummary#regular_lineage? answers
    # the same question for pay period buttons, where final pay never counts.
    def settled_run_root(company_id, run)
      return run.run_purpose.in?(%w[regular final]) ? run.run_purpose : nil unless run.correction_status == "correction"

      source_id = run.source_pay_period_id
      MAX_RUN_LINEAGE_DEPTH.times do
        return nil if source_id.nil?

        row = PayPeriod.where(company_id: company_id, id: source_id).pick(:cycle, :run_purpose, :correction_status, :source_pay_period_id)
        return nil unless row

        cycle, run_purpose, correction_status, parent_id = row
        return nil unless cycle == "regular"
        return (correction_status.in?([ nil, "voided" ]) ? run_purpose : nil) if run_purpose.in?(%w[regular final])
        return nil unless run_purpose == "correction"

        source_id = parent_id
      end
      nil
    end

    # Whether the run paid this worker: a paycheck on it that wasn't reversed.
    def paid_on_run?(company_id, run, employee)
      PayrollItem.where(company_id: company_id, pay_period_id: run.id, employee_id: employee.id, payroll_reversed_at: nil).exists?
    end

    def format_run_dates(start_date, end_date)
      same_year = start_date.year == end_date.year
      "#{start_date.strftime(same_year ? '%b %-d' : '%b %-d, %Y')} to #{end_date.strftime('%b %-d, %Y')}"
    end

    def supervisor_audience?
      @audience == :supervisor
    end

    def self_entry_message
      return "You can't clock yourself out or change your own time here. Ask a manager to do it." if supervisor_audience?

      "You cannot record time for yourself. Ask another reviewer."
    end

    # A supervisor who also works here may have no login link to their own
    # employee record. EmployeeProfileIdentity's strong signals catch it: a
    # link in any status or a confirmed same-person email (own_record?), the
    # same email on the record, or an earlier own-record marker. A name match
    # alone doesn't refuse, so two people who share a name aren't blocked.
    def refuse_unlinked_own_record!(employee, actor)
      return unless EmployeeProfileIdentity.strong_own_record_for_client_managed?(employee, actor)

      raise ForbiddenError.new("self_review_forbidden", self_entry_message)
    rescue EmployeeProfileIdentity::LinkCheckUnavailable
      raise ConflictError.new("identity_check_unavailable", "We couldn't confirm this isn't your own record. Try again in a moment.")
    end

    def refuse_impersonation!(impersonated)
      return unless impersonated || Current.view_as_grant.present?

      raise ForbiddenError.new("impersonation_forbidden", "Exit Sign in as or View As before recording time for workers.")
    end

    def handle_write_conflict!(error)
      raise error unless error.is_a?(ActiveRecord::RecordNotUnique) || error.cause.is_a?(PG::ExclusionViolation)
      if error.message.include?("action_key")
        raise ConflictError.new("action_key_conflict", "This action key was already used. Refresh and try again.")
      end
      if error.message.include?("one_active_per_subject")
        raise ConflictError.new("already_clocked_in", "This worker is already clocked in. Refresh and try again.")
      end

      raise ConflictError.new("overlapping_shift", "This time overlaps a shift the worker already has. Refresh and try again.")
    end

    def handle_break_write_conflict!(error)
      raise error unless error.is_a?(ActiveRecord::RecordNotUnique) || error.cause.is_a?(PG::ExclusionViolation)
      if error.message.include?("action_key") || error.message.include?("scoped_start_key") || error.message.include?("scoped_end_key")
        raise ConflictError.new("action_key_conflict", "This action key was already used. Refresh and try again.")
      end
      if error.message.include?("one_active_per_shift")
        raise ConflictError.new("already_on_break", "This worker is already on a break. Refresh and try again.")
      end

      raise ConflictError.new("overlapping_break", "This break conflicts with an existing break on this shift. Refresh and try again.")
    end

    def create_break_start!(ctx, shift:, key:, fingerprint:, start:, started_at:, calendar:, reason:, notes:)
      break_type = start.break_type
      shift.update!(status: "on_break")
      brk = TimekeepingBreak.create!(
        company: ctx[:company],
        clock_subject: ctx[:subject],
        employee: ctx[:employee],
        shift: shift,
        module_switch: ctx[:activation],
        actor_user: ctx[:actor],
        employee_account_link: nil,
        break_type: break_type,
        minimum_unpaid_meal_seconds: start.minimum_unpaid_meal_seconds,
        company_break_type_id: start.company_break_type_id,
        break_type_label: start.label,
        capture_channel: CHANNEL,
        status: "active",
        started_at: started_at,
        start_work_date: calendar[:work_date],
        workweek_started_on: calendar[:workweek_started_on],
        timezone: calendar[:timezone],
        fully_relieved: break_type == "on_duty_meal" ? false : nil,
        paid: true,
        qualifying_unpaid_meal: false,
        notes: notes,
        start_action_key: key,
        metadata: { "staff_assisted" => true, "reason" => reason }
      )
      payload = {
        "action" => "staff_assisted_break_start",
        "action_key" => key,
        "saved" => true,
        "employee_id" => ctx[:employee].id,
        "reason" => reason,
        "actor_name" => ctx[:actor].name.presence || ctx[:actor].email,
        "break" => serialize_break(brk),
        "shift" => punch_shift_payload(shift, shift.punches.where(company_id: shift.company_id).order(:occurred_at, :id).to_a)
      }
      record_break_action!(
        ctx,
        shift: shift,
        brk: brk,
        action_type: "break_start",
        key: key,
        fingerprint: fingerprint,
        payload: payload,
        status: 201,
        audit_action: "timekeeping_shift#staff_assisted_break_start",
        audit_metadata: { break_type: brk.break_type, started_at: started_at.iso8601(6), reason: reason }
      )
    end

    def complete_break_end!(ctx, shift:, brk:, key:, fingerprint:, ended_at:, calendar:, requested_relief:, reason:, now:)
      policy = Timekeeping::PolicySettings.for(ctx[:company])
      rule, relief, comp = Timekeeping::MealReliefPolicy.evaluate(
        policy: policy,
        break_type: brk.break_type,
        started_at: brk.started_at,
        ended_at: ended_at,
        requested_relief: requested_relief,
        worker_answer: nil,
        minimum_unpaid_meal_seconds: brk.minimum_unpaid_meal_seconds,
        break_id: brk.id
      )
      brk.update!(
        status: "completed",
        ended_at: ended_at,
        end_work_date: calendar[:work_date],
        duration_seconds: comp[:duration_seconds],
        fully_relieved: comp[:fully_relieved],
        paid: comp[:paid],
        qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
        end_action_key: key,
        end_capture_channel: CHANNEL,
        **relief.attributes
      )
      reviews = []
      if rule[:long]
        reviews << Timekeeping::LongBreakRule.record_review!(
          brk: brk,
          exception: rule[:exception],
          recorded_at: now,
          client_action_key: derived_punch_key(key, "lbr"),
          channel: { capture_channel: CHANNEL, actor_user: ctx[:actor], employee_account_link: nil }
        )
      end

      completed_breaks = shift.breaks.where(company_id: ctx[:company].id).completed.chronological.to_a
      totals = Timekeeping::PolicyEvaluator.break_totals(completed_breaks)
      shift.update!(
        status: "working",
        paid_break_seconds: totals.fetch("paid_break_seconds"),
        unpaid_break_seconds: totals.fetch("unpaid_break_seconds")
      )

      payload = {
        "action" => "staff_assisted_break_end",
        "action_key" => key,
        "saved" => true,
        "employee_id" => ctx[:employee].id,
        "reason" => reason,
        "actor_name" => ctx[:actor].name.presence || ctx[:actor].email,
        "break" => serialize_break(brk),
        "shift" => punch_shift_payload(shift, shift.punches.where(company_id: shift.company_id).order(:occurred_at, :id).to_a),
        "review_exceptions" => reviews.map { |exception| Timekeeping::ReviewExceptions.serialize_reference(exception) }
      }
      record_break_action!(
        ctx,
        shift: shift,
        brk: brk,
        action_type: "break_end",
        key: key,
        fingerprint: fingerprint,
        payload: payload,
        status: 200,
        audit_action: "timekeeping_shift#staff_assisted_break_end",
        audit_metadata: {
          break_type: brk.break_type,
          ended_at: ended_at.iso8601(6),
          duration_seconds: brk.duration_seconds,
          fully_relieved: brk.fully_relieved,
          paid: brk.paid,
          qualifying_unpaid_meal: brk.qualifying_unpaid_meal,
          reason: reason
        }
      )
    end

    def serialize_break(brk)
      {
        "id" => brk.id.to_s,
        "break_type" => brk.break_type,
        "status" => brk.status,
        "started_at" => format_instant(brk.started_at),
        "ended_at" => format_instant(brk.ended_at),
        "duration_seconds" => brk.duration_seconds,
        "fully_relieved" => brk.fully_relieved,
        "paid" => brk.paid,
        "qualifying_unpaid_meal" => brk.qualifying_unpaid_meal
      }
    end

    def record_break_action!(ctx, shift:, brk:, action_type:, key:, fingerprint:, payload:, status:, audit_action:, audit_metadata:)
      TimekeepingClockAction.create!(
        company: ctx[:company], clock_subject: ctx[:subject], employee: ctx[:employee], shift: shift, punch: nil, actor_user: ctx[:actor],
        employee_account_link: nil, capture_channel: CHANNEL, action_type: action_type, action_key: key, request_fingerprint: fingerprint,
        outcome_kind: "succeeded", response_status: status, outcome_payload: payload
      )
      AuditLog.record!(
        user: ctx[:actor], organization_id: ctx[:company].organization_id, company_id: ctx[:company].id, action: audit_action,
        record_type: "TimekeepingShift", record_id: shift.id,
        metadata: { shift_id: shift.id, break_id: brk.id, clock_subject_id: ctx[:subject].id, employee_id: ctx[:employee].id,
                    review_group_id: ctx[:review_group_id] }.merge(audit_metadata)
      )
      Result.new(status_code: status, payload: payload, replayed: false)
    end

    def replay_or_conflict!(ctx, key, action_type, fingerprint)
      existing = TimekeepingClockAction.find_by(company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id, action_key: key)
      return nil unless existing

      unless existing.action_type == action_type && existing.capture_channel == CHANNEL && existing.actor_user_id == ctx[:actor].id &&
          existing.request_fingerprint.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
        raise ConflictError.new("action_key_conflict", "This action key was already used for a different entry.")
      end

      Result.new(status_code: existing.response_status, payload: existing.outcome_payload, replayed: true)
    end

    # Name another shift only when this reviewer could open it in review.
    def accessible_shift_details(ctx, shift)
      accessible = Timekeeping::ShiftReview.shift_accessible_to_reviewer?(shift: shift, assigned_group_ids: ctx[:assigned_group_ids], allow_unassigned: client_manager_company_scope?)
      accessible ? { "conflicting_shift_id" => shift.id.to_s } : {}
    end

    def create_clock_in!(ctx, key:, fingerprint:, clocked_in_at:, calendar:, reason:)
      company = ctx[:company]
      subject = ctx[:subject]
      evaluation = Timekeeping::Attendance.evaluate_clock_in(company: company, clock_subject: subject, at: clocked_in_at, enforce_window: false)
      shift = TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: ctx[:activation], status: "working", entry_source: "manual_recovery",
        timezone: calendar[:timezone], clocked_in_at: clocked_in_at, clock_in_work_date: calendar[:work_date],
        workweek_started_on: calendar[:workweek_started_on]
      )
      # A punch made by a clock action carries that action's key.
      punch = create_punch!(ctx, shift, "clock_in", clocked_in_at, calendar, key,
        { "staff_assisted" => true, "reason" => reason })
      attendance = Timekeeping::Attendance.record!(
        company: company, clock_subject: subject, shift: shift, evaluation: evaluation, capture_channel: "staff_assisted"
      )
      payload = {
        "action" => "staff_assisted_clock_in",
        "action_key" => key,
        "saved" => true,
        "employee_id" => ctx[:employee].id,
        "reason" => reason,
        "actor_name" => ctx[:actor].name.presence || ctx[:actor].email,
        "shift" => punch_shift_payload(shift, [ punch ]),
        "attendance" => Timekeeping::Attendance.shift_payload(attendance)
      }
      record_punch_action!(ctx, shift: shift, punch: punch, action_type: "clock_in", key: key, fingerprint: fingerprint, payload: payload,
        status: 201, audit_action: "timekeeping_shift#staff_assisted_clock_in",
        audit_metadata: { clocked_in_at: clocked_in_at.iso8601(6), reason: reason, attendance_status: attendance.attendance_status })
    end

    def create_clock_out!(ctx, shift:, key:, fingerprint:, clocked_out_at:, reason:, now:)
      prior_status = shift.status
      closed = Timekeeping::ShiftClosure.close!(
        shift: shift, clocked_out_at: clocked_out_at, break_end_key: derived_punch_key(key, "break"),
        policy: Timekeeping::PolicySettings.for(ctx[:company]),
        review_channel: { capture_channel: "manual_recovery", actor_user: ctx[:actor] }
      )
      corrected = (now - clocked_out_at) > 60
      punch = create_punch!(ctx, shift, "clock_out", clocked_out_at, closed[:calendar], key,
        { "staff_assisted" => true, "reason" => reason, "corrected" => corrected })
      recovery = TimekeepingRecoveryEvent.create!(
        company: ctx[:company], clock_subject: ctx[:subject], employee: ctx[:employee], shift: shift, module_switch: ctx[:activation],
        actor_user: ctx[:actor], employee_account_link: nil, recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
        reason: reason, occurred_at: now, work_date: shift.clock_in_work_date, workweek_started_on: shift.workweek_started_on,
        timezone: shift.timezone, client_action_key: key,
        changes_summary: {
          "summary" => "#{supervisor_audience? ? 'Supervisor' : 'Staff'} clocked the worker out#{' at a corrected time' if corrected}",
          "staff_assisted" => true,
          "before" => { "status" => prior_status, "clocked_out_at" => nil },
          "after" => {
            "status" => "completed",
            "clocked_out_at" => format_instant(shift.clocked_out_at),
            "worked_seconds" => shift.worked_seconds,
            "closed_break_id" => closed[:closed_break]&.id&.to_s
          }
        }
      )
      payload = {
        "action" => "staff_assisted_clock_out",
        "action_key" => key,
        "saved" => true,
        "employee_id" => ctx[:employee].id,
        "reason" => reason,
        "corrected" => corrected,
        "actor_name" => ctx[:actor].name.presence || ctx[:actor].email,
        "shift" => punch_shift_payload(shift, shift.punches.where(company_id: shift.company_id).order(:occurred_at, :id).to_a),
        "recovery" => { "id" => recovery.id.to_s, "recovery_kind" => recovery.recovery_kind, "reason" => recovery.reason }
      }
      record_punch_action!(ctx, shift: shift, punch: punch, action_type: "clock_out", key: key, fingerprint: fingerprint, payload: payload,
        status: 200, audit_action: "timekeeping_shift#staff_assisted_clock_out",
        audit_metadata: { clocked_out_at: clocked_out_at.iso8601(6), corrected: corrected, reason: reason, recovery_event_id: recovery.id,
                          closed_break_id: closed[:closed_break]&.id, worked_seconds: shift.worked_seconds })
    end

    def punch_shift_payload(shift, punches)
      {
        "id" => shift.id.to_s,
        "status" => shift.status,
        "entry_source" => shift.entry_source,
        "clocked_in_at" => format_instant(shift.clocked_in_at),
        "clocked_out_at" => format_instant(shift.clocked_out_at),
        "clock_in_work_date" => shift.clock_in_work_date.iso8601,
        "worked_seconds" => shift.worked_seconds,
        "punch_ids" => punches.map { |punch| punch.id.to_s }
      }
    end

    def record_punch_action!(ctx, shift:, punch:, action_type:, key:, fingerprint:, payload:, status:, audit_action:, audit_metadata:)
      TimekeepingClockAction.create!(
        company: ctx[:company], clock_subject: ctx[:subject], employee: ctx[:employee], shift: shift, punch: punch, actor_user: ctx[:actor],
        employee_account_link: nil, capture_channel: CHANNEL, action_type: action_type, action_key: key, request_fingerprint: fingerprint,
        outcome_kind: "succeeded", response_status: status, outcome_payload: payload
      )
      AuditLog.record!(
        user: ctx[:actor], organization_id: ctx[:company].organization_id, company_id: ctx[:company].id, action: audit_action,
        record_type: "TimekeepingShift", record_id: shift.id,
        metadata: { shift_id: shift.id, clock_subject_id: ctx[:subject].id, employee_id: ctx[:employee].id, punch_id: punch.id,
                    review_group_id: ctx[:review_group_id] }.merge(audit_metadata)
      )
      Result.new(status_code: status, payload: payload, replayed: false)
    end

    # hold_clock_rules: also holds the open timekeeping.clock_rules switch
    # (FOR SHARE) right after Phone clock, before any worker lock; raises
    # ModuleSwitch::Off when the company isn't opted in.
    def with_locked_context(company:, actor:, employee_id:, clocked_in_at:, hold_clock_rules: false)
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
              if hold_clock_rules && !(Timekeeping::ClockRules.available?(locked_company) && Timekeeping::ClockRules.hold_opt_in?(locked_company))
                raise ModuleSwitch::Off, "Work category switches are off for this company"
              end
              locked_employee = Employee.lock("FOR SHARE").find_by(id: employee_id, company_id: locked_company.id)
              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).lock("FOR SHARE").load
              raise ForbiddenError unless fresh_actor
              fresh_actor.association(:organization).target = locked_organization if fresh_actor.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor.company_id == locked_company.id

              unless Timekeeping::ShiftReview.can_review_company?(
                audience: @audience,
                user: fresh_actor, company: locked_company, request_method: "POST", action_name: "create_staff_assisted_entry",
                controller_path: "api/v1/admin/timekeeping_team_views"
              )
                raise ForbiddenError.new("review_unauthorized", "You are not authorized to record time for workers in this company.")
              end

              assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(audience: @audience, company: locked_company, actor: fresh_actor, lock: "FOR SHARE")
              if assigned_group_ids.empty? && !client_manager_company_scope?
                raise ForbiddenError.new("reviewer_scope_required", "You are not assigned to any timekeeping review group for this company.")
              end

              raise NotFoundError.new("employee_not_found", "Worker not found.") unless locked_employee

              if EmployeeAccountLink.where(company_id: locked_company.id, employee_id: locked_employee.id, user_id: fresh_actor.id).exists?
                raise ForbiddenError.new("self_review_forbidden", self_entry_message)
              end
              refuse_unlinked_own_record!(locked_employee, fresh_actor) if supervisor_audience?

              subject = lock_or_create_subject!(locked_company, locked_employee)
              group_id = clocked_in_at && authorize_worker_group!(locked_company, subject, assigned_group_ids, clocked_in_at)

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

    # The review group the worker was assigned to at `at`, which the reviewer
    # must hold. Reads the assignment under a FOR SHARE lock.
    def authorize_worker_group!(company, subject, assigned_group_ids, at)
      group_id = TimekeepingWorkerAssignment
        .where(company_id: company.id, clock_subject_id: subject.id)
        .where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", at, at)
        .order(version: :desc, assigned_at: :desc, id: :desc)
        .lock("FOR SHARE")
        .pick(:review_group_id)
      unless client_manager_company_scope? || (group_id && assigned_group_ids.include?(group_id))
        raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to this worker's review group for that time.")
      end

      group_id
    end

    def lock_or_create_subject!(company, employee)
      subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
      return subject if subject

      Timekeeping::GoLiveGuard.refuse_new_subject!(company, error_class: ConflictError)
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
          Timekeeping::TeamActivity.refusal_codes(ctx[:company]).include?(action.outcome_payload&.dig("code"))
        raise ValidationError.new("invalid_refused_clock_action", "That refused clock-in does not belong to this worker.")
      end

      refusal_group_id = TimekeepingWorkerAssignment
        .where(company_id: ctx[:company].id, clock_subject_id: ctx[:subject].id)
        .where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", action.created_at, action.created_at)
        .order(version: :desc, assigned_at: :desc, id: :desc)
        .lock("FOR SHARE")
        .pick(:review_group_id)
      unless client_manager_company_scope? || (refusal_group_id && ctx[:assigned_group_ids].include?(refusal_group_id))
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

    def create_entry!(ctx, key:, fingerprint:, clocked_in_at:, clocked_out_at:, reason:, source:, refused_action:, now:,
      selection: nil, parsed_breaks: [])
      company = ctx[:company]
      subject = ctx[:subject]
      employee = ctx[:employee]
      actor = ctx[:actor]
      in_calendar = resolve_calendar(company.id, clocked_in_at)
      out_calendar = resolve_calendar(company.id, clocked_out_at)
      # The long-break rule and the meal rule decide each break's pay before
      # the shift totals, as for a worker's recovered breaks.
      policy = Timekeeping::PolicySettings.for(company)
      break_plans = parsed_breaks.map do |item|
        rule, relief, comp = Timekeeping::MealReliefPolicy.evaluate(policy: policy, break_type: item[:break_type],
          started_at: item[:started_at], ended_at: item[:ended_at], requested_relief: item[:fully_relieved],
          worker_answer: nil, minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS)
        { item: item, rule: rule, relief: relief, comp: comp }
      end
      simulated_breaks = break_plans.map do |plan|
        TimekeepingBreak.new(break_type: plan[:item][:break_type], minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS,
          status: "completed", started_at: plan[:item][:started_at], ended_at: plan[:item][:ended_at],
          duration_seconds: plan[:comp][:duration_seconds], fully_relieved: plan[:comp][:fully_relieved],
          paid: plan[:comp][:paid], qualifying_unpaid_meal: plan[:comp][:qualifying_unpaid_meal])
      end
      computed = Timekeeping::PolicyEvaluator.worked_seconds_for(clocked_in_at: clocked_in_at, clocked_out_at: clocked_out_at,
        breaks: simulated_breaks)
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
      work_choice = if selection
        Timekeeping::Assignments.record_recovered_choice!(selection: selection, shift: shift, punch: punch_in,
          activation: ctx[:activation])
      end
      created_breaks, reviews = create_breaks!(ctx, shift, break_plans, key: key, policy: policy, now: now)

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
            "worked_seconds" => shift.worked_seconds,
            "paid_break_seconds" => shift.paid_break_seconds,
            "unpaid_break_seconds" => shift.unpaid_break_seconds,
            "break_count" => created_breaks.length,
            "site_id" => work_choice&.site_id&.to_s,
            "work_category_id" => work_choice&.work_category_id&.to_s
          }.compact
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
          "paid_break_seconds" => shift.paid_break_seconds,
          "unpaid_break_seconds" => shift.unpaid_break_seconds,
          "punch_ids" => [ punch_in.id.to_s, punch_out.id.to_s ],
          "breaks" => created_breaks.map do |brk|
            { "id" => brk.id.to_s, "break_type" => brk.break_type, "started_at" => format_instant(brk.started_at),
              "ended_at" => format_instant(brk.ended_at), "duration_seconds" => brk.duration_seconds,
              "fully_relieved" => brk.fully_relieved, "paid" => brk.paid, "qualifying_unpaid_meal" => brk.qualifying_unpaid_meal }
          end,
          "work_choice" => work_choice && Timekeeping::Assignments.serialize_shift_work_choice(work_choice)
        },
        "review_exceptions" => reviews.map { |exception| Timekeeping::ReviewExceptions.serialize_reference(exception) },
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
          unscheduled_review_required: attendance.unscheduled_review_required,
          break_count: created_breaks.length,
          site_id: work_choice&.site_id,
          work_category_id: work_choice&.work_category_id
        }
      )

      Result.new(status_code: 201, payload: payload, replayed: false)
    end

    def create_breaks!(ctx, shift, break_plans, key:, policy:, now:)
      reviews = []
      created = break_plans.each_with_index.map do |plan, index|
        item = plan[:item]
        start_calendar = resolve_calendar(ctx[:company].id, item[:started_at])
        end_calendar = resolve_calendar(ctx[:company].id, item[:ended_at])
        brk = TimekeepingBreak.create!(
          company: ctx[:company], clock_subject: ctx[:subject], employee: ctx[:employee], shift: shift,
          module_switch: ctx[:activation], actor_user: ctx[:actor], employee_account_link: nil,
          break_type: item[:break_type], minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS,
          capture_channel: CHANNEL, status: "completed", started_at: item[:started_at], ended_at: item[:ended_at],
          start_work_date: start_calendar[:work_date], end_work_date: end_calendar[:work_date],
          workweek_started_on: start_calendar[:workweek_started_on], timezone: start_calendar[:timezone],
          duration_seconds: plan[:comp][:duration_seconds], fully_relieved: plan[:comp][:fully_relieved],
          paid: plan[:comp][:paid], qualifying_unpaid_meal: plan[:comp][:qualifying_unpaid_meal], notes: item[:notes],
          start_action_key: derived_punch_key(key, "bs#{index}"), end_action_key: derived_punch_key(key, "be#{index}"),
          end_capture_channel: CHANNEL, metadata: { "staff_assisted" => true }, **plan[:relief].attributes
        )
        if plan[:rule][:long]
          reviews << Timekeeping::LongBreakRule.record_review!(brk: brk, exception: plan[:rule][:exception], recorded_at: now,
            client_action_key: derived_punch_key(key, "lbr#{index}"),
            channel: { capture_channel: CHANNEL, actor_user: ctx[:actor], employee_account_link: nil })
        end
        brk
      end
      [ created, reviews ]
    end

    def parse_work_choice!(site_id, work_category_id, assignment_version)
      return nil if [ site_id, work_category_id, assignment_version ].all? { |value| blank_input?(value) }
      if blank_input?(site_id) || blank_input?(work_category_id)
        raise ValidationError.new("incomplete_work_choice", "Choose both an assigned site and a work category, or leave both blank.")
      end

      version = unless blank_input?(assignment_version)
        parse_positive_id!(assignment_version, code: "invalid_assignment_version", message: "Supply a valid assignment version.")
      end
      {
        site_id: parse_positive_id!(site_id, code: "invalid_site", message: "Choose a valid assigned site."),
        work_category_id: parse_positive_id!(work_category_id, code: "invalid_work_category", message: "Choose a valid assigned work category."),
        assignment_version: version
      }
    end

    def blank_input?(value)
      value.nil? || (value.is_a?(String) && value.strip.empty?)
    end

    # The assignment in force when the work began must hold the site and
    # category, both still active and in this company; that is also the
    # assignment whose review group authorized the reviewer. Runs under the
    # clock subject lock.
    def validate_work_choice!(ctx, requested, at:)
      return nil if requested.nil?

      Timekeeping::Assignments.validate_selection!(company: ctx[:company], clock_subject: ctx[:subject],
        site_id: requested[:site_id], work_category_id: requested[:work_category_id],
        expected_assignment_version: requested[:assignment_version], at: at)
    rescue Timekeeping::Assignments::ConflictError => error
      raise ConflictError.new(error.code, error.message, details: error.details)
    rescue Timekeeping::Assignments::ValidationError => error
      raise ValidationError.new(error.code, error.message, details: error.details)
    end

    def parse_breaks!(raw, shift_in, shift_out)
      return [] if raw.nil?

      raise ValidationError.new("invalid_breaks", "Breaks must be a list.") unless raw.is_a?(Array)
      raise ValidationError.new("invalid_breaks", "Record at most #{MAX_BREAKS} breaks for one shift.") if raw.length > MAX_BREAKS

      parsed = raw.map do |item|
        item = item.to_unsafe_h if item.respond_to?(:to_unsafe_h)
        raise ValidationError.new("invalid_breaks", "Each break must be an object.") unless item.is_a?(Hash)

        item = item.stringify_keys
        break_type = item["break_type"].is_a?(String) ? item["break_type"].strip : ""
        unless TimekeepingBreak::BREAK_TYPES.include?(break_type)
          raise ValidationError.new("invalid_break_type", "Choose a valid break type: paid_rest, unpaid_meal, or on_duty_meal.")
        end
        started_at = parse_instant!(item["started_at"], code: "invalid_break_time", message: "Enter when the break started.")
        ended_at = parse_instant!(item["ended_at"], code: "invalid_break_time", message: "Enter when the break ended.")
        raise ValidationError.new("invalid_break_time", "A break must end after it starts.") unless ended_at > started_at

        relief = parse_break_relief!(item["fully_relieved"], item["interrupted"])
        if break_type == "on_duty_meal" && relief == true
          raise ValidationError.new("invalid_break_relief", "An on-duty meal cannot be marked as fully relieved of duty.")
        end
        notes = item["notes"].is_a?(String) ? item["notes"].strip.presence : nil
        if notes && notes.length > Timekeeping::PhoneClock::MAX_NOTES_LENGTH
          raise ValidationError.new("invalid_notes", "Notes must be #{Timekeeping::PhoneClock::MAX_NOTES_LENGTH} characters or fewer.")
        end

        { break_type: break_type, started_at: started_at, ended_at: ended_at, fully_relieved: relief, notes: notes }
      end.sort_by { |brk| [ brk[:started_at], brk[:ended_at] ] }

      previous_end = nil
      parsed.each do |brk|
        if brk[:started_at] < shift_in || brk[:ended_at] > shift_out
          raise ValidationError.new("invalid_break_time", "Breaks must fall within the recorded shift.")
        end
        raise ValidationError.new("overlapping_break", "Breaks cannot overlap each other.") if previous_end && brk[:started_at] < previous_end

        previous_end = brk[:ended_at]
      end
      parsed
    end

    # true or false when the reviewer knows; nil (not sure) keeps a meal paid.
    # An interrupted meal was not fully relieved.
    def parse_break_relief!(fully_relieved, interrupted)
      relieved = strict_boolean!(fully_relieved)
      interrupted = strict_boolean!(interrupted)
      if relieved == true && interrupted == true
        raise ValidationError.new("invalid_break_relief", "A break cannot be both interrupted and fully relieved of duty.")
      end
      return false if interrupted == true

      relieved
    end

    def strict_boolean!(raw)
      return raw if raw.nil? || raw == true || raw == false
      return true if raw == "true"
      return false if raw == "false"

      raise ValidationError.new("invalid_break_relief", "Answer whether the worker was fully relieved with true or false.")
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
