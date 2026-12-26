# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  class PhoneClock
    SWITCH_KEY = "timekeeping.phone_clock"
    RECENT_SHIFTS_LIMIT = 20
    MAX_ACTION_KEY_LENGTH = 128
    MAX_NOTES_LENGTH = 500
    MAX_REASON_LENGTH = 1000
    MAX_RECOVERY_SHIFT_SECONDS = 24 * 3600
    # Undo right after a break start voids it. The database allows 30 s; this
    # leaves room for a slow request (kiosk: Kiosk::UNDO_WINDOW_SECONDS).
    BREAK_START_UNDO_SECONDS = 25
    COMPLETED_WORK_ENTRY = "completed_work"
    COMPLETED_WORK_DEFAULT_REASON = "Logged completed work after finishing."
    ACTION_KEY_PATTERN = /\A[A-Za-z0-9._:-]{1,128}\z/
    POSITIVE_ID_PATTERN = /\A[1-9]\d{0,18}\z/
    LOCATION_BLOCK_CODES = {
      "outside" => "location_outside_site",
      "refused" => "location_refused",
      "unavailable" => "location_unavailable"
    }.freeze

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    class AuthorizationError < Error
      def initialize(code = "clock_unavailable", message = "Clock access is unavailable.", status: :not_found)
        super(code, message, status: status)
      end
    end

    class ForbiddenError < AuthorizationError
      def initialize(code = "attestation_unauthorized", message = "You are not authorized to perform this timekeeping action.")
        super(code, message, status: :forbidden)
      end
    end

    class SessionFencedError < Error
      def initialize(code = EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:code),
                     message = EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:error))
        super(code, message, status: :unauthorized)
      end
    end

    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    Result = Data.define(:status_code, :payload, :replayed)

    class << self
      def can_view?(link:, user:, impersonated: false, company: nil, employee: nil, check_switch: true, retire_windows: true, now: Time.current)
        return false if impersonated || Current.view_as_grant.present?
        return false unless worker_session_eligible?(
          link: link,
          user: user,
          company: company,
          employee: employee,
          require_active_link: false,
          retire_windows: retire_windows,
          now: now
        )

        target_company = company || link.company
        !check_switch || ModuleSwitch.on?(target_company, SWITCH_KEY)
      end

      def can_clock?(link:, user:, impersonated: false, company: nil, employee: nil, check_switch: true, retire_windows: true, now: Time.current)
        return false if impersonated || Current.view_as_grant.present?
        return false unless worker_session_eligible?(
          link: link,
          user: user,
          company: company,
          employee: employee,
          require_active_link: true,
          retire_windows: retire_windows,
          now: now
        )

        target_company = company || link.company
        !check_switch || ModuleSwitch.on?(target_company, SWITCH_KEY)
      end

      def attest_exception!(
        company:, actor:, shift_id:, exception_type:, action_key:, reason:, evidence_summary:,
        work_date: nil, related_shift_id: nil, expected_revision_token: nil,
        controller_path: "api/v1/admin/timekeeping_exception_attestations", action_name: "create"
      )
        raise ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

        helper = new(context: Data.define(:company, :employee).new(company: company, employee: nil), actor: actor)
        helper.send(
          :perform_employer_attestation!,
          shift_id: shift_id,
          exception_type: exception_type,
          action_key: action_key,
          reason: reason,
          evidence_summary: evidence_summary,
          work_date: work_date,
          related_shift_id: related_shift_id,
          expected_revision_token: expected_revision_token,
          controller_path: controller_path,
          action_name: action_name
        )
      end

      private

      def worker_session_eligible?(link:, user:, company:, employee:, require_active_link:, retire_windows:, now: Time.current)
        return false unless link.is_a?(EmployeeAccountLink) && user.is_a?(User)
        return false unless user.active? && user.payroll_access_allowed?(deactivate_closed_practice: false)
        return false unless link.user_id == user.id
        return false if link.activation_locked?(now)

        target_company = company || link.company
        target_employee = employee || link.employee
        return false unless target_company && target_employee
        return false unless link.company_id == target_company.id && link.employee_id == target_employee.id &&
          target_employee.company_id == target_company.id
        return false unless EmployeeAccountLink.portal_enabled_for?(
          target_company,
          retire_windows: retire_windows,
          on: PayrollBusinessClock.date_for(now)
        )

        if require_active_link
          return false unless link.active? && target_employee.active?
          return false if target_employee.termination_date.present? && target_employee.termination_date <= PayrollBusinessClock.date_for(now)
        else
          eligible_link = link.active? || (link.former? && link.former_access_until.present? && link.former_access_until > now)
          return false unless eligible_link
        end

        true
      end
    end

    def initialize(context:, actor:, link: nil, azp: nil, origin: nil, impersonated: false,
                   verified_session: nil, verified_assisted_fence_generation: nil, now: nil)
      @context = context
      @company = context.company
      @employee = context.employee
      @actor = actor
      @link = link || (context if context.is_a?(EmployeeAccountLink))
      @azp = azp
      @origin = origin
      @impersonated = impersonated
      @verified_session = verified_session
      @verified_assisted_fence_generation = verified_assisted_fence_generation
      @now = now
    end

    def status_payload
      raise AuthorizationError unless self.class.can_view?(
        link: link,
        user: actor,
        impersonated: impersonated,
        company: company,
        employee: employee,
        check_switch: false
      )
      raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, SWITCH_KEY)

      with_consistent_read_snapshot do
        now = Time.current
        calendar = resolve_calendar(company.id, now)
        subject = TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
        snapshot = []
        related_context = []

        if subject
          shifts = subject.shifts.not_undone.where(company_id: company.id)
          recent_ids = shifts.recent_first.limit(RECENT_SHIFTS_LIMIT).select(:id)
          snapshot = shifts.where(id: recent_ids).or(shifts.active).recent_first
            .eager_load(:punches)
            .preload(:clock_subject, :breaks, :attendance, :corrections, :review_decisions, :work_category_switches, shift_exceptions: %i[actor_user kiosk_device], recovery_events: :actor_user,
              work_choice_record: %i[site work_category schedule review_group],
              work_attribution: %i[client_choice category_choice task_choice])
            .to_a
          related_context = load_related_shifts_for_batch(company.id, subject, snapshot, now)
        end

        active_shift = snapshot.find(&:active?)
        recent_shifts = snapshot.first(RECENT_SHIFTS_LIMIT)
        review_statuses = worker_review_statuses(recent_shifts, now)
        rules_open = Timekeeping::ClockRules.available?(company)
        rules = rules_open ? Timekeeping::ClockRules.for(company) : Timekeeping::ClockRules::DEFAULT
        {
          **PolicySettings.for(company).break_configuration(PolicySettings.break_types_for(company), company: company),
          "status" => active_shift ? active_shift.status : "clocked_out",
          "can_clock" => self.class.can_clock?(
            link: link,
            user: actor,
            impersonated: impersonated,
            company: company,
            employee: employee,
            check_switch: false,
            retire_windows: false
          ),
          "cutoff_controls_enabled" => Timekeeping::Cutoff.enabled?(company),
          "timezone" => calendar[:timezone],
          "server_now" => format_instant(now, calendar[:timezone]),
          "local_date" => calendar[:work_date].iso8601,
          "active_shift" => active_shift ? serialize_shift(active_shift, related_shifts: related_context, now: now) : nil,
          "recent_shifts" => recent_shifts.map do |shift|
            payload = serialize_shift(shift, related_shifts: related_context, now: now)
            review_statuses.key?(shift.id) ? payload.merge("review_status" => review_statuses[shift.id]) : payload
          end,
          "work_choices" => Timekeeping::Assignments.available_choices_payload(company: company, clock_subject: subject, now: now),
          "schedule_window" => Timekeeping::Attendance.window_payload(company: company, clock_subject: subject, now: now, rules: rules),
          "practice_choices" => Timekeeping::PracticeChoices.staff_payload(company: company),
          "location_rules" => Timekeeping::SiteLocationRules.clock_payload(company, subject: subject),
          # Unpaid lunches the worker can still say they worked through (W-B).
          "reportable_lunches" => WorkedDuringMeal.reportable_breaks(company_id: company.id, shifts: snapshot)
            .map { |brk| WorkedDuringMeal.serialize_reportable(brk) },
          # Clock rules, hours alerts and category switches stay demo-only
          # (p3.02) even where the phone clock is open for a real company.
          **(rules_open ? clock_rules_payload(company, subject, active_shift, rules, now) : {})
        }
      end
    end

    # location: the phone's one reading at this punch, sent only while the
    # company's site location rules are on (p3.03). It is not part of the
    # request fingerprint, so a retry of the same punch replays its outcome.
    def clock_in!(action_key:, site_id: nil, work_category_id: nil, assignment_version: nil, practice_choice: nil, location: nil)
      key = normalize_action_key!(action_key)
      requested_choice = normalize_optional_work_choice!(
        site_id: site_id,
        work_category_id: work_category_id,
        assignment_version: assignment_version
      )
      requested_practice = normalize_optional_practice_choice!(practice_choice)

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fingerprint = build_fingerprint(
          action_type: "clock_in",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          shift_id: nil,
          work_choice: requested_choice,
          practice_choice: requested_practice
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_in", fingerprint))
          next replayed
        end

        validated_choice = validate_clock_in_work_choice!(
          company: locked_company,
          subject: subject,
          requested_choice: requested_choice
        )
        validated_practice = validate_clock_in_practice_choice!(company: locked_company, requested: requested_practice)

        active = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active.includes(:punches, work_choice_record: %i[site work_category schedule review_group]).first
        if active
          next record_rejected_outcome!(
            action_type: "clock_in",
            code: "already_clocked_in",
            message: "You are already clocked in.",
            details: { "active_shift" => serialize_shift(active) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        occurred_at = capture_punch_at!(fresh_employee)
        refuse_locked_period!(locked_company.id, nil, occurred_at)
        calendar = resolve_calendar(locked_company.id, occurred_at)

        overlapping = subject.shifts.where(company_id: locked_company.id)
          .overlapping_raw_or_effective_interval(occurred_at, nil)
          .includes(:punches, work_choice_record: %i[site work_category schedule review_group])
          .order(:id)
          .first
        if overlapping
          next record_rejected_outcome!(
            action_type: "clock_in",
            code: "overlapping_shift",
            message: "This clock-in overlaps an existing shift.",
            details: { "conflicting_shift" => serialize_shift(overlapping) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        attendance = Timekeeping::Attendance.evaluate_clock_in(company: locked_company, clock_subject: subject, at: occurred_at)
        if attendance.refused?
          next record_rejected_outcome!(
            action_type: "clock_in",
            code: attendance.code,
            message: attendance.message,
            details: attendance.details,
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        location_evaluation = evaluate_clock_in_location(locked_company, subject, validated_choice, location)
        if location_evaluation&.blocked?
          next record_rejected_outcome!(
            action_type: "clock_in",
            code: LOCATION_BLOCK_CODES.fetch(location_evaluation.result),
            message: location_block_message(location_evaluation),
            details: {
              "location_check" => location_evaluation.evidence(evaluated_at: occurred_at),
              "recovery" => { "recovery_kind" => "outage_shift", "recovery_source" => "location_blocked" }
            },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        shift = TimekeepingShift.create!(
          company: locked_company,
          clock_subject: subject,
          module_switch: activation,
          status: "working",
          timezone: calendar[:timezone],
          clocked_in_at: occurred_at,
          clock_in_work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on]
        )
        Timekeeping::Attendance.record!(company: locked_company, clock_subject: subject, shift: shift, evaluation: attendance, capture_channel: "phone")

        record_clock_evidence!(
          action_type: "clock_in",
          response_status: 201,
          company: locked_company,
          activation: activation,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          occurred_at: occurred_at,
          calendar: calendar,
          action_key: key,
          fingerprint: fingerprint,
          existing_punches: [],
          validated_choice: validated_choice,
          validated_practice: validated_practice,
          location_check: location_evaluation&.evidence(evaluated_at: occurred_at)
        )
      end
    end

    # The worker changes what they're working on without clocking out (p3.02,
    # #875). The shift stays one shift; the switch is recorded under the same
    # subject and shift locks as a clock-out, so it can't race one. Replaying
    # the same action key answers with the first result.
    def switch_work_category!(action_key:, work_category_id:)
      key = normalize_action_key!(action_key)
      requested_category = work_category_id.to_s.strip

      with_fenced_write_locks(create_subject: false) do |locked_company, _activation, fresh_employee, fresh_link, fresh_user, subject|
        # Demo-only (p3.02) even where the phone clock is open for a real company.
        raise ModuleSwitch::Off, "Work category switches are off for this company" unless Timekeeping::ClockRules.available?(locked_company)
        raise ConflictError.new("not_clocked_in", "You are not currently clocked in.") unless subject

        fingerprint = build_extended_fingerprint(
          channel: "phone", action_type: "switch_work_category", company_id: locked_company.id, clock_subject_id: subject.id,
          params: { work_category_id: requested_category }
        )
        existing = TimekeepingWorkCategorySwitch.find_by(company_id: locked_company.id, clock_subject_id: subject.id, client_action_key: key)
        if existing
          unless existing.capture_channel == "phone" && ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
            raise ConflictError.new("clock_action_key_reused", "This action key was already used for another clock action.")
          end

          next Result.new(status_code: 201, payload: switch_payload(existing.shift, existing), replayed: true)
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).active.lock("FOR UPDATE").first
        raise ConflictError.new("not_clocked_in", "You are not currently clocked in.") unless shift

        switched_at = capture_punch_at!(fresh_employee, shift: shift)
        row = Timekeeping::CategorySwitches.record!(
          company: locked_company, subject: subject, shift: shift, employee: fresh_employee, work_category_id: requested_category,
          at: switched_at, channel: "phone", actor: fresh_user, link: fresh_link, key: key, fingerprint: fingerprint,
          errors: self.class
        )
        Result.new(status_code: 201, payload: switch_payload(shift, row), replayed: false)
      end
    end

    # end_active_break: true is the phone's "End break & clock out": an open
    # break ends at the clock-out time and the shift ends with it, in one
    # transaction, like the kiosk's Go home. Without it a clock-out on break
    # is still refused, and its fingerprint is unchanged.
    def clock_out!(action_key:, shift_id: nil, end_active_break: nil, break_id: nil, fully_relieved: nil, interrupted: nil)
      key = normalize_action_key!(action_key)
      requested_shift_id = normalize_optional_shift_id!(shift_id)
      ending_break = parse_strict_boolean!(
        end_active_break,
        code: "invalid_end_active_break",
        message: "Supply true or false for end_active_break."
      ) == true
      requested_break_id = normalize_optional_id!(break_id, code: "invalid_break_id", message: "Supply a valid break ID.")
      requested_relief = normalize_break_relief!(fully_relieved: fully_relieved, interrupted: interrupted)
      if !ending_break && (requested_break_id || !requested_relief.nil?)
        raise ValidationError.new("invalid_clock_out_parameters", "Break details only apply when ending an active break with the clock-out.")
      end

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fingerprint = if ending_break
          fp_params = { shift_id: requested_shift_id, end_active_break: true, break_id: requested_break_id }
          fp_params[:fully_relieved] = requested_relief unless requested_relief.nil?
          build_extended_fingerprint(
            channel: "phone",
            action_type: "clock_out",
            company_id: locked_company.id,
            clock_subject_id: subject.id,
            params: fp_params
          )
        else
          build_fingerprint(
            action_type: "clock_out",
            company_id: locked_company.id,
            clock_subject_id: subject.id,
            shift_id: requested_shift_id
          )
        end

        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_out", fingerprint))
          next replayed
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active.lock("FOR UPDATE").first
        occurred_at = capture_punch_at!(fresh_employee, kind: :close, shift: shift)
        refuse_locked_period!(locked_company.id, shift, occurred_at)
        unless shift
          next record_rejected_outcome!(
            action_type: "clock_out",
            code: "not_clocked_in",
            message: "You are not currently clocked in.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if shift.on_break? && !ending_break
          next record_rejected_outcome!(
            action_type: "clock_out",
            code: "shift_on_break",
            message: "End your break before clocking out.",
            details: { "active_shift" => serialize_shift(shift) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if requested_shift_id && shift.id != requested_shift_id
          next record_rejected_outcome!(
            action_type: "clock_out",
            code: "shift_mismatch",
            message: "Your active shift changed. Refresh your clock status and try again.",
            details: { "active_shift" => serialize_shift(shift) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if occurred_at < shift.clocked_in_at
          next record_rejected_outcome!(
            action_type: "clock_out",
            code: "invalid_clock_out_time",
            message: "Clock-out time cannot be earlier than clock-in time.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        calendar = resolve_calendar(locked_company.id, occurred_at)
        overlapping = subject.shifts.where(company_id: locked_company.id).where.not(id: shift.id)
          .overlapping_raw_or_effective_interval(shift.clocked_in_at, occurred_at)
          .includes(:punches)
          .order(:id)
          .first
        if overlapping
          next record_rejected_outcome!(
            action_type: "clock_out",
            code: "overlapping_shift",
            message: "This clock-out overlaps an existing shift.",
            details: { "conflicting_shift" => serialize_shift(overlapping) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        # A named break that is no longer open means the worker's screen is
        # stale: refuse rather than clock out as if the break never mattered.
        if ending_break && requested_break_id && !shift.on_break?
          next record_rejected_outcome!(
            action_type: "clock_out",
            code: "not_on_break",
            message: "You are not currently on a break.",
            details: { "active_shift" => serialize_shift(shift) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        closed_break = nil
        if ending_break && shift.on_break?
          closing = close_active_break_for_clock_out!(
            locked_company: locked_company, subject: subject, shift: shift, occurred_at: occurred_at, calendar: calendar,
            action_key: key, requested_break_id: requested_break_id, requested_relief: requested_relief,
            user: fresh_user, link: fresh_link
          )
          if closing[:rejection]
            code, message = closing[:rejection]
            next record_rejected_outcome!(
              action_type: "clock_out",
              code: code,
              message: message,
              details: { "active_shift" => serialize_shift(shift) },
              company: locked_company,
              subject: subject,
              employee: fresh_employee,
              user: fresh_user,
              link: fresh_link,
              action_key: key,
              fingerprint: fingerprint
            )
          end
          closed_break = closing
        end

        completed_breaks = shift.breaks.where(company_id: locked_company.id).completed.chronological.to_a
        computed = PolicyEvaluator.worked_seconds_for(
          clocked_in_at: shift.clocked_in_at,
          clocked_out_at: occurred_at,
          breaks: completed_breaks
        )

        shift.update!(
          status: "completed",
          clocked_out_at: occurred_at,
          clock_out_work_date: calendar[:work_date],
          worked_seconds: computed[:worked_seconds],
          paid_break_seconds: computed[:paid_break_seconds],
          unpaid_break_seconds: computed[:unpaid_break_seconds]
        )

        record_clock_evidence!(
          action_type: "clock_out",
          response_status: 200,
          company: locked_company,
          activation: activation,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          occurred_at: occurred_at,
          calendar: calendar,
          action_key: key,
          fingerprint: fingerprint,
          existing_punches: nil,
          closed_break: closed_break
        )
      end
    end

    def start_break!(action_key:, break_type: nil, shift_id: nil, notes: nil, company_break_type_id: nil)
      key = normalize_action_key!(action_key)
      requested_type_id = normalize_company_break_type_id!(company_break_type_id)
      normalized_break_type = requested_type_id && (break_type.nil? || break_type == "") ? nil : normalize_break_type!(break_type)
      requested_shift_id = normalize_optional_shift_id!(shift_id)
      normalized_notes = normalize_optional_notes!(notes)

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fingerprint = build_extended_fingerprint(
          channel: "phone",
          action_type: "break_start",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          params: {
            shift_id: requested_shift_id,
            break_type: normalized_break_type,
            notes: normalized_notes
          }.merge(requested_type_id ? { company_break_type_id: requested_type_id } : {})
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "break_start", fingerprint))
          next replayed
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active.lock("FOR UPDATE").first
        occurred_at = capture_punch_at!(fresh_employee, shift: shift)
        refuse_locked_period!(locked_company.id, shift, occurred_at)

        unless shift
          next record_rejected_outcome!(
            action_type: "break_start",
            code: "not_clocked_in",
            message: "You are not currently clocked in.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if shift.on_break?
          next record_rejected_outcome!(
            action_type: "break_start",
            code: "already_on_break",
            message: "You are already on a break.",
            details: { "active_shift" => serialize_shift(shift, related_shifts: load_related_shifts(locked_company, subject, shift, occurred_at), now: occurred_at) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if requested_shift_id && shift.id != requested_shift_id
          next record_rejected_outcome!(
            action_type: "break_start",
            code: "shift_mismatch",
            message: "Your active shift changed. Refresh your clock status and try again.",
            details: { "active_shift" => serialize_shift(shift, related_shifts: load_related_shifts(locked_company, subject, shift, occurred_at), now: occurred_at) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if occurred_at < shift.clocked_in_at
          next record_rejected_outcome!(
            action_type: "break_start",
            code: "invalid_break_time",
            message: "Break start time cannot be earlier than clock-in time.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        overlapping_break = shift.breaks.where(company_id: locked_company.id)
          .overlapping_interval(occurred_at, nil).first
        if overlapping_break
          next record_rejected_outcome!(
            action_type: "break_start",
            code: "overlapping_break",
            message: "This break overlaps an existing break on this shift.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        calendar = resolve_calendar(locked_company.id, occurred_at)
        start = BreakTypes.resolve_start!(
          company: locked_company, break_type: normalized_break_type, company_break_type_id: requested_type_id,
          policy: PolicySettings.for(locked_company), error_class: ValidationError
        )
        shift.update!(status: "on_break")

        brk = TimekeepingBreak.create!(
          company: locked_company,
          clock_subject: subject,
          employee: fresh_employee,
          shift: shift,
          module_switch: activation,
          actor_user: fresh_user,
          employee_account_link: fresh_link,
          break_type: start.break_type,
          minimum_unpaid_meal_seconds: start.minimum_unpaid_meal_seconds,
          company_break_type_id: start.company_break_type_id,
          break_type_label: start.label,
          capture_channel: "phone",
          status: "active",
          started_at: occurred_at,
          start_work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on],
          timezone: calendar[:timezone],
          fully_relieved: start.break_type == "on_duty_meal" ? false : nil,
          paid: true,
          qualifying_unpaid_meal: false,
          notes: normalized_notes,
          start_action_key: key,
          metadata: {}
        )

        related = load_related_shifts(locked_company, subject, shift, occurred_at)
        payload = {
          "action" => "break_start",
          "action_key" => key,
          "saved" => true,
          "status" => shift.status,
          "timezone" => shift.timezone,
          "break" => serialize_break(brk),
          "shift" => serialize_shift(shift, related_shifts: related, now: occurred_at)
        }

        record_non_punch_action!(
          action_type: "break_start",
          capture_channel: "phone",
          response_status: 201,
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          action_key: key,
          fingerprint: fingerprint,
          payload: payload,
          audit_metadata: {
            break_id: brk.id,
            break_type: brk.break_type,
            work_date: brk.start_work_date.iso8601,
            timezone: brk.timezone
          }
        )
      end
    end

    # undo: the worker tapped Undo right after starting this break. Within
    # BREAK_START_UNDO_SECONDS of its start the break is voided ("undone", as
    # the kiosk's Undo does), so it never shows or counts as a break; later,
    # Undo ends it as usual.
    def end_break!(action_key:, shift_id: nil, break_id: nil, fully_relieved: nil, interrupted: nil, undo: nil)
      key = normalize_action_key!(action_key)
      requested_shift_id = normalize_optional_shift_id!(shift_id)
      requested_break_id = normalize_optional_id!(break_id, code: "invalid_break_id", message: "Supply a valid break ID.")
      requested_relief = normalize_break_relief!(fully_relieved: fully_relieved, interrupted: interrupted)
      requested_undo = parse_strict_boolean!(undo, code: "invalid_undo", message: "Supply true or false for undo.") == true

      with_fenced_write_locks(create_subject: true) do |locked_company, _activation, fresh_employee, fresh_link, fresh_user, subject|
        fp_params = {
          shift_id: requested_shift_id,
          break_id: requested_break_id
        }
        fp_params[:fully_relieved] = requested_relief unless requested_relief.nil?
        fp_params[:undo] = true if requested_undo
        fingerprint = build_extended_fingerprint(
          channel: "phone",
          action_type: "break_end",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          params: fp_params
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "break_end", fingerprint))
          next replayed
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active.lock("FOR UPDATE").first
        occurred_at = capture_punch_at!(fresh_employee, kind: :close, shift: shift)
        refuse_locked_period!(locked_company.id, shift, occurred_at)

        unless shift
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "not_clocked_in",
            message: "You are not currently clocked in.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        unless shift.on_break?
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "not_on_break",
            message: "You are not currently on a break.",
            details: { "active_shift" => serialize_shift(shift, related_shifts: load_related_shifts(locked_company, subject, shift, occurred_at), now: occurred_at) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if requested_shift_id && shift.id != requested_shift_id
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "shift_mismatch",
            message: "Your active shift changed. Refresh your clock status and try again.",
            details: { "active_shift" => serialize_shift(shift, related_shifts: load_related_shifts(locked_company, subject, shift, occurred_at), now: occurred_at) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        brk = shift.breaks.where(company_id: locked_company.id).active.lock("FOR UPDATE").first
        unless brk
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "not_on_break",
            message: "You are not currently on a break.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if requested_break_id && brk.id != requested_break_id
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "break_mismatch",
            message: "Your active break changed. Refresh your clock status and try again.",
            details: { "active_shift" => serialize_shift(shift, related_shifts: load_related_shifts(locked_company, subject, shift, occurred_at), now: occurred_at) },
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if occurred_at < brk.started_at
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "invalid_break_time",
            message: "Break end time cannot be earlier than break start time.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        overlapping_break = shift.breaks.where(company_id: locked_company.id).where.not(id: brk.id)
          .overlapping_interval(brk.started_at, occurred_at).first
        if overlapping_break
          next record_rejected_outcome!(
            action_type: "break_end",
            code: "overlapping_break",
            message: "This break overlaps an existing break on this shift.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if requested_undo && occurred_at - brk.started_at <= BREAK_START_UNDO_SECONDS && break_start_undoable?(shift, brk, link: fresh_link)
          next undo_break_start!(brk: brk, shift: shift, occurred_at: occurred_at, key: key, fingerprint: fingerprint,
            company: locked_company, subject: subject, employee: fresh_employee, user: fresh_user, link: fresh_link)
        end

        if brk.on_duty_meal? && requested_relief == true
          raise ValidationError.new("invalid_break_relief", "An on-duty meal cannot be marked as fully relieved of duty.")
        end

        calendar = resolve_calendar(locked_company.id, occurred_at)
        # A break over its limit saves paid, with a review (kiosk spec 8.11).
        # The worker's real answer goes to the long-break rule first; the
        # company's no-question default applies after it (MealReliefPolicy).
        rule, relief, comp = MealReliefPolicy.evaluate(
          policy: PolicySettings.for(locked_company),
          break_type: brk.break_type,
          started_at: brk.started_at,
          ended_at: occurred_at,
          requested_relief: requested_relief,
          worker_answer: nil,
          minimum_unpaid_meal_seconds: brk.minimum_unpaid_meal_seconds,
          break_id: brk.id
        )

        brk.update!(
          status: "completed",
          ended_at: occurred_at,
          end_work_date: calendar[:work_date],
          duration_seconds: comp[:duration_seconds],
          fully_relieved: comp[:fully_relieved],
          paid: comp[:paid],
          qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
          end_action_key: key,
          end_capture_channel: "phone",
          **relief.attributes
        )
        reviews = []
        if rule[:long]
          reviews << LongBreakRule.record_review!(
            brk: brk,
            exception: rule[:exception],
            recorded_at: occurred_at,
            client_action_key: derived_child_action_key(key, "long_break_review"),
            channel: { capture_channel: "phone", actor_user: fresh_user, employee_account_link: fresh_link }
          )
          shift.association(:shift_exceptions).reset
        end

        completed_breaks = shift.breaks.where(company_id: locked_company.id).completed.chronological.to_a
        totals = PolicyEvaluator.break_totals(completed_breaks)
        shift.update!(
          status: "working",
          paid_break_seconds: totals.fetch("paid_break_seconds"),
          unpaid_break_seconds: totals.fetch("unpaid_break_seconds")
        )

        related = load_related_shifts(locked_company, subject, shift, occurred_at)
        payload = {
          "action" => "break_end",
          "action_key" => key,
          "saved" => true,
          "status" => shift.status,
          "timezone" => shift.timezone,
          "break" => serialize_break(brk),
          "shift" => serialize_shift(shift, related_shifts: related, now: occurred_at),
          "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) }
        }

        record_non_punch_action!(
          action_type: "break_end",
          capture_channel: "phone",
          response_status: 200,
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          action_key: key,
          fingerprint: fingerprint,
          payload: payload,
          audit_metadata: {
            break_id: brk.id,
            break_type: brk.break_type,
            duration_seconds: comp[:duration_seconds],
            fully_relieved: comp[:fully_relieved],
            paid: comp[:paid],
            qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
            review_exception_ids: reviews.map(&:id),
            work_date: brk.end_work_date.iso8601,
            timezone: brk.timezone
          }
        )
      end
    end

    # The same lockouts as the kiosk's Undo (Kiosk#undo_action!): once a
    # manager corrected or decided the shift, recovered time on it, or an
    # exception was recorded since the break began, the break isn't voided;
    # Undo ends it as usual and the record stays as reviewed.
    # Undo takes back only a break this worker started on this phone: a
    # phone capture on the same link, whose phone break_start action holds
    # the break's own start key. A break started at a kiosk, or by anyone
    # else, ends normally. So does a shift someone has already touched since.
    def break_start_undoable?(shift, brk, link:)
      return false unless brk.capture_channel == "phone" && link && brk.employee_account_link_id == link.id
      return false unless TimekeepingClockAction.where(company_id: shift.company_id, clock_subject_id: brk.clock_subject_id,
        action_key: brk.start_action_key, action_type: "break_start", capture_channel: "phone",
        employee_account_link_id: link.id).exists?
      return false if shift.corrections.exists? || shift.review_decisions.exists? || shift.recovery_events.exists?

      !TimekeepingShiftException.where(company_id: shift.company_id, shift_id: shift.id)
        .where("recorded_at >= ?", brk.started_at).exists?
    end
    private :break_start_undoable?

    # The break voided as the kiosk's Undo does it (Kiosk#undo_action!): the
    # database allows it only within 30 s of the start.
    def undo_break_start!(brk:, shift:, occurred_at:, key:, fingerprint:, company:, subject:, employee:, user:, link:)
      brk.update!(
        status: "undone",
        ended_at: brk.started_at,
        end_work_date: brk.start_work_date,
        duration_seconds: 0,
        paid: false,
        qualifying_unpaid_meal: false,
        fully_relieved: nil,
        undone_at: occurred_at,
        undone_action_key: key
      )
      shift.update!(status: "working")
      shift.association(:breaks).reset

      payload = {
        "action" => "break_end",
        "action_key" => key,
        "saved" => true,
        "undone" => true,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "break" => serialize_break(brk),
        "shift" => serialize_shift(shift, related_shifts: load_related_shifts(company, subject, shift, occurred_at), now: occurred_at),
        "review_exceptions" => []
      }
      record_non_punch_action!(
        action_type: "break_end",
        capture_channel: "phone",
        response_status: 200,
        company: company,
        subject: subject,
        employee: employee,
        shift: shift,
        user: user,
        link: link,
        action_key: key,
        fingerprint: fingerprint,
        payload: payload,
        audit_metadata: {
          break_id: brk.id,
          break_type: brk.break_type,
          undone: true,
          work_date: brk.start_work_date.iso8601,
          timezone: brk.timezone
        }
      )
    end
    private :undo_break_start!

    def record_exception!(
      action_key:, shift_id:, exception_type:, reason:, evidence_summary:,
      work_date: nil, related_shift_id: nil, worker_consented: false, employer_consented: false, extraordinary_emergency: false
    )
      key = normalize_action_key!(action_key)
      requested_shift_id = normalize_required_id!(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      requested_work_date = parse_optional_date!(work_date, code: "invalid_work_date", message: "Supply a valid YYYY-MM-DD Pacific/Guam work date.")
      requested_related_shift_id = normalize_optional_shift_id!(related_shift_id)
      normalized_type = normalize_exception_type!(exception_type)
      normalized_reason = normalize_required_text!(reason, code: "invalid_reason", message: "Provide a reason for this exception.", max: MAX_REASON_LENGTH)
      normalized_evidence = normalize_required_text!(evidence_summary, code: "invalid_evidence_summary", message: "Provide supporting documentation for this exception.", max: MAX_REASON_LENGTH)
      worker_consent = parse_strict_boolean!(worker_consented, code: "invalid_exception_flag", message: "Supply true or false for worker_consented.") == true
      worker_reported_employer_consent = parse_strict_boolean!(employer_consented, code: "invalid_exception_flag", message: "Supply true or false for employer_consented.") == true
      emergency_flag = parse_strict_boolean!(extraordinary_emergency, code: "invalid_exception_flag", message: "Supply true or false for extraordinary_emergency.") == true

      if normalized_type == "meal_waiver" && !worker_consent
        raise ValidationError.new(
          "mutual_consent_required",
          "A meal waiver requires explicit worker consent (and separate employer attestation before taking effect)."
        )
      end

      if normalized_type == "split_shift_emergency" && !emergency_flag
        raise ValidationError.new(
          "extraordinary_emergency_required",
          "A 14-hour split-shift exception is only permitted in a documented extraordinary emergency."
        )
      end

      exc_spec = {
        exception_type: normalized_type,
        work_date: normalized_type == "meal_waiver" ? requested_work_date : nil,
        related_shift_id: normalized_type == "split_shift_emergency" ? requested_related_shift_id : nil,
        reason: normalized_reason,
        evidence_summary: normalized_evidence,
        worker_consented: worker_consent,
        worker_reported_employer_consent: worker_reported_employer_consent,
        extraordinary_emergency: emergency_flag
      }

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fp_params = {
          shift_id: requested_shift_id,
          exception_type: normalized_type,
          reason: normalized_reason,
          evidence_summary: normalized_evidence,
          worker_consented: worker_consent,
          employer_consented: worker_reported_employer_consent,
          extraordinary_emergency: emergency_flag
        }
        fp_params[:work_date] = requested_work_date.iso8601 if requested_work_date
        fp_params[:related_shift_id] = requested_related_shift_id if requested_related_shift_id
        fingerprint = build_extended_fingerprint(
          channel: "phone",
          action_type: "record_exception",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          params: fp_params
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "record_exception", fingerprint))
          next replayed
        end

        shift = TimekeepingShift.not_undone.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .lock("FOR UPDATE").find_by(id: requested_shift_id)
        recorded_at = capture_punch_at!(fresh_employee, shift: shift, extra_work_dates: [ requested_work_date ])

        unless shift
          next record_rejected_outcome!(
            action_type: "record_exception",
            code: "shift_not_found",
            message: "Shift was not found.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        paired_shift = if normalized_type == "split_shift_emergency" && requested_related_shift_id
          TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).find_by(id: requested_related_shift_id)
        end
        refuse_locked_exception_dates!(
          locked_company.id, shift,
          work_date: (requested_work_date if normalized_type == "meal_waiver"), related_shift: paired_shift
        )

        related = load_related_shifts(locked_company, subject, shift, recorded_at)
        shift_breaks = shift.breaks.not_undone.where(company_id: locked_company.id).chronological.to_a
        evaluated = evaluate_worker_exception(
          exc_spec: exc_spec,
          shift: shift,
          shift_breaks: shift_breaks,
          related_shifts: related,
          company_id: locked_company.id,
          now: recorded_at
        )
        if evaluated[:error]
          next record_rejected_outcome!(
            action_type: "record_exception",
            code: evaluated[:error][:code],
            message: evaluated[:error][:message],
            details: evaluated[:error][:details] || {},
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        if normalized_type == "split_shift_emergency" && evaluated[:related_shift] && requested_related_shift_id.nil?
          refuse_locked_exception_dates!(locked_company.id, evaluated[:related_shift])
        end

        if duplicate_exception_exists?(
          company_id: locked_company.id,
          shift: shift,
          exception_type: normalized_type,
          work_date: evaluated[:work_date],
          related_shift_id: evaluated[:related_shift]&.id,
          authority_kind: "worker_report"
        )
          next record_rejected_outcome!(
            action_type: "record_exception",
            code: "exception_already_recorded",
            message: "This exception has already been recorded for the shift.",
            company: locked_company,
            subject: subject,
            employee: fresh_employee,
            user: fresh_user,
            link: fresh_link,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        exception_row = create_worker_exception_row!(
          locked_company: locked_company,
          activation: activation,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          capture_channel: "phone",
          recorded_at: recorded_at,
          action_key: key,
          exc_spec: exc_spec,
          evaluated: evaluated
        )

        shift.association(:shift_exceptions).reset
        serialized_shift = serialize_shift(shift, breaks: shift_breaks, related_shifts: related, now: recorded_at)
        serialized_exception = serialized_shift["exceptions"].find { |row| row["id"] == exception_row.id.to_s }
        payload = {
          "action" => "record_exception",
          "action_key" => key,
          "saved" => true,
          "status" => shift.status,
          "timezone" => shift.timezone,
          "exception" => serialized_exception,
          "shift" => serialized_shift
        }

        record_non_punch_action!(
          action_type: "record_exception",
          capture_channel: "phone",
          response_status: 201,
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          action_key: key,
          fingerprint: fingerprint,
          payload: payload,
          audit_metadata: {
            exception_id: exception_row.id,
            exception_type: exception_row.exception_type,
            authority_kind: exception_row.authority_kind,
            related_shift_id: exception_row.related_shift_id,
            work_date: exception_row.work_date.iso8601,
            timezone: exception_row.timezone
          }
        )
      end
    end

    def recover!(
      action_key:, recovery_kind:, recovery_source:, reason:,
      clocked_out_at:, clocked_in_at: nil, shift_id: nil,
      active_break_id: nil, active_break_ended_at: nil, active_break_fully_relieved: nil, active_break_interrupted: nil,
      breaks: [], exceptions: [], site_id: nil, work_category_id: nil, assignment_version: nil
    )
      key = normalize_action_key!(action_key)
      # "completed_work" is the routine "Log completed work" entry: a whole
      # finished shift the worker records afterwards, not an incident. It is
      # stored as an outage_shift recovery from a missed_punch source (the
      # values the database allows) and marked entry_kind completed_work, and
      # like every recovery it waits for review and is never auto-approved.
      completed_work = recovery_kind.is_a?(String) && recovery_kind.strip == COMPLETED_WORK_ENTRY
      if completed_work
        unless recovery_source.nil? || (recovery_source.is_a?(String) && [ "", "missed_punch" ].include?(recovery_source.strip))
          raise ValidationError.new("invalid_recovery_source", "Logged completed work has no incident source. Leave the source out.")
        end
        kind = "outage_shift"
        source = "missed_punch"
        normalized_reason = normalize_optional_text!(reason, code: "invalid_reason", message: "Keep the note to #{MAX_REASON_LENGTH} characters or fewer.",
          max: MAX_REASON_LENGTH) || COMPLETED_WORK_DEFAULT_REASON
      else
        kind = normalize_recovery_kind!(recovery_kind)
        source = normalize_recovery_source!(recovery_source)
        normalized_reason = normalize_required_text!(reason, code: "invalid_reason", message: "Provide a reason for this manual recovery.", max: MAX_REASON_LENGTH)
      end
      parsed_out_at = parse_required_instant!(clocked_out_at, code: "invalid_clock_out_time", message: "Supply a valid clock-out timestamp.")
      parsed_in_at = kind == "outage_shift" ? parse_required_instant!(clocked_in_at, code: "invalid_clock_in_time", message: "Supply a valid clock-in timestamp.") : nil
      requested_shift_id = kind == "missed_clock_out" ? normalize_required_id!(shift_id, code: "invalid_shift_id", message: "Supply the active shift ID to recover.") : nil
      requested_active_break_id = normalize_optional_id!(active_break_id, code: "invalid_break_id", message: "Supply a valid active break ID.")
      parsed_active_break_ended_at = parse_optional_instant!(active_break_ended_at, code: "invalid_break_time", message: "Supply a valid active break end timestamp.")
      parsed_active_break_relief = normalize_break_relief!(
        fully_relieved: active_break_fully_relieved,
        interrupted: active_break_interrupted
      )
      if source == "location_blocked" && kind != "outage_shift"
        raise ValidationError.new("invalid_recovery_source", "A location-blocked recovery records a whole shift. Choose outage shift recovery.")
      end
      if kind == "missed_clock_out" && !breaks.nil? && breaks != []
        raise ValidationError.new("invalid_recovery_parameters", "Completed break details only apply when recovering an entire shift.")
      end
      parsed_breaks = normalize_recovery_breaks!(breaks)
      parsed_exceptions = normalize_recovery_exceptions!(exceptions)
      # A recovered whole shift can name its site and work category, like a
      # live clock-in; a missed clock-out keeps the choice its clock-in made.
      requested_choice = normalize_optional_work_choice!(
        site_id: site_id, work_category_id: work_category_id, assignment_version: assignment_version
      )
      if requested_choice && kind != "outage_shift"
        raise ValidationError.new("invalid_recovery_parameters", "A site and work category only apply when recovering an entire shift.")
      end

      if kind == "outage_shift"
        if requested_active_break_id.present? || parsed_active_break_ended_at.present? || !parsed_active_break_relief.nil?
          raise ValidationError.new("invalid_recovery_parameters", "Active break end details only apply when recovering a missed clock-out on an active shift.")
        end
        if parsed_out_at < parsed_in_at
          raise ValidationError.new("invalid_recovery_interval", "Recovered clock-out time cannot be earlier than clock-in time.")
        end
        # Logged work is a real stretch of work: an end equal to its start is a mistake.
        if completed_work && parsed_out_at == parsed_in_at
          raise ValidationError.new("invalid_recovery_interval", "The end time must be after the start time.")
        end
        if (parsed_out_at - parsed_in_at) > MAX_RECOVERY_SHIFT_SECONDS
          raise ValidationError.new("invalid_recovery_interval", "Recovered shift cannot exceed 24 hours.")
        end
        validate_recovery_breaks_within_shift!(parsed_breaks, parsed_in_at, parsed_out_at)
      end

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fp_params = {
          recovery_kind: kind,
          recovery_source: source,
          reason: normalized_reason,
          shift_id: requested_shift_id,
          clocked_in_at: parsed_in_at&.iso8601(6),
          clocked_out_at: parsed_out_at.iso8601(6),
          breaks: parsed_breaks.map do |b|
            row = {
              break_type: b[:break_type],
              started_at: b[:started_at].iso8601(6),
              ended_at: b[:ended_at].iso8601(6),
              notes: b[:notes]
            }
            row[:fully_relieved] = b[:fully_relieved] unless b[:fully_relieved].nil?
            row
          end,
          exceptions: parsed_exceptions.map do |exc|
            exc.merge(work_date: exc[:work_date]&.iso8601)
          end
        }
        # Only when present, so recoveries without a choice keep their fingerprints.
        fp_params[:entry_kind] = COMPLETED_WORK_ENTRY if completed_work
        fp_params[:work_choice] = requested_choice if requested_choice
        fp_params[:active_break_id] = requested_active_break_id if requested_active_break_id
        fp_params[:active_break_ended_at] = parsed_active_break_ended_at.iso8601(6) if parsed_active_break_ended_at
        fp_params[:active_break_fully_relieved] = parsed_active_break_relief unless parsed_active_break_relief.nil?

        fingerprint = build_extended_fingerprint(
          channel: "manual_recovery",
          action_type: "manual_recovery",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          params: fp_params
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "manual_recovery", fingerprint))
          next replayed
        end

        # The location-blocked source exists only while the company's site
        # location rules are on, so turning them off restores the old choices.
        if source == "location_blocked" && !Timekeeping::SiteLocationRules.enabled?(locked_company)
          raise ValidationError.new("location_rules_off", "Site location rules are off for this company. Choose another recovery source.")
        end

        validated_choice = validate_clock_in_work_choice!(company: locked_company, subject: subject, requested_choice: requested_choice,
          at: parsed_in_at)
        # A missed clock-out only closes an open shift, so it follows the close
        # rules (a rollback lets it drain); an outage shift writes a new one.
        # The shift's own clock-in date counts too: an overnight shift that
        # started on a date the native writer no longer owns stays refused.
        recovery_kind = kind == "missed_clock_out" ? :close : :open
        recovered_shift = if kind == "missed_clock_out"
          TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
            .lock("FOR UPDATE").find_by(id: requested_shift_id)
        end
        now = capture_punch_at!(fresh_employee, kind: recovery_kind, shift: recovered_shift)
        require_period_ownership_open!(
          fresh_employee.company_id, [ parsed_in_at, parsed_out_at, parsed_active_break_ended_at ].compact,
          kind: recovery_kind
        )
        if kind == "outage_shift"
          refuse_locked_period!(locked_company.id, nil, parsed_out_at, from_instant: parsed_in_at)
        else
          refuse_locked_period!(locked_company.id, recovered_shift, parsed_out_at)
        end
        if parsed_out_at > now
          raise ValidationError.new("future_recovery_time", "Recovered clock-out time cannot be in the future.")
        end
        if parsed_active_break_ended_at && parsed_active_break_ended_at > now
          raise ValidationError.new("future_recovery_time", "Recovered break end time cannot be in the future.")
        end

        if kind == "outage_shift"
          recover_outage_shift!(
            locked_company: locked_company,
            activation: activation,
            fresh_employee: fresh_employee,
            fresh_link: fresh_link,
            fresh_user: fresh_user,
            subject: subject,
            action_key: key,
            fingerprint: fingerprint,
            source: source,
            reason: normalized_reason,
            clocked_in_at: parsed_in_at,
            clocked_out_at: parsed_out_at,
            parsed_breaks: parsed_breaks,
            parsed_exceptions: parsed_exceptions,
            validated_choice: validated_choice,
            now: now,
            completed_work: completed_work
          )
        else
          recover_missed_clock_out!(
            locked_company: locked_company,
            activation: activation,
            fresh_employee: fresh_employee,
            fresh_link: fresh_link,
            fresh_user: fresh_user,
            subject: subject,
            action_key: key,
            fingerprint: fingerprint,
            source: source,
            reason: normalized_reason,
            shift_id: requested_shift_id,
            clocked_out_at: parsed_out_at,
            active_break_id: requested_active_break_id,
            active_break_ended_at: parsed_active_break_ended_at,
            active_break_fully_relieved: parsed_active_break_relief,
            parsed_exceptions: parsed_exceptions,
            now: now
          )
        end
      end
    end

    # Practice work lines (Timekeeping::WorkLines::Worker) write under the
    # same worker locks and fresh authorization as a punch, then lock the
    # shift and work log rows after the clock subject.
    def with_worker_write_locks(create_subject:, &)
      with_fenced_write_locks(create_subject: create_subject, &)
    end

    # "I worked during lunch" (W-B safety valve): files an append-only report
    # on an unpaid lunch for the supervisor; never changes the break or the
    # review. Allowed after approval, until the time is locked, fenced,
    # exported or applied to payroll. One report per lunch; an identical retry
    # replays it.
    def report_worked_meal!(action_key:, break_id:, note: nil)
      key = normalize_action_key!(action_key)
      parsed_break_id = Integer(break_id.to_s, 10, exception: false)
      unless parsed_break_id&.positive? && parsed_break_id <= 2**63 - 1
        raise ValidationError.new("invalid_break_id", "Choose the lunch you worked through.")
      end
      clean_note = WorkedDuringMeal.normalize_note!(note, error_class: ValidationError)

      with_fenced_write_locks(create_subject: false) do |locked_company, activation, _fresh_employee, fresh_link, fresh_user, subject|
        raise ValidationError.new("break_not_found", "That lunch wasn't found.") unless subject

        outcome = WorkedDuringMeal.file!(
          company: locked_company, activation: activation, subject: subject, break_id: parsed_break_id,
          action_key: key, note: clean_note, error_class: ConflictError,
          channel: { capture_channel: "phone", actor_user: fresh_user, employee_account_link: fresh_link }
        )
        unless outcome.replayed
          AuditLog.record!(
            user: fresh_user, organization_id: locked_company.organization_id, company_id: locked_company.id,
            action: "timekeeping_shift#worked_during_lunch_reported", record_type: "TimekeepingShiftException",
            record_id: outcome.exception.id, event_category: "employee_portal",
            metadata: { shift_id: outcome.exception.shift_id, break_id: parsed_break_id, action_key: key, capture_channel: "phone" }
          )
        end
        Result.new(
          status_code: outcome.replayed ? 200 : 201,
          payload: { "lunch_report" => WorkedDuringMeal.serialize(outcome.exception) },
          replayed: outcome.replayed
        )
      end
    end

    private

    attr_reader :context, :company, :employee, :actor, :link, :azp, :origin, :impersonated, :verified_session,
      :verified_assisted_fence_generation

    # Canonical lock order (matching EmployeeAppSwitch::Update, ModuleSwitch.transition,
    # DemoStop, EmployeeStatusTransitionService, and EmployeeLinks):
    #   Organization (FOR SHARE; conflicts with direct status updates)
    #     -> Company (FOR SHARE; conflicts with active/operating status updates)
    #     -> CompanyModuleSwitch (FOR SHARE via ModuleSwitch.with_open!)
    #     -> Employee (FOR SHARE)
    #     -> User (FOR SHARE)
    #     -> EmployeeAccountLink (FOR SHARE)
    #     -> reverify current authorization uncached under held locks (for writes and replays)
    #     -> TimekeepingClockSubject (FOR UPDATE)
    #     -> TimekeepingShift (FOR UPDATE)
    def with_fenced_write_locks(create_subject:)
      raise AuthorizationError if impersonated || Current.view_as_grant.present?
      raise AuthorizationError unless link && actor && employee && company

      TimekeepingShift.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise AuthorizationError unless locked_company.organization_id == locked_organization.id
            raise AuthorizationError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              fresh_employee, fresh_link, fresh_user = lock_and_reverify_worker!(locked_organization, locked_company)
              subject = lock_clock_subject!(locked_company, fresh_employee, create_if_missing: create_subject)
              require_punch_date_eligible!(fresh_employee, current_time)
              yield locked_company, activation, fresh_employee, fresh_link, fresh_user, subject
            end
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique => error
      handle_unique_or_exclusion_error!(error)
    rescue ActiveRecord::StatementInvalid => error
      raise unless error.cause.is_a?(PG::ExclusionViolation) || error.cause.is_a?(PG::UniqueViolation)

      handle_unique_or_exclusion_error!(error)
    end

    def lock_and_reverify_worker!(locked_organization, locked_company)
      # Lock Employee -> User -> EmployeeAccountLink in the canonical EmployeeLinks
      # direction so normal revocation, user deactivation, employee termination,
      # EmployeeAppSwitch::Update, and DemoStop serialize cleanly with both new
      # punches and cached retries.
      fresh_employee = Employee.lock("FOR SHARE").find_by(id: employee.id, company_id: locked_company.id)
      fresh_user = User.lock("FOR SHARE").find_by(id: actor.id)
      fresh_link = EmployeeAccountLink.lock("FOR SHARE").find_by(id: link.id, company_id: locked_company.id)

      raise AuthorizationError unless fresh_employee && fresh_user && fresh_link

      fresh_link.association(:company).target = locked_company
      fresh_link.association(:employee).target = fresh_employee
      fresh_link.association(:user).target = fresh_user
      fresh_user.association(:organization).target = locked_organization if fresh_user.organization_id == locked_organization.id
      fresh_user.association(:company).target = locked_company if fresh_user.company_id == locked_company.id

      fresh_features = CompanyFeatures.for(
        locked_company,
        on: PayrollBusinessClock.date_for(current_time),
        retire_windows: false
      )
      allowed = self.class.can_clock?(
        link: fresh_link,
        user: fresh_user,
        impersonated: impersonated,
        company: locked_company,
        employee: fresh_employee,
        check_switch: false,
        retire_windows: false,
        now: current_time
      )
      raise AuthorizationError unless allowed

      raise AuthorizationError unless locked_origin_and_demo_allowed?(
        locked_company: locked_company,
        fresh_user: fresh_user,
        fresh_features: fresh_features
      )

      if EmployeeLinks::SessionFence.fenced_for_locked_user?(fresh_user, verified_session: verified_session) ||
          assisted_session_fence_changed?(fresh_user)
        raise SessionFencedError
      end

      [ fresh_employee, fresh_link, fresh_user ]
    end

    def assisted_session_fence_changed?(fresh_user)
      # Authentication read the generation before checking the SID globally.
      # A change requires fresh auth. The User lock prevents another redemption
      # claim from committing until this action finishes.
      verified_session&.session_id.present? &&
        verified_assisted_fence_generation != fresh_user.assisted_session_fence_generation
    end

    def locked_origin_and_demo_allowed?(locked_company:, fresh_user:, fresh_features:)
      return false unless EmployeeLinks.demo_boundary_allows?(fresh_user, locked_company)

      if azp.present? || verified_session.present?
        return false unless locked_azp_allowed?(locked_company, fresh_features)
        return false unless locked_request_origin_allowed?(locked_company, fresh_features)
      elsif locked_company.demo?
        return false unless EmployeeAppSwitch::Enforcement.demo_request_allowed?(locked_company)
      end

      true
    end

    def locked_azp_allowed?(locked_company, fresh_features)
      if TenantSubdomainRegistry.client_origin?(azp)
        return false unless locked_subdomain_origin_matches?(locked_company, azp, fresh_features)
        return !locked_company.demo? || EmployeeAppSwitch::Enforcement.demo_request_allowed?(locked_company)
      end

      return true unless locked_company.demo?

      EmployeeLinks.demo_request_allowed?(locked_company, azp)
    end

    def locked_request_origin_allowed?(locked_company, fresh_features)
      return true if origin.blank?

      if TenantSubdomainRegistry.client_origin?(origin)
        return false unless locked_subdomain_origin_matches?(locked_company, origin, fresh_features)
        return !locked_company.demo? || EmployeeAppSwitch::Enforcement.demo_request_allowed?(locked_company)
      end

      return true unless locked_company.demo?

      EmployeeLinks.demo_origin_allowed?(locked_company, origin)
    end

    def locked_subdomain_origin_matches?(locked_company, candidate_origin, fresh_features)
      return false unless candidate_origin.is_a?(String)

      slug = candidate_origin.match(TenantSubdomainRegistry.origin_pattern)&.[](1)
      return false unless slug.present? &&
        TenantSubdomainRegistry::SLUG_PATTERN.match?(slug) &&
        !TenantSubdomainRegistry::RESERVED_SLUGS.include?(slug)
      return false unless locked_company.subdomain_slug == slug

      fresh_features.subdomain_enabled?
    end

    def lock_clock_subject!(locked_company, fresh_employee, create_if_missing:)
      subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by(
        company_id: locked_company.id,
        subject_kind: "employee",
        employee_id: fresh_employee.id
      )
      return subject if subject || !create_if_missing

      # Every PhoneClock write is the worker's own (phone clock, leave requests, work lines).
      Timekeeping::GoLiveGuard.refuse_new_subject!(locked_company, error_class: ConflictError, audience: :worker)
      now = current_time
      TimekeepingClockSubject.connection.exec_insert(
        <<~SQL.squish,
          INSERT INTO timekeeping_clock_subjects (company_id, subject_kind, employee_id, created_at, updated_at)
          VALUES ($1, $2, $3, $4, $5)
          ON CONFLICT (company_id, employee_id) WHERE employee_id IS NOT NULL DO NOTHING
        SQL
        "EnsureTimekeepingClockSubject",
        [
          ActiveRecord::Relation::QueryAttribute.new("company_id", locked_company.id, ActiveRecord::Type::Integer.new(limit: 8)),
          ActiveRecord::Relation::QueryAttribute.new("subject_kind", "employee", ActiveRecord::Type::String.new),
          ActiveRecord::Relation::QueryAttribute.new("employee_id", fresh_employee.id, ActiveRecord::Type::Integer.new(limit: 8)),
          ActiveRecord::Relation::QueryAttribute.new("created_at", now, ActiveRecord::Type::DateTime.new),
          ActiveRecord::Relation::QueryAttribute.new("updated_at", now, ActiveRecord::Type::DateTime.new)
        ]
      )

      TimekeepingClockSubject.lock("FOR UPDATE").find_by!(
        company_id: locked_company.id,
        subject_kind: "employee",
        employee_id: fresh_employee.id
      )
    end

    # Routine worker time is refused in a locked period (p2.09): the shift's
    # own dates, an open shift's through the date of `instant`, or
    # `from_instant` through `instant` for new time.
    def refuse_locked_period!(company_id, shift, instant, from_instant: nil)
      to = shift&.clock_out_work_date || PayrollBusinessClock.date_for(instant)
      from = shift&.clock_in_work_date || (from_instant ? PayrollBusinessClock.date_for(from_instant) : to)
      Timekeeping::PeriodLocks.assert_unlocked!(company_id: company_id, from: [ from, to ].min, to: [ from, to ].max, error_class: ConflictError)
    end

    # An exception touches its shift (raw and latest corrected dates), the
    # meal-waiver work date, and a paired split-shift. Each is checked on its
    # own so a far-off date doesn't widen the range into a neighbouring lock.
    def refuse_locked_exception_dates!(company_id, shift, work_date: nil, related_shift: nil)
      ranges = [ exception_lock_range(company_id, shift) ]
      ranges << [ work_date, work_date ] if work_date
      ranges << exception_lock_range(company_id, related_shift) if related_shift
      ranges.each do |from, to|
        Timekeeping::PeriodLocks.assert_unlocked!(company_id: company_id, from: from, to: to, error_class: ConflictError)
      end
    end

    def exception_lock_range(company_id, shift)
      latest = shift.corrections.where(company_id: company_id).latest_first.first
      correction_dates = latest && {
        clock_in_work_date: latest.corrected_clock_in_work_date,
        clock_out_work_date: latest.corrected_clock_out_work_date
      }
      Timekeeping::PeriodLocks.shift_dates(shift, correction_dates)
    end

    def current_time
      @now || Time.current
    end

    # shift: the shift being written to, whose Guam clock-in date is checked
    # with the punch's own (an overnight shift can start on a date the native
    # writer does not own). extra_work_dates: further dates the write names.
    def capture_punch_at!(fresh_employee, kind: :open, shift: nil, extra_work_dates: [])
      # Use the precision that PostgreSQL stores for both evidence and rounding.
      occurred_at = current_time.floor(6)
      require_punch_date_eligible!(fresh_employee, occurred_at)
      work_dates = [ PayrollBusinessClock.date_for(occurred_at), shift&.clock_in_work_date, *extra_work_dates ].compact.uniq
      require_period_ownership_dates_open!(fresh_employee.company_id, work_dates, kind: kind)
      occurred_at
    end

    # The dated period ownership fence (p3.16, #889): native writes for a date
    # open only once the handoff is verified. A company without a fence is
    # untouched.
    def require_period_ownership_open!(company_id, instants, kind:)
      require_period_ownership_dates_open!(company_id, instants.map { |instant| PayrollBusinessClock.date_for(instant) }.uniq, kind: kind)
    end

    def require_period_ownership_dates_open!(company_id, work_dates, kind:)
      block = Timekeeping::PeriodOwnershipFence.native_block(company: company_id, work_dates: work_dates, kind: kind)
      raise ConflictError.new(block.code, block.message, details: block.details) if block
    end

    def require_punch_date_eligible!(fresh_employee, instant)
      termination = fresh_employee.termination_date
      raise AuthorizationError if termination && termination <= PayrollBusinessClock.date_for(instant)
    end

    # Ends the open break at the clock-out time for "End break & clock out".
    # Every refusal is decided before the first write, so a refused request
    # saves only its stored rejection. The long-break rule runs as on End
    # break, and the worker's lunch relief answer is kept.
    def close_active_break_for_clock_out!(
      locked_company:, subject:, shift:, occurred_at:, calendar:, action_key:,
      requested_break_id:, requested_relief:, user:, link:
    )
      brk = shift.breaks.where(company_id: locked_company.id).active.lock("FOR UPDATE").first
      return { rejection: [ "not_on_break", "You are not currently on a break." ] } unless brk
      if requested_break_id && brk.id != requested_break_id
        return { rejection: [ "break_mismatch", "Your active break changed. Refresh your clock status and try again." ] }
      end
      if occurred_at < brk.started_at
        return { rejection: [ "invalid_break_time", "Break end time cannot be earlier than break start time." ] }
      end
      if shift.breaks.where(company_id: locked_company.id).where.not(id: brk.id)
          .overlapping_interval(brk.started_at, occurred_at).exists?
        return { rejection: [ "overlapping_break", "This break overlaps an existing break on this shift." ] }
      end
      if brk.on_duty_meal? && requested_relief == true
        raise ValidationError.new("invalid_break_relief", "An on-duty meal cannot be marked as fully relieved of duty.")
      end

      rule, relief, comp = MealReliefPolicy.evaluate(
        policy: PolicySettings.for(locked_company),
        break_type: brk.break_type,
        started_at: brk.started_at,
        ended_at: occurred_at,
        requested_relief: requested_relief,
        worker_answer: nil,
        minimum_unpaid_meal_seconds: brk.minimum_unpaid_meal_seconds,
        break_id: brk.id
      )
      brk.update!(
        status: "completed",
        ended_at: occurred_at,
        end_work_date: calendar[:work_date],
        duration_seconds: comp[:duration_seconds],
        fully_relieved: comp[:fully_relieved],
        paid: comp[:paid],
        qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
        end_action_key: derived_child_action_key(action_key, "break_end"),
        end_capture_channel: "phone",
        **relief.attributes
      )
      reviews = []
      if rule[:long]
        reviews << LongBreakRule.record_review!(
          brk: brk,
          exception: rule[:exception],
          recorded_at: occurred_at,
          client_action_key: derived_child_action_key(action_key, "long_break_review"),
          channel: { capture_channel: "phone", actor_user: user, employee_account_link: link }
        )
        shift.association(:shift_exceptions).reset
      end
      shift.update!(status: "working")
      { break: brk, reviews: reviews }
    end

    def record_clock_evidence!(
      action_type:, response_status:, company:, activation:, subject:, employee:, shift:,
      user:, link:, occurred_at:, calendar:, action_key:, fingerprint:, existing_punches:,
      validated_choice: nil, validated_practice: nil, location_check: nil, closed_break: nil
    )
      punch = TimekeepingPunch.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        module_switch: activation,
        actor_user: user,
        employee_account_link: link,
        punch_type: action_type,
        capture_channel: "phone",
        occurred_at: occurred_at,
        work_date: calendar[:work_date],
        workweek_started_on: calendar[:workweek_started_on],
        timezone: calendar[:timezone],
        client_action_key: action_key,
        metadata: location_check ? { "location_check" => location_check } : {}
      )

      work_choice_record = if validated_choice
        TimekeepingWorkChoiceRecord.create!(
          company: company,
          clock_subject: subject,
          employee: employee,
          shift: shift,
          punch: punch,
          punch_type: punch.punch_type,
          capture_channel: punch.capture_channel,
          client_action_key: punch.client_action_key,
          worker_assignment: validated_choice.assignment,
          assignment_version: validated_choice.assignment.version,
          module_switch: activation,
          site: validated_choice.site,
          work_category: validated_choice.work_category,
          schedule: validated_choice.schedule,
          review_group: validated_choice.review_group,
          actor_user: user,
          employee_account_link: link,
          site_name_snapshot: validated_choice.site.name,
          work_category_name_snapshot: validated_choice.work_category.name,
          schedule_name_snapshot: validated_choice.schedule&.name,
          review_group_name_snapshot: validated_choice.review_group&.name,
          recorded_at: occurred_at,
          work_date: calendar[:work_date],
          timezone: calendar[:timezone],
          created_at: occurred_at
        )
      else
        shift.work_choice_record
      end

      if validated_practice
        Timekeeping::PracticeChoices.create_attribution!(
          company: company, subject: subject, employee: employee, shift: shift, punch: punch,
          selection: validated_practice, recorded_at: occurred_at, work_date: calendar[:work_date]
        )
        shift.association(:work_attribution).reset
      end

      if action_type == "clock_out"
        shift.association(:punches).reset
        Timekeeping::AutoApproval.evaluate_and_approve!(
          company: company,
          activation: activation,
          subject: subject,
          shift: shift,
          occurred_at: occurred_at,
          capture_channel: "phone"
        )
      end

      punches = existing_punches ? existing_punches + [ punch ] : shift.punches.not_undone.order(:occurred_at, :id).to_a
      related = load_related_shifts(company, subject, shift, occurred_at)
      payload = build_outcome_payload(
        action: action_type,
        action_key: action_key,
        shift: shift,
        punch: punch,
        punches: punches,
        related_shifts: related,
        now: occurred_at,
        work_choice: work_choice_record
      )
      if closed_break
        payload["break"] = serialize_break(closed_break[:break])
        payload["review_exceptions"] = closed_break[:reviews].map { |exception| ReviewExceptions.serialize_reference(exception) }
      end

      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        punch: punch,
        actor_user: user,
        employee_account_link: link,
        capture_channel: "phone",
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "succeeded",
        response_status: response_status,
        outcome_payload: payload
      )

      audit_clock_action!(
        user: user,
        company: company,
        employee: employee,
        action: "timekeeping_phone_clock##{action_type}",
        shift: shift,
        punch: punch,
        link: link,
        work_choice: work_choice_record,
        closed_break: closed_break&.fetch(:break)
      )

      Result.new(status_code: response_status, payload: payload, replayed: false)
    end

    def record_rejected_outcome!(
      action_type:, code:, message:, company:, subject:, employee:, user:, link:,
      action_key:, fingerprint:, capture_channel: "phone", details: {}
    )
      payload = { "code" => code, "error" => message }.merge(details)

      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: nil,
        punch: nil,
        actor_user: user,
        employee_account_link: link,
        capture_channel: capture_channel,
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "rejected",
        response_status: 409,
        outcome_payload: payload
      )

      Result.new(status_code: 409, payload: payload, replayed: false)
    end

    def record_non_punch_action!(
      action_type:, capture_channel:, response_status:, company:, subject:, employee:, shift:,
      user:, link:, action_key:, fingerprint:, payload:, audit_metadata: {}
    )
      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        punch: nil,
        actor_user: user,
        employee_account_link: link,
        capture_channel: capture_channel,
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "succeeded",
        response_status: response_status,
        outcome_payload: payload
      )

      AuditLog.record!(
        user: user,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_phone_clock##{action_type}",
        record_type: "TimekeepingShift",
        record_id: shift.id,
        event_category: "employee_portal",
        metadata: {
          shift_id: shift.id,
          clock_subject_id: shift.clock_subject_id,
          employee_id: employee.id,
          employee_account_link_id: link.id
        }.merge(audit_metadata)
      )

      Result.new(status_code: response_status, payload: payload, replayed: false)
    end

    def recover_outage_shift!(
      locked_company:, activation:, fresh_employee:, fresh_link:, fresh_user:, subject:,
      action_key:, fingerprint:, source:, reason:, clocked_in_at:, clocked_out_at:,
      parsed_breaks:, parsed_exceptions:, now:, validated_choice: nil, completed_work: false
    )
      entry_metadata = completed_work ? { "entry_kind" => COMPLETED_WORK_ENTRY } : {}
      overlapping = subject.shifts.where(company_id: locked_company.id)
        .overlapping_raw_or_effective_interval(clocked_in_at, clocked_out_at)
        .includes(:punches)
        .order(:id)
        .first
      if overlapping
        return record_rejected_outcome!(
          action_type: "manual_recovery",
          capture_channel: "manual_recovery",
          code: "overlapping_shift",
          message: completed_work ? "This work overlaps a shift you already have. Check the times." : "This recovered shift overlaps an existing shift.",
          details: { "conflicting_shift" => serialize_shift(overlapping, now: now) },
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          user: fresh_user,
          link: fresh_link,
          action_key: action_key,
          fingerprint: fingerprint
        )
      end

      in_calendar = resolve_calendar(locked_company.id, clocked_in_at)
      out_calendar = resolve_calendar(locked_company.id, clocked_out_at)

      # The long-break rule runs once per listed break, before the totals, so
      # a listed break over its limit is paid in everything validated below
      # (kiosk spec 8.11) [R4-SF1].
      policy = PolicySettings.for(locked_company)
      # Each listed break: the long-break rule with the worker's real answer,
      # then the company's no-question default (MealReliefPolicy).
      break_plans = parsed_breaks.map do |item|
        MealReliefPolicy.evaluate(
          policy: policy,
          break_type: item[:break_type],
          started_at: item[:started_at],
          ended_at: item[:ended_at],
          requested_relief: item[:fully_relieved],
          worker_answer: nil,
          minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS
        )
      end
      break_rules = break_plans.map(&:first)

      # Pre-compute break totals and validate exception eligibility before writing.
      simulated_breaks = parsed_breaks.each_with_index.map do |item, index|
        comp = break_plans[index][2]
        TimekeepingBreak.new(
          break_type: item[:break_type],
          minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS,
          status: "completed",
          started_at: item[:started_at],
          ended_at: item[:ended_at],
          duration_seconds: comp[:duration_seconds],
          fully_relieved: comp[:fully_relieved],
          paid: comp[:paid],
          qualifying_unpaid_meal: comp[:qualifying_unpaid_meal]
        )
      end
      computed = PolicyEvaluator.worked_seconds_for(
        clocked_in_at: clocked_in_at,
        clocked_out_at: clocked_out_at,
        breaks: simulated_breaks
      )

      window_shifts = load_related_shifts_for_interval(
        locked_company.id,
        subject,
        starts_at: clocked_in_at,
        ends_at: clocked_out_at,
        start_work_date: in_calendar[:work_date],
        end_work_date: out_calendar[:work_date]
      )

      virtual_shift = TimekeepingShift.new(
        clocked_in_at: clocked_in_at,
        clocked_out_at: clocked_out_at,
        clock_in_work_date: in_calendar[:work_date],
        clock_out_work_date: out_calendar[:work_date],
        workweek_started_on: in_calendar[:workweek_started_on],
        status: "completed",
        worked_seconds: computed[:worked_seconds]
      )

      exception_error = validate_recovery_exceptions_eligibility(
        parsed_exceptions: parsed_exceptions,
        target_shift: virtual_shift,
        target_breaks: simulated_breaks,
        existing_shifts: window_shifts,
        company_id: locked_company.id,
        now: now
      )
      if exception_error
        return record_rejected_outcome!(
          action_type: "manual_recovery",
          capture_channel: "manual_recovery",
          code: exception_error[:code],
          message: exception_error[:message],
          details: exception_error[:details] || {},
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          user: fresh_user,
          link: fresh_link,
          action_key: action_key,
          fingerprint: fingerprint
        )
      end

      shift = TimekeepingShift.create!(
        company: locked_company,
        clock_subject: subject,
        module_switch: activation,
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
      # Recovered work matches the schedule like a live clock-in (without the
      # window refusal), so the scheduled shift it covers counts as worked.
      Timekeeping::Attendance.record!(
        company: locked_company, clock_subject: subject, shift: shift, capture_channel: "worker_recovery",
        evaluation: Timekeeping::Attendance.evaluate_clock_in(company: locked_company, clock_subject: subject, at: clocked_in_at, enforce_window: false)
      )

      punch_in = TimekeepingPunch.create!(
        company: locked_company,
        clock_subject: subject,
        employee: fresh_employee,
        shift: shift,
        module_switch: activation,
        actor_user: fresh_user,
        employee_account_link: fresh_link,
        punch_type: "clock_in",
        capture_channel: "manual_recovery",
        occurred_at: clocked_in_at,
        work_date: in_calendar[:work_date],
        workweek_started_on: in_calendar[:workweek_started_on],
        timezone: in_calendar[:timezone],
        client_action_key: derived_child_action_key(action_key, "in"),
        metadata: { "recovery_source" => source, "reason" => reason }.merge(entry_metadata)
      )

      punch_out = TimekeepingPunch.create!(
        company: locked_company,
        clock_subject: subject,
        employee: fresh_employee,
        shift: shift,
        module_switch: activation,
        actor_user: fresh_user,
        employee_account_link: fresh_link,
        punch_type: "clock_out",
        capture_channel: "manual_recovery",
        occurred_at: clocked_out_at,
        work_date: out_calendar[:work_date],
        workweek_started_on: out_calendar[:workweek_started_on],
        timezone: out_calendar[:timezone],
        client_action_key: derived_child_action_key(action_key, "out"),
        metadata: { "recovery_source" => source, "reason" => reason }.merge(entry_metadata)
      )
      work_choice = if validated_choice
        Timekeeping::Assignments.record_recovered_choice!(selection: validated_choice, shift: shift, punch: punch_in,
          activation: activation)
      end

      reviews = []
      created_breaks = parsed_breaks.each_with_index.map do |item, index|
        b_in_cal = resolve_calendar(locked_company.id, item[:started_at])
        b_out_cal = resolve_calendar(locked_company.id, item[:ended_at])
        comp = break_plans[index][2]
        created = TimekeepingBreak.create!(
          company: locked_company,
          clock_subject: subject,
          employee: fresh_employee,
          shift: shift,
          module_switch: activation,
          actor_user: fresh_user,
          employee_account_link: fresh_link,
          break_type: item[:break_type],
          minimum_unpaid_meal_seconds: TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS,
          capture_channel: "manual_recovery",
          status: "completed",
          started_at: item[:started_at],
          ended_at: item[:ended_at],
          start_work_date: b_in_cal[:work_date],
          end_work_date: b_out_cal[:work_date],
          workweek_started_on: b_in_cal[:workweek_started_on],
          timezone: b_in_cal[:timezone],
          duration_seconds: comp[:duration_seconds],
          fully_relieved: comp[:fully_relieved],
          paid: comp[:paid],
          qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
          notes: item[:notes],
          start_action_key: derived_child_action_key(action_key, "bs#{index}"),
          end_action_key: derived_child_action_key(action_key, "be#{index}"),
          end_capture_channel: "manual_recovery",
          metadata: { "recovery_source" => source }.merge(entry_metadata),
          **break_plans[index][1].attributes
        )
        if break_rules[index][:long]
          reviews << LongBreakRule.record_review!(
            brk: created,
            exception: break_rules[index][:exception],
            recorded_at: now,
            client_action_key: derived_child_action_key(action_key, "lbr#{index}"),
            channel: { capture_channel: "manual_recovery", actor_user: fresh_user, employee_account_link: fresh_link }
          )
        end
        created
      end

      shift.association(:breaks).target = created_breaks
      related_with_new = window_shifts + [ shift ]
      created_exception_count = 0
      seen_resolved_exceptions = {}
      parsed_exceptions.each_with_index do |exc, index|
        evaluated = evaluate_worker_exception(
          exc_spec: exc,
          shift: shift,
          shift_breaks: created_breaks,
          related_shifts: related_with_new,
          company_id: locked_company.id,
          now: now
        )
        resolved_key = [ exc[:exception_type], evaluated[:work_date], evaluated[:related_shift]&.id ]
        next if seen_resolved_exceptions[resolved_key]
        next if duplicate_exception_exists?(
          company_id: locked_company.id,
          shift: shift,
          exception_type: exc[:exception_type],
          work_date: evaluated[:work_date],
          related_shift_id: evaluated[:related_shift]&.id,
          authority_kind: "worker_report"
        )

        seen_resolved_exceptions[resolved_key] = true
        create_worker_exception_row!(
          locked_company: locked_company,
          activation: activation,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          capture_channel: "manual_recovery",
          recorded_at: now,
          action_key: derived_child_action_key(action_key, "ex#{index}"),
          exc_spec: exc,
          evaluated: evaluated
        )
        created_exception_count += 1
      end

      changes_summary = {
        "summary" => completed_work ? "Logged completed work" : "Created recovered shift (#{source})",
        "before" => nil,
        "after" => {
          "status" => "completed",
          "clocked_in_at" => format_instant(shift.clocked_in_at, shift.timezone),
          "clocked_out_at" => format_instant(shift.clocked_out_at, shift.timezone),
          "worked_seconds" => shift.worked_seconds,
          "paid_break_seconds" => shift.paid_break_seconds,
          "unpaid_break_seconds" => shift.unpaid_break_seconds,
          "break_count" => created_breaks.length,
          "exception_count" => created_exception_count
        }
      }
      if work_choice
        changes_summary["after"].merge!("site_id" => work_choice.site_id.to_s, "work_category_id" => work_choice.work_category_id.to_s)
      end
      changes_summary.merge!(entry_metadata)

      recovery_event = TimekeepingRecoveryEvent.create!(
        company: locked_company,
        clock_subject: subject,
        employee: fresh_employee,
        shift: shift,
        module_switch: activation,
        actor_user: fresh_user,
        employee_account_link: fresh_link,
        recovery_kind: "outage_shift",
        recovery_source: source,
        reason: reason,
        occurred_at: now,
        work_date: shift.clock_in_work_date,
        workweek_started_on: shift.workweek_started_on,
        timezone: shift.timezone,
        client_action_key: action_key,
        changes_summary: changes_summary
      )

      payload = {
        "action" => "manual_recovery",
        "action_key" => action_key,
        "saved" => true,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "recovery" => serialize_recovery(recovery_event),
        "shift" => serialize_shift(
          shift,
          punches: [ punch_in, punch_out ],
          breaks: created_breaks,
          related_shifts: related_with_new,
          now: now,
          work_choice: work_choice
        ),
        "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) }
      }

      record_non_punch_action!(
        action_type: "manual_recovery",
        capture_channel: "manual_recovery",
        response_status: 201,
        company: locked_company,
        subject: subject,
        employee: fresh_employee,
        shift: shift,
        user: fresh_user,
        link: fresh_link,
        action_key: action_key,
        fingerprint: fingerprint,
        payload: payload,
        audit_metadata: {
          recovery_event_id: recovery_event.id,
          recovery_kind: "outage_shift",
          recovery_source: source,
          work_date: shift.clock_in_work_date.iso8601,
          timezone: shift.timezone
        }.merge(completed_work ? { entry_kind: COMPLETED_WORK_ENTRY } : {})
      )
    end

    def recover_missed_clock_out!(
      locked_company:, activation:, fresh_employee:, fresh_link:, fresh_user:, subject:,
      action_key:, fingerprint:, source:, reason:, shift_id:, clocked_out_at:,
      active_break_id:, active_break_ended_at:, active_break_fully_relieved:, parsed_exceptions:, now:
    )
      shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
        .lock("FOR UPDATE").find_by(id: shift_id)
      unless shift
        return record_rejected_outcome!(
          action_type: "manual_recovery",
          capture_channel: "manual_recovery",
          code: "shift_not_found",
          message: "Shift was not found.",
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          user: fresh_user,
          link: fresh_link,
          action_key: action_key,
          fingerprint: fingerprint
        )
      end

      plan = EarlierClockOut.plan(
        shift: shift,
        clocked_out_at: clocked_out_at,
        active_break_id: active_break_id,
        active_break_ended_at: active_break_ended_at,
        active_break_fully_relieved: active_break_fully_relieved,
        policy: PolicySettings.for(locked_company)
      )
      if plan.is_a?(EarlierClockOut::Rejection)
        raise ValidationError.new(plan.code, plan.message) if plan.invalid_request

        details = case plan.detail
        when :shift then { "shift" => serialize_shift(shift, now: now) }
        when :active_shift then { "active_shift" => serialize_shift(shift, now: now) }
        when :active_shift_and_break
          active = shift.breaks.where(company_id: locked_company.id).active.first
          { "active_shift" => serialize_shift(shift, now: now), "active_break" => active && serialize_break(active) }.compact
        when :conflicting_shift then { "conflicting_shift" => serialize_shift(plan.conflicting_shift, now: now) }
        else {}
        end
        return record_rejected_outcome!(
          action_type: "manual_recovery",
          capture_channel: "manual_recovery",
          code: plan.code,
          message: plan.message,
          details: details,
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          user: fresh_user,
          link: fresh_link,
          action_key: action_key,
          fingerprint: fingerprint
        )
      end
      active_break = plan.active_break
      simulated_completed_breaks = plan.simulated_breaks
      out_calendar = plan.out_calendar

      other_shifts = load_related_shifts_for_interval(
        locked_company.id,
        subject,
        starts_at: shift.clocked_in_at,
        ends_at: clocked_out_at,
        start_work_date: shift.clock_in_work_date,
        end_work_date: out_calendar[:work_date],
        exclude_shift_id: shift.id
      )

      virtual_closed = EarlierClockOut.virtual_closed_shift(plan)
      exception_error = validate_recovery_exceptions_eligibility(
        parsed_exceptions: parsed_exceptions,
        target_shift: virtual_closed,
        target_breaks: simulated_completed_breaks,
        existing_shifts: other_shifts,
        company_id: locked_company.id,
        now: now
      )
      if exception_error
        return record_rejected_outcome!(
          action_type: "manual_recovery",
          capture_channel: "manual_recovery",
          code: exception_error[:code],
          message: exception_error[:message],
          details: exception_error[:details] || {},
          company: locked_company,
          subject: subject,
          employee: fresh_employee,
          user: fresh_user,
          link: fresh_link,
          action_key: action_key,
          fingerprint: fingerprint
        )
      end

      before_snapshot = {
        "status" => shift.status,
        "clocked_out_at" => nil,
        "worked_seconds" => nil
      }
      if active_break
        before_snapshot["active_break"] = {
          "id" => active_break.id.to_s,
          "break_type" => active_break.break_type,
          "status" => active_break.status,
          "started_at" => format_instant(active_break.started_at, active_break.timezone)
        }
      end

      reviews = EarlierClockOut.apply!(
        plan,
        break_end_key: derived_child_action_key(action_key, "active_break_end"),
        review_key: derived_child_action_key(action_key, "long_break_review"),
        capture_channel: "manual_recovery",
        review_channel: { capture_channel: "manual_recovery", actor_user: fresh_user, employee_account_link: fresh_link },
        recorded_at: now
      )

      TimekeepingPunch.create!(
        company: locked_company,
        clock_subject: subject,
        employee: fresh_employee,
        shift: shift,
        module_switch: activation,
        actor_user: fresh_user,
        employee_account_link: fresh_link,
        punch_type: "clock_out",
        capture_channel: "manual_recovery",
        occurred_at: clocked_out_at,
        work_date: out_calendar[:work_date],
        workweek_started_on: out_calendar[:workweek_started_on],
        timezone: out_calendar[:timezone],
        client_action_key: derived_child_action_key(action_key, "out"),
        metadata: { "recovery_source" => source, "reason" => reason }
      )

      all_completed_breaks = shift.breaks.where(company_id: locked_company.id).completed.chronological.to_a
      shift.association(:breaks).target = all_completed_breaks
      related_with_shift = other_shifts + [ shift ]
      seen_resolved_exceptions = {}
      parsed_exceptions.each_with_index do |exc, index|
        evaluated = evaluate_worker_exception(
          exc_spec: exc,
          shift: shift,
          shift_breaks: all_completed_breaks,
          related_shifts: related_with_shift,
          company_id: locked_company.id,
          now: now
        )
        resolved_key = [ exc[:exception_type], evaluated[:work_date], evaluated[:related_shift]&.id ]
        next if seen_resolved_exceptions[resolved_key]
        next if duplicate_exception_exists?(
          company_id: locked_company.id,
          shift: shift,
          exception_type: exc[:exception_type],
          work_date: evaluated[:work_date],
          related_shift_id: evaluated[:related_shift]&.id,
          authority_kind: "worker_report"
        )

        seen_resolved_exceptions[resolved_key] = true
        create_worker_exception_row!(
          locked_company: locked_company,
          activation: activation,
          subject: subject,
          employee: fresh_employee,
          shift: shift,
          user: fresh_user,
          link: fresh_link,
          capture_channel: "manual_recovery",
          recorded_at: now,
          action_key: derived_child_action_key(action_key, "ex#{index}"),
          exc_spec: exc,
          evaluated: evaluated
        )
      end

      after_snapshot = {
        "status" => "completed",
        "clocked_out_at" => format_instant(shift.clocked_out_at, shift.timezone),
        "worked_seconds" => shift.worked_seconds,
        "paid_break_seconds" => shift.paid_break_seconds,
        "unpaid_break_seconds" => shift.unpaid_break_seconds
      }
      if active_break
        after_snapshot["closed_active_break"] = {
          "id" => active_break.id.to_s,
          "break_type" => active_break.break_type,
          "ended_at" => format_instant(active_break.ended_at, active_break.timezone),
          "duration_seconds" => active_break.duration_seconds,
          "fully_relieved" => active_break.fully_relieved,
          "paid" => active_break.paid?,
          "qualifying_unpaid_meal" => active_break.qualifying_unpaid_meal?
        }
      end

      changes_summary = {
        "summary" => active_break ? "Closed active break and shift with recovered clock-out (#{source})" : "Closed active shift with recovered clock-out (#{source})",
        "before" => before_snapshot,
        "after" => after_snapshot
      }

      recovery_event = TimekeepingRecoveryEvent.create!(
        company: locked_company,
        clock_subject: subject,
        employee: fresh_employee,
        shift: shift,
        module_switch: activation,
        actor_user: fresh_user,
        employee_account_link: fresh_link,
        recovery_kind: "missed_clock_out",
        recovery_source: source,
        reason: reason,
        occurred_at: now,
        work_date: shift.clock_in_work_date,
        workweek_started_on: shift.workweek_started_on,
        timezone: shift.timezone,
        client_action_key: action_key,
        changes_summary: changes_summary
      )

      shift.association(:punches).reset
      shift.association(:shift_exceptions).reset
      shift.association(:recovery_events).reset

      payload = {
        "action" => "manual_recovery",
        "action_key" => action_key,
        "saved" => true,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "recovery" => serialize_recovery(recovery_event),
        "shift" => serialize_shift(shift, related_shifts: related_with_shift, now: now),
        "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) }
      }

      record_non_punch_action!(
        action_type: "manual_recovery",
        capture_channel: "manual_recovery",
        response_status: 200,
        company: locked_company,
        subject: subject,
        employee: fresh_employee,
        shift: shift,
        user: fresh_user,
        link: fresh_link,
        action_key: action_key,
        fingerprint: fingerprint,
        payload: payload,
        audit_metadata: {
          recovery_event_id: recovery_event.id,
          recovery_kind: "missed_clock_out",
          recovery_source: source,
          work_date: shift.clock_in_work_date.iso8601,
          timezone: shift.timezone
        }
      )
    end

    def validate_recovery_exceptions_eligibility(parsed_exceptions:, target_shift:, target_breaks:, existing_shifts:, company_id:, now:)
      parsed_exceptions.each do |exc|
        evaluated = evaluate_worker_exception(
          exc_spec: exc,
          shift: target_shift,
          shift_breaks: target_breaks,
          related_shifts: existing_shifts,
          company_id: company_id,
          now: now
        )
        return evaluated[:error] if evaluated[:error]
      end
      nil
    end

    def evaluate_worker_exception(exc_spec:, shift:, shift_breaks:, related_shifts:, company_id:, now:, require_completed_pair: false, reject_ambiguous_pair: false)
      if exc_spec[:exception_type] == "meal_waiver"
        workday_eval = PolicyEvaluator.workday_evaluation_for_shift(
          shift: shift,
          related_shifts: related_shifts,
          now: now,
          breaks: shift_breaks
        )
        affected_dates = workday_eval[:dates]
        requested_date = exc_spec[:work_date]
        target_work_date = if requested_date.nil?
          if affected_dates.length == 1
            affected_dates.first
          else
            return {
              error: {
                code: "work_date_required",
                message: "Specify the Pacific/Guam work_date for a meal waiver on a shift that crosses midnight.",
                details: { "affected_work_dates" => affected_dates.map(&:iso8601) }
              }
            }
          end
        elsif affected_dates.include?(requested_date)
          requested_date
        else
          return {
            error: {
              code: "work_date_not_covered_by_shift",
              message: "The specified work_date has no compensable work time on this shift.",
              details: { "affected_work_dates" => affected_dates.map(&:iso8601) }
            }
          }
        end

        date_key = target_work_date.iso8601
        day_rational = workday_eval[:rationals].fetch(date_key)
        day_seconds = workday_eval[:breakdown].fetch(date_key)

        if day_rational > PolicyEvaluator::MEAL_WAIVER_MAX_WORKDAY_SECONDS
          return {
            error: {
              code: "meal_waiver_ineligible_duration",
              message: "A mutual meal waiver is only eligible for a workday of 6 hours or less.",
              details: {
                "work_date" => date_key,
                "workday_worked_seconds" => day_seconds,
                "workday_worked_breakdown" => workday_eval[:breakdown]
              }
            }
          }
        end

        target_calendar = resolve_calendar_for_date(company_id, target_work_date)
        metadata = {
          "work_date" => date_key,
          "workday_worked_seconds_at_capture" => day_seconds,
          "workday_worked_breakdown" => workday_eval[:breakdown],
          "governing_work_date" => date_key,
          "worker_reported_employer_consent" => exc_spec[:worker_reported_employer_consent] == true
        }
        {
          metadata: metadata,
          related_shift: nil,
          work_date: target_work_date,
          workweek_started_on: target_calendar[:workweek_started_on],
          error: nil
        }
      else
        split = PolicyEvaluator.split_shift_analysis(
          shift: shift,
          related_shifts: related_shifts,
          now: now
        )
        exceeding = split[:exceeding_pairs]
        eligible_pairs = require_completed_pair ? split[:exceeding_completed_pairs] : exceeding

        if exc_spec[:related_shift_id].present?
          selected_pair = eligible_pairs.find { |pair| pair[:related_shift_id] == exc_spec[:related_shift_id] }
          if selected_pair.nil? && require_completed_pair &&
              exceeding.any? { |pair| pair[:related_shift_id] == exc_spec[:related_shift_id] }
            return {
              error: {
                code: "split_shift_not_completed",
                message: "Both shifts in a split-shift pair must be completed before employer emergency attestation."
              }
            }
          end
        elsif reject_ambiguous_pair && eligible_pairs.length > 1
          return {
            error: {
              code: "ambiguous_split_shift_pair",
              message: "Multiple qualifying split-shift pairs exist for this shift. Specify related_shift_id.",
              details: {
                "qualifying_related_shift_ids" => eligible_pairs.map { |pair| pair[:related_shift_id].to_s }.sort
              }
            }
          }
        else
          selected_pair = eligible_pairs.max_by { |pair| pair[:span_rational] }
          if selected_pair.nil? && require_completed_pair && exceeding.any?
            return {
              error: {
                code: "split_shift_not_completed",
                message: "Both shifts in a split-shift pair must be completed before employer emergency attestation."
              }
            }
          end
        end

        unless selected_pair
          return {
            error: {
              code: "split_shift_required",
              message: "A split-shift extraordinary-emergency exception applies only to a qualifying split-shift span exceeding 14 hours within a 24-hour window."
            }
          }
        end

        {
          metadata: PolicyEvaluator.split_pair_metadata(selected_pair),
          related_shift: selected_pair[:related_shift],
          selected_pair: selected_pair,
          work_date: shift.clock_in_work_date,
          workweek_started_on: shift.workweek_started_on,
          error: nil
        }
      end
    end

    def duplicate_exception_exists?(company_id:, shift:, exception_type:, authority_kind:, work_date: nil, related_shift_id: nil, selected_pair: nil)
      if exception_type == "meal_waiver"
        shift.shift_exceptions.where(
          company_id: company_id,
          exception_type: "meal_waiver",
          work_date: work_date || shift.clock_in_work_date,
          authority_kind: authority_kind,
          related_shift_id: nil
        ).exists?
      else
        return false unless related_shift_id.present?

        pair_rows = TimekeepingShiftException.where(
          company_id: company_id,
          clock_subject_id: shift.clock_subject_id,
          exception_type: exception_type,
          authority_kind: authority_kind
        ).where(
          "(shift_id = :a AND related_shift_id = :b) OR (shift_id = :b AND related_shift_id = :a)",
          a: shift.id,
          b: related_shift_id
        )

        if authority_kind == "employer_attestation" && selected_pair.present?
          pair_rows.to_a.any? { |exc| PolicyEvaluator.exception_matches_split_pair?(exc, pair: selected_pair) }
        else
          pair_rows.exists?
        end
      end
    end

    def create_worker_exception_row!(
      locked_company:, activation:, subject:, employee:, shift:, user:, link:,
      capture_channel:, recorded_at:, action_key:, exc_spec:, evaluated:
    )
      TimekeepingShiftException.create!(
        company: locked_company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        related_shift: evaluated[:related_shift],
        module_switch: activation,
        actor_user: user,
        employee_account_link: link,
        exception_type: exc_spec[:exception_type],
        authority_kind: "worker_report",
        capture_channel: capture_channel,
        recorded_at: recorded_at,
        work_date: evaluated[:work_date] || shift.clock_in_work_date,
        workweek_started_on: evaluated[:workweek_started_on] || shift.workweek_started_on,
        timezone: shift.timezone,
        worker_consented: exc_spec[:worker_consented],
        employer_consented: false,
        extraordinary_emergency: exc_spec[:extraordinary_emergency],
        reason: exc_spec[:reason],
        evidence_summary: exc_spec[:evidence_summary],
        client_action_key: action_key,
        metadata: evaluated[:metadata]
      )
    end

    # Canonical lock order for employer exception attestation:
    #   Organization (FOR SHARE)
    #     -> Company (FOR SHARE)
    #     -> CompanyModuleSwitch (FOR SHARE via ModuleSwitch.with_open!)
    #     -> Employee (FOR SHARE, when subject is an employee)
    #     -> User (FOR SHARE, fresh actor)
    #     -> CompanyAssignment (FOR SHARE, actor's company assignment)
    #     -> reverify fresh staff authorization & company access uncached
    #     -> TimekeepingClockSubject (FOR UPDATE)
    #     -> TimekeepingShift (FOR UPDATE, ordered by id)
    def perform_employer_attestation!(
      shift_id:, exception_type:, action_key:, reason:, evidence_summary:,
      work_date: nil, related_shift_id: nil, expected_revision_token: nil,
      controller_path: "api/v1/admin/timekeeping_exception_attestations", action_name: "create"
    )
      key = normalize_action_key!(action_key)
      requested_shift_id = normalize_required_id!(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      requested_work_date = parse_optional_date!(work_date, code: "invalid_work_date", message: "Supply a valid YYYY-MM-DD Pacific/Guam work date.")
      requested_related_shift_id = normalize_optional_shift_id!(related_shift_id)
      normalized_type = normalize_exception_type!(exception_type)
      normalized_reason = normalize_required_text!(reason, code: "invalid_reason", message: "Provide a reason for this attestation.", max: MAX_REASON_LENGTH)
      normalized_evidence = normalize_required_text!(evidence_summary, code: "invalid_evidence_summary", message: "Provide supporting documentation for this attestation.", max: MAX_REASON_LENGTH)
      normalized_revision_token = normalize_optional_revision_token!(expected_revision_token)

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
              # Unlocked read to discover the worker (employee_id) before taking the
              # canonical Employee -> User -> CompanyAssignment -> Reviewer -> Subject -> Shift locks.
              shift_probe = TimekeepingShift.not_undone.where(company_id: locked_company.id)
                .joins(:clock_subject)
                .where(id: requested_shift_id)
                .pick(:clock_subject_id, "timekeeping_clock_subjects.employee_id")
              probed_subject_id, probed_employee_id = shift_probe

              locked_employee = if probed_employee_id.present?
                Employee.lock("FOR SHARE").find_by(id: probed_employee_id, company_id: locked_company.id)
              end

              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).lock("FOR SHARE").load
              fresh_actor.association(:organization).target = locked_organization if fresh_actor&.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor&.company_id == locked_company.id

              # A time supervisor reviews hours but never attests exceptions, even
              # through a caller that skipped the controller capability check.
              unless Timekeeping::ShiftReview.can_review_company?(
                user: fresh_actor,
                company: locked_company,
                request_method: "POST",
                action_name: action_name,
                controller_path: controller_path
              ) && StaffRolePolicy.allowed?(fresh_actor, :manage_client_configuration, company: locked_company)
                raise ForbiddenError.new(
                  "attestation_unauthorized",
                  "You are not authorized to attest timekeeping exceptions for this company."
                )
              end

              assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(
                company: locked_company,
                actor: fresh_actor,
                lock: "FOR SHARE"
              )
              if assigned_group_ids.empty?
                raise ForbiddenError.new(
                  "reviewer_scope_required",
                  "You are not assigned to any timekeeping review group for this company."
                )
              end

              raise ConflictError.new("shift_not_found", "Shift was not found.") unless probed_subject_id

              subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by!(
                id: probed_subject_id,
                company_id: locked_company.id
              )
              if subject.employee_id.present? && locked_employee&.id != subject.employee_id
                raise ConflictError.new("shift_not_found", "Shift subject changed; retry attestation.")
              end

              # Dual-role worker self-attestation is always prohibited.
              if subject.employee_id.present? &&
                  EmployeeAccountLink.where(
                    company_id: locked_company.id,
                    employee_id: subject.employee_id,
                    user_id: fresh_actor.id
                  ).exists?
                raise ForbiddenError.new(
                  "self_attestation_forbidden",
                  "A worker cannot attest their own timekeeping exception."
                )
              end

              shift_ids_to_lock = [
                requested_shift_id,
                (requested_related_shift_id if normalized_type == "split_shift_emergency")
              ].compact.uniq.sort
              locked_shifts = TimekeepingShift.not_undone.where(
                company_id: locked_company.id,
                clock_subject_id: subject.id,
                id: shift_ids_to_lock
              ).order(:id).lock("FOR UPDATE").to_a
              shift = locked_shifts.find { |row| row.id == requested_shift_id }
              raise ConflictError.new("shift_not_found", "Shift was not found.") unless shift

              unless Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                shift: shift,
                assigned_group_ids: assigned_group_ids,
                allow_unassigned: false,
                lock: "FOR SHARE"
              )
                raise ForbiddenError.new(
                  "review_group_unauthorized",
                  "You are not assigned to the review group for this shift."
                )
              end

              if normalized_type == "split_shift_emergency" && requested_related_shift_id.present?
                requested_related = locked_shifts.find { |row| row.id == requested_related_shift_id }
                if requested_related && !Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                  shift: requested_related,
                  assigned_group_ids: assigned_group_ids,
                  allow_unassigned: false,
                  lock: "FOR SHARE"
                )
                  raise ForbiddenError.new(
                    "review_group_unauthorized",
                    "You are not assigned to the review group for the paired shift."
                  )
                end
              end

              fp_params = {
                actor_user_id: fresh_actor.id,
                shift_id: requested_shift_id,
                exception_type: normalized_type,
                reason: normalized_reason,
                evidence_summary: normalized_evidence
              }
              fp_params[:work_date] = requested_work_date.iso8601 if normalized_type == "meal_waiver" && requested_work_date
              fp_params[:related_shift_id] = requested_related_shift_id if normalized_type == "split_shift_emergency" && requested_related_shift_id
              fp_params[:expected_revision_token] = normalized_revision_token if normalized_revision_token.present?
              fingerprint = build_extended_fingerprint(
                channel: "employer_review",
                action_type: "attest_exception",
                company_id: locked_company.id,
                clock_subject_id: subject.id,
                params: fp_params
              )

              historical_assignments = TimekeepingWorkerAssignment
                .where(company_id: locked_company.id, clock_subject_id: subject.id)
                .to_a
                .group_by(&:clock_subject_id)

              # Idempotent retry: verify request binding, re-authorize any recorded
              # paired shift (including auto-resolved pairs) under held locks, and
              # apply the central visibility projector without mutating history.
              # Runs BEFORE checking mutable revision/policy facts so exact replays
              # with original inputs/tokens succeed even if evidence subsequently changes.
              existing_action = TimekeepingClockAction.find_by(
                company_id: locked_company.id,
                clock_subject_id: subject.id,
                action_key: key
              )
              if existing_action
                unless existing_action.action_type == "attest_exception" &&
                    ActiveSupport::SecurityUtils.secure_compare(existing_action.request_fingerprint, fingerprint)
                  raise ConflictError.new(
                    "clock_action_key_reused",
                    "This action key was already used for a different clock action."
                  )
                end

                replay_accessible_ids = Set.new([ shift.id ])
                recorded_exc = TimekeepingShiftException.find_by(
                  company_id: locked_company.id,
                  clock_subject_id: subject.id,
                  client_action_key: derived_child_action_key(key, "emp_attest")
                )
                recorded_related_id = recorded_exc&.related_shift_id ||
                  existing_action.outcome_payload&.dig("exception", "related_shift_id")&.to_i&.nonzero?
                if recorded_related_id
                  recorded_related_shift = locked_shifts.find { |row| row.id == recorded_related_id } ||
                    TimekeepingShift.where(
                      company_id: locked_company.id,
                      clock_subject_id: subject.id
                    ).lock("FOR UPDATE").find_by(id: recorded_related_id)
                  unless recorded_related_shift && Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                    shift: recorded_related_shift,
                    assigned_group_ids: assigned_group_ids,
                    allow_unassigned: false,
                    lock: "FOR SHARE"
                  )
                    raise ForbiddenError.new(
                      "review_group_unauthorized",
                      "You are not assigned to the review group for the paired shift."
                    )
                  end
                  replay_accessible_ids << recorded_related_shift.id
                end

                cached_exc_shift_ids = Array(existing_action.outcome_payload&.dig("shift", "exceptions")).flat_map do |row|
                  next [] unless row.is_a?(Hash)

                  [ row["shift_id"], row["related_shift_id"] ].filter_map do |val|
                    str = val.to_s.strip
                    str.to_i if str.match?(/\A[1-9]\d*\z/)
                  end
                end.uniq - replay_accessible_ids.to_a

                if cached_exc_shift_ids.any?
                  TimekeepingShift.where(
                    company_id: locked_company.id,
                    clock_subject_id: subject.id,
                    id: cached_exc_shift_ids
                  ).includes(:work_choice_record).each do |cached_shift|
                    if Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                      shift: cached_shift,
                      assigned_group_ids: assigned_group_ids,
                      allow_unassigned: false,
                      historical_assignments_by_subject: historical_assignments
                    )
                      replay_accessible_ids << cached_shift.id
                    end
                  end
                end

                projected_replay = Timekeeping::ReviewVisibility.project_attestation_replay_payload(
                  cached_payload: existing_action.outcome_payload,
                  accessible_shift_ids: replay_accessible_ids
                )

                next Result.new(
                  status_code: existing_action.response_status,
                  payload: projected_replay,
                  replayed: true
                )
              end

              refuse_locked_exception_dates!(
                locked_company.id, shift,
                work_date: (requested_work_date if normalized_type == "meal_waiver"),
                related_shift: (locked_shifts.find { |row| row.id == requested_related_shift_id } if normalized_type == "split_shift_emergency")
              )

              if normalized_revision_token.nil?
                raise ValidationError.new(
                  "invalid_expected_revision",
                  "Supply expected_revision_token from the current shift source_revision."
                )
              end

              now = Time.current.floor(6)
              shift_breaks = shift.breaks.not_undone.where(company_id: locked_company.id).chronological.to_a
              snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(
                company: locked_company,
                shift: shift,
                now: now,
                breaks: shift_breaks
              )
              if normalized_revision_token != snapshot[:revision_token]
                raise ConflictError.new(
                  "stale_review_revision",
                  "This shift or its review evidence was updated. Refresh to inspect the latest evidence before attesting.",
                  details: {
                    "current_correction_revision" => snapshot[:correction_revision],
                    "current_decision_number" => snapshot[:decision_number],
                    "current_revision_token" => snapshot[:revision_token],
                    "expected_revision_token" => normalized_revision_token
                  }
                )
              end

              effective_shift = snapshot[:effective_proxy]
              dated_meal_waivers = snapshot[:dated_meal_waivers]
              related = load_effective_related_shifts(locked_company, subject, shift, effective_shift, now)

              accessible_related = related.select do |other|
                other.id == shift.id || Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                  shift: other,
                  assigned_group_ids: assigned_group_ids,
                  allow_unassigned: false,
                  historical_assignments_by_subject: historical_assignments
                )
              end
              accessible_related_ids = accessible_related.map(&:id).to_set
              dated_meal_waivers.each do |exc|
                next if accessible_related_ids.include?(exc.shift_id)
                next unless exc.shift.present? && Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                  shift: exc.shift,
                  assigned_group_ids: assigned_group_ids,
                  allow_unassigned: false,
                  historical_assignments_by_subject: historical_assignments
                )

                accessible_related_ids << exc.shift_id
              end

              effective_related = related.map do |other|
                other.id == shift.id ? effective_shift : Timekeeping::ShiftReview.effective_shift_proxy_for(other)
              end
              accessible_effective_related = accessible_related.map do |other|
                other.id == shift.id ? effective_shift : Timekeeping::ShiftReview.effective_shift_proxy_for(other)
              end

              exc_spec = {
                exception_type: normalized_type,
                work_date: normalized_type == "meal_waiver" ? requested_work_date : nil,
                related_shift_id: normalized_type == "split_shift_emergency" ? requested_related_shift_id : nil,
                reason: normalized_reason,
                evidence_summary: normalized_evidence,
                worker_consented: false,
                worker_reported_employer_consent: false,
                extraordinary_emergency: normalized_type == "split_shift_emergency"
              }
              evaluated = evaluate_worker_exception(
                exc_spec: exc_spec,
                shift: effective_shift,
                shift_breaks: shift_breaks,
                related_shifts: effective_related,
                company_id: locked_company.id,
                now: now,
                require_completed_pair: normalized_type == "split_shift_emergency",
                reject_ambiguous_pair: normalized_type == "split_shift_emergency"
              )
              if evaluated[:error]
                full_workday_eval = PolicyEvaluator.workday_evaluation_for_shift(
                  shift: effective_shift,
                  related_shifts: effective_related,
                  now: now,
                  breaks: shift_breaks
                )
                scoped_workday_eval = PolicyEvaluator.workday_evaluation_for_shift(
                  shift: effective_shift,
                  related_shifts: accessible_effective_related,
                  now: now,
                  breaks: shift_breaks
                )
                has_inaccessible_day = Timekeeping::ReviewVisibility.inaccessible_day_context?(
                  full_workday_eval: full_workday_eval,
                  scoped_workday_eval: scoped_workday_eval
                )
                error_code = evaluated[:error][:code]
                if error_code == "split_shift_not_completed" && requested_related_shift_id.nil?
                  full_split = PolicyEvaluator.split_shift_analysis(
                    shift: effective_shift,
                    related_shifts: effective_related,
                    now: now
                  )
                  unless full_split[:exceeding_pairs].any? { |pair| accessible_related_ids.include?(pair[:related_shift_id]) }
                    raise ForbiddenError.new(
                      "review_group_unauthorized",
                      "You are not assigned to the review group for the paired shift."
                    )
                  end
                end
                error_details = Timekeeping::ReviewVisibility.project_attestation_error_details(
                  code: error_code,
                  details: evaluated[:error][:details],
                  accessible_shift_ids: accessible_related_ids,
                  scoped_workday_eval: scoped_workday_eval,
                  has_inaccessible_day_context: has_inaccessible_day
                )
                if error_code == "ambiguous_split_shift_pair" && error_details["qualifying_related_shift_ids"].is_a?(Array) &&
                    error_details["qualifying_related_shift_ids"].empty?
                  raise ForbiddenError.new(
                    "review_group_unauthorized",
                    "You are not assigned to the review group for the paired shift."
                  )
                end
                raise ConflictError.new(
                  error_code,
                  evaluated[:error][:message],
                  details: error_details
                )
              end

              real_related_shift = nil
              if normalized_type == "split_shift_emergency" && evaluated[:related_shift]
                real_related_shift = locked_shifts.find { |s| s.id == evaluated[:related_shift].id } ||
                  TimekeepingShift.where(
                    company_id: locked_company.id,
                    clock_subject_id: subject.id
                  ).lock("FOR UPDATE").find_by(id: evaluated[:related_shift].id)
                unless real_related_shift && Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
                  shift: real_related_shift,
                  assigned_group_ids: assigned_group_ids,
                  allow_unassigned: false,
                  lock: "FOR SHARE"
                )
                  raise ForbiddenError.new(
                    "review_group_unauthorized",
                    "You are not assigned to the review group for the paired shift."
                  )
                end

                if requested_related_shift_id.nil?
                  refuse_locked_exception_dates!(locked_company.id, real_related_shift)
                end
              end

              # Deny the same actor who submitted worker evidence from approving both sides.
              if same_actor_submitted_worker_evidence?(
                company_id: locked_company.id,
                subject: subject,
                shift: shift,
                exception_type: normalized_type,
                work_date: evaluated[:work_date],
                related_shift_id: real_related_shift&.id,
                actor_user_id: fresh_actor.id
              )
                raise ForbiddenError.new(
                  "self_attestation_forbidden",
                  "The same actor who submitted worker evidence cannot record employer attestation."
                )
              end

              if duplicate_exception_exists?(
                company_id: locked_company.id,
                shift: shift,
                exception_type: normalized_type,
                work_date: evaluated[:work_date],
                related_shift_id: real_related_shift&.id,
                selected_pair: evaluated[:selected_pair],
                authority_kind: "employer_attestation"
              )
                raise ConflictError.new("exception_already_recorded", "Employer attestation has already been recorded for this exception.")
              end

              attestation_metadata = evaluated[:metadata].except("worker_reported_employer_consent").merge(
                "attested_by_role" => fresh_actor.role,
                "attested_by_user_id" => fresh_actor.id.to_s,
                "attestation_request_fingerprint" => fingerprint
              )
              exception_row = TimekeepingShiftException.create!(
                company: locked_company,
                clock_subject: subject,
                employee_id: subject.employee_id,
                shift: shift,
                related_shift: real_related_shift,
                module_switch: activation,
                actor_user: fresh_actor,
                employee_account_link: nil,
                exception_type: normalized_type,
                authority_kind: "employer_attestation",
                capture_channel: "employer_review",
                recorded_at: now,
                work_date: evaluated[:work_date],
                workweek_started_on: evaluated[:workweek_started_on],
                timezone: shift.timezone,
                worker_consented: false,
                employer_consented: normalized_type == "meal_waiver",
                extraordinary_emergency: normalized_type == "split_shift_emergency",
                reason: normalized_reason,
                evidence_summary: normalized_evidence,
                client_action_key: derived_child_action_key(key, "emp_attest"),
                metadata: attestation_metadata
              )

              accessible_related_ids << real_related_shift.id if real_related_shift

              shift.association(:shift_exceptions).reset
              refreshed_exceptions = shift.shift_exceptions.where(company_id: locked_company.id).includes(:actor_user, :kiosk_device).to_a
              refreshed_effective_shift = Timekeeping::ShiftReview.effective_shift_proxy_for(
                shift,
                breaks: shift_breaks,
                exceptions: refreshed_exceptions
              )
              refreshed_full_related = effective_related.map do |other|
                other.id == shift.id ? refreshed_effective_shift : other
              end

              # Calculate exception statuses (authorization_status, effective_eligible)
              # from complete internal policy results (including worker consent on any
              # peer shift), then filter serialized exceptions to group-authorized rows
              # and strip historical multi-shift aggregates.
              serialized_shift = serialize_shift(
                shift,
                breaks: shift_breaks,
                exceptions: refreshed_exceptions,
                related_shifts: accessible_related,
                policy_shift: refreshed_effective_shift,
                policy_related_shifts: refreshed_full_related,
                extra_exceptions: dated_meal_waivers,
                now: now
              )
              serialized_shift["policy_summary"] = Timekeeping::ReviewVisibility.sanitize_historical_policy_summary(
                serialized_shift["policy_summary"]
              )
              serialized_shift["exceptions"] = serialized_shift["exceptions"]
                .select { |row| Timekeeping::ReviewVisibility.exception_payload_accessible?(row, accessible_shift_ids: accessible_related_ids) }
                .map { |row| Timekeeping::ReviewVisibility.project_serialized_exception_hash(row) }
              serialized_exception = serialized_shift["exceptions"].find { |row| row["id"] == exception_row.id.to_s }
              payload = {
                "action" => "attest_exception",
                "action_key" => key,
                "saved" => true,
                "status" => shift.status,
                "timezone" => shift.timezone,
                "exception" => serialized_exception,
                "shift" => serialized_shift
              }

              TimekeepingClockAction.create!(
                company: locked_company,
                clock_subject: subject,
                employee_id: subject.employee_id,
                shift: shift,
                punch: nil,
                actor_user: fresh_actor,
                employee_account_link: nil,
                capture_channel: "employer_review",
                action_type: "attest_exception",
                action_key: key,
                request_fingerprint: fingerprint,
                outcome_kind: "succeeded",
                response_status: 201,
                outcome_payload: payload
              )

              AuditLog.record!(
                user: fresh_actor,
                organization_id: locked_company.organization_id,
                company_id: locked_company.id,
                action: "timekeeping_phone_clock#attest_exception",
                record_type: "TimekeepingShift",
                record_id: shift.id,
                event_category: "payroll_admin",
                metadata: {
                  shift_id: shift.id,
                  clock_subject_id: subject.id,
                  employee_id: subject.employee_id,
                  exception_id: exception_row.id,
                  exception_type: exception_row.exception_type,
                  authority_kind: exception_row.authority_kind,
                  related_shift_id: exception_row.related_shift_id,
                  work_date: exception_row.work_date.iso8601,
                  timezone: exception_row.timezone,
                  actor_user_id: fresh_actor.id,
                  actor_role: fresh_actor.role,
                  action_key: key,
                  request_fingerprint: fingerprint
                }
              )

              Result.new(status_code: 201, payload: payload, replayed: false)
            end
          end
        end
      end
    rescue PolicyEvaluator::AmbiguousCrossDateAllocationError
      raise ConflictError.new(
        "ambiguous_cross_date_unpaid_break",
        PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      )
    rescue ActiveRecord::RecordNotUnique => error
      handle_unique_or_exclusion_error!(error)
    rescue ActiveRecord::StatementInvalid => error
      raise unless error.cause.is_a?(PG::ExclusionViolation) || error.cause.is_a?(PG::UniqueViolation)

      handle_unique_or_exclusion_error!(error)
    end

    def same_actor_submitted_worker_evidence?(company_id:, subject:, shift:, exception_type:, work_date:, related_shift_id:, actor_user_id:)
      scope = TimekeepingShiftException.where(
        company_id: company_id,
        clock_subject_id: subject.id,
        exception_type: exception_type,
        authority_kind: "worker_report",
        actor_user_id: actor_user_id
      )
      if exception_type == "meal_waiver"
        scope.where(work_date: work_date).exists?
      else
        scope.where(
          "(shift_id = :a AND related_shift_id = :b) OR (shift_id = :b AND related_shift_id = :a)",
          a: shift.id,
          b: related_shift_id
        ).exists?
      end
    end

    def with_consistent_read_snapshot
      if TimekeepingShift.connection.open_transactions.zero?
        TimekeepingShift.transaction(isolation: :repeatable_read) do
          TimekeepingShift.connection.execute("SET TRANSACTION READ ONLY")
          yield
        end
      else
        yield
      end
    end

    def load_related_shifts(locked_company, subject, shift, now)
      anchor_end = shift.clocked_out_at || now
      end_work_date = shift.clock_out_work_date || PayrollBusinessClock.date_for(anchor_end)
      load_related_shifts_for_interval(
        locked_company.id,
        subject,
        starts_at: shift.clocked_in_at,
        ends_at: anchor_end,
        start_work_date: shift.clock_in_work_date,
        end_work_date: end_work_date
      )
    end

    def load_effective_related_shifts(locked_company, subject, shift, effective_shift, now)
      anchor_end = effective_shift.clocked_out_at || now
      end_work_date = effective_shift.clock_out_work_date || PayrollBusinessClock.date_for(anchor_end)
      first_day_start, = PolicyEvaluator.guam_day_bounds(effective_shift.clock_in_work_date)
      _, last_day_end = PolicyEvaluator.guam_day_bounds(end_work_date)
      window_start = [ first_day_start, effective_shift.clocked_in_at - 24.hours ].min
      window_end = [ last_day_end, anchor_end + 24.hours ].max

      rows = subject.shifts.not_undone.where(company_id: locked_company.id)
        .joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT c.corrected_clocked_in_at, c.corrected_clocked_out_at " \
          "  FROM timekeeping_shift_corrections c " \
          "  WHERE c.company_id = timekeeping_shifts.company_id " \
          "    AND c.shift_id = timekeeping_shifts.id " \
          "  ORDER BY c.revision_number DESC, c.id DESC " \
          "  LIMIT 1" \
          ") latest_corr ON TRUE"
        )
        .where(
          "COALESCE(latest_corr.corrected_clocked_in_at, timekeeping_shifts.clocked_in_at) < ? " \
          "AND (COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at) IS NULL " \
          "OR COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at) > ?)",
          window_end,
          window_start
        )
        .includes(:breaks, { shift_exceptions: %i[actor_user kiosk_device] }, :corrections, :work_choice_record)
        .to_a

      rows.reject! { |row| row.id == shift.id }
      rows << shift
      rows
    end

    def load_related_shifts_for_interval(company_id, subject, starts_at:, ends_at:, start_work_date:, end_work_date:, exclude_shift_id: nil)
      first_day_start, = PolicyEvaluator.guam_day_bounds(start_work_date)
      _, last_day_end = PolicyEvaluator.guam_day_bounds(end_work_date)
      window_start = [ first_day_start, starts_at - 24.hours ].min
      window_end = [ last_day_end, ends_at + 24.hours ].max

      scope = subject.shifts.not_undone.where(company_id: company_id)
        .where("clocked_in_at < ? AND (clocked_out_at IS NULL OR clocked_out_at > ?)", window_end, window_start)
      scope = scope.where.not(id: exclude_shift_id) if exclude_shift_id
      scope.includes(:breaks, { shift_exceptions: %i[actor_user kiosk_device] }).to_a
    end

    def load_related_shifts_for_batch(company_id, subject, snapshot, now)
      return [] if snapshot.empty?

      min_start = snapshot.map(&:clocked_in_at).min
      max_end = snapshot.map { |s| s.clocked_out_at || now }.max
      min_date = snapshot.map(&:clock_in_work_date).min
      max_date = snapshot.map { |s| s.clock_out_work_date || PayrollBusinessClock.date_for(s.clocked_out_at || now) }.max

      first_day_start, = PolicyEvaluator.guam_day_bounds(min_date)
      _, last_day_end = PolicyEvaluator.guam_day_bounds(max_date)
      window_start = [ first_day_start, min_start - 24.hours ].min
      window_end = [ last_day_end, max_end + 24.hours ].max

      snapshot_ids = snapshot.map(&:id)
      extra = subject.shifts.not_undone.where(company_id: company_id)
        .where.not(id: snapshot_ids)
        .where("clocked_in_at < ? AND (clocked_out_at IS NULL OR clocked_out_at > ?)", window_end, window_start)
        .includes(:breaks, { shift_exceptions: %i[actor_user kiosk_device] })
        .to_a

      snapshot + extra
    end

    # Disjoint internal namespace: ACTION_KEY_PATTERN forbids "/", so an internal
    # derived child key can never collide with any valid user-supplied action_key.
    def derived_child_action_key(action_key, suffix)
      digest = Digest::SHA256.hexdigest("#{action_key}/#{suffix}")
      "internal/mr/#{suffix}/#{digest}"
    end

    def replay_or_conflict!(locked_company, subject, action_key, expected_action_type, expected_fingerprint)
      existing = TimekeepingClockAction.find_by(
        company_id: locked_company.id,
        clock_subject_id: subject.id,
        action_key: action_key
      )
      return nil unless existing

      unless existing.action_type == expected_action_type &&
          ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, expected_fingerprint)
        raise ConflictError.new(
          "clock_action_key_reused",
          "This action key was already used for a different clock action."
        )
      end

      Result.new(
        status_code: existing.response_status,
        payload: existing.outcome_payload,
        replayed: true
      )
    end

    def normalize_optional_revision_token!(raw)
      return nil if raw.nil?
      unless raw.is_a?(String)
        raise ValidationError.new(
          "invalid_expected_revision",
          "Supply expected_revision_token from the current shift source_revision."
        )
      end

      token = raw.strip
      return nil if token.empty?
      if token.length > 160
        raise ValidationError.new(
          "invalid_expected_revision",
          "Supply expected_revision_token from the current shift source_revision."
        )
      end

      token
    end

    def normalize_action_key!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      unless value.present? && value.length <= MAX_ACTION_KEY_LENGTH && value.match?(ACTION_KEY_PATTERN)
        raise ValidationError.new(
          "invalid_action_key",
          "Supply a valid action key (1 to 128 letters, numbers, dots, underscores, colons, or hyphens)."
        )
      end

      value
    end

    def normalize_optional_shift_id!(raw)
      normalize_optional_id!(raw, code: "invalid_shift_id", message: "Supply a valid shift ID.")
    end

    def normalize_optional_id!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
      unless text.match?(POSITIVE_ID_PATTERN) && text.to_i <= 2**63 - 1
        raise ValidationError.new(code, message)
      end

      text.to_i
    end

    def normalize_required_id!(raw, code:, message:)
      value = normalize_optional_id!(raw, code: code, message: message)
      raise ValidationError.new(code, message) if value.nil?

      value
    end

    def normalize_company_break_type_id!(raw)
      return nil if raw.nil? || raw == ""

      id = Integer(raw.to_s, 10, exception: false)
      raise ValidationError.new("invalid_break_type", "Choose a break this time clock offers.") unless id&.positive? && id <= 2**63 - 1

      id
    end

    def normalize_break_type!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      unless TimekeepingBreak::BREAK_TYPES.include?(value)
        raise ValidationError.new("invalid_break_type", "Choose a valid break type: paid_rest, unpaid_meal, or on_duty_meal.")
      end

      value
    end

    def normalize_exception_type!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      unless %w[meal_waiver split_shift_emergency].include?(value)
        raise ValidationError.new("invalid_exception_type", "Choose a valid exception type: meal_waiver or split_shift_emergency.")
      end

      value
    end

    def normalize_recovery_kind!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      unless TimekeepingRecoveryEvent::RECOVERY_KINDS.include?(value)
        raise ValidationError.new("invalid_recovery_kind", "Choose a valid recovery kind: outage_shift or missed_clock_out.")
      end

      value
    end

    def normalize_recovery_source!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      unless TimekeepingRecoveryEvent::RECOVERY_SOURCES.include?(value)
        raise ValidationError.new("invalid_recovery_source", "Choose a valid recovery source: outage, missed_punch, device_offline, or location_blocked.")
      end

      value
    end

    def normalize_optional_notes!(raw)
      return nil if raw.nil?

      value = raw.is_a?(String) ? raw.strip : ""
      return nil if value.empty?
      raise ValidationError.new("invalid_notes", "Notes must be #{MAX_NOTES_LENGTH} characters or fewer.") if value.length > MAX_NOTES_LENGTH

      value
    end

    def normalize_optional_text!(raw, code:, message:, max:)
      return nil if raw.nil?
      raise ValidationError.new(code, message) unless raw.is_a?(String)

      value = raw.strip
      return nil if value.empty?
      raise ValidationError.new(code, message) if value.length > max

      value
    end

    def normalize_required_text!(raw, code:, message:, max:)
      value = raw.is_a?(String) ? raw.strip : ""
      raise ValidationError.new(code, message) if value.empty? || value.length > max

      value
    end

    def parse_required_instant!(raw, code:, message:)
      if raw.is_a?(Time) || raw.is_a?(ActiveSupport::TimeWithZone)
        return raw.utc.floor(6)
      end

      value = raw.is_a?(String) ? raw.strip : ""
      raise ValidationError.new(code, message) if value.empty?

      parsed = Time.iso8601(value).utc.floor(6)
      parsed
    rescue ArgumentError
      raise ValidationError.new(code, message)
    end

    def parse_optional_instant!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      parse_required_instant!(raw, code: code, message: message)
    end

    def parse_optional_date!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
      return raw if raw.is_a?(Date) && !raw.is_a?(DateTime)

      value = raw.is_a?(String) ? raw.strip : ""
      raise ValidationError.new(code, message) unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(value)
    rescue Date::Error, ArgumentError
      raise ValidationError.new(code, message)
    end

    # Closed-set boolean parser: accepts JSON true/false, nil/blank, or exact
    # "true"/"false" strings. Never casts unrecognized strings like "unknown"
    # to true.
    def parse_strict_boolean!(raw, code:, message:)
      return nil if raw.nil?
      return true if raw == true
      return false if raw == false

      if raw.is_a?(String)
        trimmed = raw.strip
        return nil if trimmed.empty?
        return true if trimmed.casecmp?("true")
        return false if trimmed.casecmp?("false")
      end

      raise ValidationError.new(code, message)
    end

    def normalize_break_relief!(fully_relieved:, interrupted:)
      relieved_val = parse_strict_boolean!(
        fully_relieved,
        code: "invalid_break_relief",
        message: "Supply true or false for fully_relieved."
      )
      interrupted_val = parse_strict_boolean!(
        interrupted,
        code: "invalid_break_relief",
        message: "Supply true or false for interrupted."
      )
      return nil if relieved_val.nil? && interrupted_val.nil?

      if relieved_val == true && interrupted_val == true
        raise ValidationError.new("invalid_break_relief", "A break cannot be both interrupted and fully relieved of duty.")
      end
      return false if interrupted_val == true
      return relieved_val unless relieved_val.nil?

      nil
    end

    def normalize_recovery_breaks!(raw)
      return [] if raw.nil?
      raise ValidationError.new("invalid_breaks", "Breaks must be a list.") unless raw.is_a?(Array)
      raise ValidationError.new("invalid_breaks", "Too many breaks in a single recovery.") if raw.length > 10

      raw.map do |item|
        raise ValidationError.new("invalid_breaks", "Each break must be an object.") unless item.is_a?(Hash)

        item_str = item.stringify_keys
        break_type = normalize_break_type!(item_str["break_type"])
        started_at = parse_required_instant!(item_str["started_at"], code: "invalid_break_time", message: "Supply a valid break start timestamp.")
        ended_at = parse_required_instant!(item_str["ended_at"], code: "invalid_break_time", message: "Supply a valid break end timestamp.")
        raise ValidationError.new("invalid_break_time", "Break end time cannot be earlier than break start time.") if ended_at < started_at

        relief = normalize_break_relief!(
          fully_relieved: item_str["fully_relieved"],
          interrupted: item_str["interrupted"]
        )
        if break_type == "on_duty_meal" && relief == true
          raise ValidationError.new("invalid_break_relief", "An on-duty meal cannot be marked as fully relieved of duty.")
        end

        {
          break_type: break_type,
          started_at: started_at,
          ended_at: ended_at,
          fully_relieved: relief,
          notes: normalize_optional_notes!(item_str["notes"])
        }
      end.sort_by { |entry| [ entry[:started_at], entry[:ended_at] ] }
    end

    def validate_recovery_breaks_within_shift!(breaks, shift_in, shift_out)
      previous_end = nil
      breaks.each do |brk|
        if brk[:started_at] < shift_in || brk[:ended_at] > shift_out
          raise ValidationError.new("invalid_break_time", "Recovered breaks must fall within the recovered shift interval.")
        end
        if previous_end && brk[:started_at] < previous_end
          raise ValidationError.new("overlapping_break", "Recovered breaks cannot overlap each other.")
        end
        previous_end = brk[:ended_at]
      end
    end

    def normalize_recovery_exceptions!(raw)
      return [] if raw.nil?
      raise ValidationError.new("invalid_exceptions", "Exceptions must be a list.") unless raw.is_a?(Array)
      raise ValidationError.new("invalid_exceptions", "Too many exceptions in a single recovery.") if raw.length > 4

      seen = {}
      raw.map do |item|
        raise ValidationError.new("invalid_exceptions", "Each exception must be an object.") unless item.is_a?(Hash)

        item_str = item.stringify_keys
        exc_type = normalize_exception_type!(item_str["exception_type"])
        work_date = exc_type == "meal_waiver" ? parse_optional_date!(item_str["work_date"], code: "invalid_work_date", message: "Supply a valid YYYY-MM-DD Pacific/Guam work date.") : nil
        related_shift_id = exc_type == "split_shift_emergency" ? normalize_optional_shift_id!(item_str["related_shift_id"]) : nil
        dedup_key = [ exc_type, work_date, related_shift_id ]
        raise ValidationError.new("invalid_exceptions", "Duplicate exception type in recovery.") if seen[dedup_key]

        seen[dedup_key] = true
        reason = normalize_required_text!(item_str["reason"], code: "invalid_reason", message: "Provide a reason for this exception.", max: MAX_REASON_LENGTH)
        evidence = normalize_required_text!(item_str["evidence_summary"], code: "invalid_evidence_summary", message: "Provide supporting documentation for this exception.", max: MAX_REASON_LENGTH)
        worker_consent = parse_strict_boolean!(item_str["worker_consented"], code: "invalid_exception_flag", message: "Supply true or false for worker_consented.") == true
        worker_reported_employer_consent = parse_strict_boolean!(item_str["employer_consented"], code: "invalid_exception_flag", message: "Supply true or false for employer_consented.") == true
        emergency = parse_strict_boolean!(item_str["extraordinary_emergency"], code: "invalid_exception_flag", message: "Supply true or false for extraordinary_emergency.") == true

        if exc_type == "meal_waiver" && !worker_consent
          raise ValidationError.new("mutual_consent_required", "A meal waiver requires explicit worker consent (and separate employer attestation before taking effect).")
        end
        if exc_type == "split_shift_emergency" && !emergency
          raise ValidationError.new("extraordinary_emergency_required", "A 14-hour split-shift exception is only permitted in a documented extraordinary emergency.")
        end

        {
          exception_type: exc_type,
          work_date: work_date,
          related_shift_id: related_shift_id,
          reason: reason,
          evidence_summary: evidence,
          worker_consented: worker_consent,
          worker_reported_employer_consent: worker_reported_employer_consent,
          extraordinary_emergency: emergency
        }
      end
    end

    def normalize_location_reading!(raw)
      Timekeeping::Geofence.parse_reading!(raw)
    rescue Timekeeping::Geofence::InvalidReading => error
      raise ValidationError.new("invalid_location", error.message)
    end

    # Runs under the clock-in locks: the company row is held FOR SHARE, and
    # policy or pin changes take it FOR UPDATE, so this reads one consistent
    # set of rules. nil while the rules are off: nothing is evaluated or kept,
    # and a malformed location is ignored rather than refused. With no site
    # choice, a worker with active assigned sites is judged against those only;
    # anyone else against every active company site.
    def evaluate_clock_in_location(locked_company, subject, validated_choice, raw_location)
      policy = TimekeepingLocationPolicy.find_by(company_id: locked_company.id)
      return nil if policy.nil? || policy.off?

      reading = normalize_location_reading!(raw_location)
      sites = if validated_choice
        [ validated_choice.site ]
      else
        Timekeeping::SiteLocationRules.assigned_active_sites(locked_company, subject) ||
          TimekeepingSite.active.where(company_id: locked_company.id).order(:id).to_a
      end
      Timekeeping::Geofence.evaluate(policy: policy, sites: sites, reading: reading)
    end

    def location_block_message(evaluation)
      site = evaluation.site&.name || "your work site"
      case evaluation.result
      when "outside"
        "You're about #{evaluation.distance_meters.round} m from #{site}. Clock in when you're on site, " \
          "or record the time you worked for review."
      when "refused"
        "Your employer needs your location to clock in. Allow location for this site in your browser settings and " \
          "try again, or record the time you worked for review."
      else
        "We couldn't get your location. Step outside or turn on location services and try again, " \
          "or record the time you worked for review."
      end
    end

    def normalize_optional_work_choice!(site_id:, work_category_id:, assignment_version:)
      parsed_site_id = normalize_optional_positive_id!(
        site_id,
        code: "invalid_site",
        message: "Choose a valid assigned site."
      )
      parsed_category_id = normalize_optional_positive_id!(
        work_category_id,
        code: "invalid_work_category",
        message: "Choose a valid assigned work category."
      )
      parsed_version = normalize_optional_positive_id!(
        assignment_version,
        code: "invalid_assignment_version",
        message: "Supply a valid assignment version."
      )

      return nil if parsed_site_id.nil? && parsed_category_id.nil? && parsed_version.nil?

      {
        site_id: parsed_site_id,
        work_category_id: parsed_category_id,
        assignment_version: parsed_version
      }
    end

    # The client, category and task a worker picked from the practice choices
    # (Timekeeping::PracticeChoices). Ids are this company's mirrored choice
    # ids. Nothing picked is fine: clock-in then records no attribution.
    def normalize_optional_practice_choice!(raw)
      return nil if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)
      raise ValidationError.new("invalid_work_choice", "Choose a client, category and task from the list.") unless raw.respond_to?(:to_h) && !raw.is_a?(Array) && !raw.is_a?(String)

      raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
      raw = raw.to_h.stringify_keys
      parsed = {
        client_id: normalize_optional_positive_id!(raw["client_id"], code: "invalid_work_choice", message: "Choose a valid client."),
        category_id: normalize_optional_positive_id!(raw["category_id"], code: "invalid_work_choice", message: "Choose a valid category."),
        task_id: normalize_optional_positive_id!(raw["task_id"], code: "invalid_work_choice", message: "Choose a valid task.")
      }
      parsed.values.all?(&:nil?) ? nil : parsed
    end

    def validate_clock_in_practice_choice!(company:, requested:)
      return nil if requested.nil?

      Timekeeping::PracticeChoices.validate_selection!(
        company: company, client_id: requested[:client_id], category_id: requested[:category_id], task_id: requested[:task_id]
      )
    rescue Timekeeping::PracticeChoices::ConflictError => error
      raise ConflictError.new(error.code, error.message, details: error.details)
    rescue Timekeeping::PracticeChoices::ValidationError => error
      raise ValidationError.new(error.code, error.message, details: error.details)
    end

    def normalize_optional_positive_id!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
      unless text.match?(POSITIVE_ID_PATTERN) && text.to_i <= 2**63 - 1
        raise ValidationError.new(code, message)
      end

      text.to_i
    end

    # `at` (a recovered shift's start) checks the assignment in force then.
    def validate_clock_in_work_choice!(company:, subject:, requested_choice:, at: nil)
      return nil if requested_choice.nil?

      if requested_choice[:site_id].nil? || requested_choice[:work_category_id].nil?
        raise ValidationError.new(
          "incomplete_work_choice",
          "Choose both an assigned site and a work category, or leave both blank."
        )
      end

      Timekeeping::Assignments.validate_selection!(
        company: company,
        clock_subject: subject,
        site_id: requested_choice[:site_id],
        work_category_id: requested_choice[:work_category_id],
        expected_assignment_version: requested_choice[:assignment_version],
        at: at
      )
    rescue Timekeeping::Assignments::ConflictError => error
      raise ConflictError.new(error.code, error.message, details: error.details)
    rescue Timekeeping::Assignments::ValidationError => error
      raise ValidationError.new(error.code, error.message, details: error.details)
    end

    def build_fingerprint(action_type:, company_id:, clock_subject_id:, shift_id:, work_choice: nil, practice_choice: nil)
      payload = {
        version: 1,
        channel: "phone",
        action_type: action_type,
        company_id: company_id,
        clock_subject_id: clock_subject_id,
        shift_id: shift_id
      }
      if work_choice
        payload[:site_id] = work_choice[:site_id]
        payload[:work_category_id] = work_choice[:work_category_id]
        payload[:assignment_version] = work_choice[:assignment_version]
      end
      if practice_choice
        payload[:practice_client_id] = practice_choice[:client_id]
        payload[:practice_category_id] = practice_choice[:category_id]
        payload[:practice_task_id] = practice_choice[:task_id]
      end
      Digest::SHA256.hexdigest(JSON.generate(payload))
    end

    def build_extended_fingerprint(channel:, action_type:, company_id:, clock_subject_id:, params:)
      canonical = JSON.generate(
        {
          version: 2,
          channel: channel,
          action_type: action_type,
          company_id: company_id,
          clock_subject_id: clock_subject_id,
          params: params
        }
      )
      Digest::SHA256.hexdigest(canonical)
    end

    # Phase 1 always evaluates clock dates and effective workweek boundaries in
    # approved Pacific/Guam business dates even if a workweek row carries a
    # different configured timezone.
    def resolve_calendar(company_id, instant)
      work_date = PayrollBusinessClock.date_for(instant)
      resolve_calendar_for_date(company_id, work_date)
    end

    def resolve_calendar_for_date(company_id, work_date)
      workweek = CompanyWorkweek.for_date(company_id, work_date)
      start_weekday = workweek&.starts_on_weekday || 0
      workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days

      {
        timezone: PayrollBusinessClock::TIME_ZONE,
        work_date: work_date,
        workweek_started_on: workweek_started_on
      }
    end

    # Kiosk shifts keep the stored phone default for compatibility; their
    # authoritative opening punch records the kiosk channel.
    def presented_entry_source(shift, punch_rows)
      return shift.entry_source unless shift.entry_source == "phone"

      opening = punch_rows.find { |row| row.punch_type == "clock_in" }
      channel = opening ? opening.capture_channel : shift.punches.not_undone.where(punch_type: "clock_in").order(:occurred_at, :id).pick(:capture_channel)
      channel == "kiosk" ? "kiosk" : shift.entry_source
    end

    def build_outcome_payload(action:, action_key:, shift:, punch:, punches:, related_shifts: nil, now: current_time, work_choice: nil)
      {
        "action" => action,
        "action_key" => action_key,
        "saved" => true,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "punch" => serialize_punch(punch),
        "shift" => serialize_shift(shift, punches: punches, related_shifts: related_shifts, now: now, work_choice: work_choice)
      }
    end

    def clock_rules_payload(company, subject, active_shift, rules, now)
      {
        "clock_rules" => Timekeeping::ClockRules.worker_payload(rules),
        "hours_alerts" => Timekeeping::HoursAlerts.worker_payload(company: company, clock_subject: subject, now: now, rules: rules),
        "work_category" => active_shift ? Timekeeping::CategorySwitches.payload(active_shift, now: now) : nil
      }
    end

    def switch_payload(shift, row)
      fresh = TimekeepingShift.where(company_id: shift.company_id, id: shift.id)
        .includes(:breaks, :corrections, :work_category_switches, :work_choice_record).first
      {
        "action" => "switch_work_category",
        "switch" => Timekeeping::CategorySwitches.serialize_switch(row, fresh.timezone),
        "work_category" => Timekeeping::CategorySwitches.payload(fresh, now: Time.current)
      }
    end

    def serialize_shift(shift, punches: nil, breaks: nil, exceptions: nil, recoveries: nil, related_shifts: nil, now: current_time, work_choice: :load, policy_shift: nil, policy_related_shifts: nil, extra_exceptions: nil)
      punch_rows = (punches || shift.punches.sort_by { |row| [ row.occurred_at, row.id ] }).reject(&:undone?)
      choice_row = work_choice == :load ? shift.work_choice_record : work_choice
      break_rows = (breaks || shift.breaks.sort_by { |row| [ row.started_at, row.id ] }).reject(&:undone?)
      own_exception_rows = exceptions || begin
        scope = shift.association(:shift_exceptions).loaded? ? shift.shift_exceptions : shift.shift_exceptions.includes(:actor_user, :kiosk_device)
        scope.sort_by { |row| [ row.recorded_at, row.id ] }
      end
      recovery_rows = recoveries || shift.recovery_events.sort_by { |row| [ row.occurred_at, row.id ] }
      totals = PolicyEvaluator.break_totals(break_rows)
      active_break = break_rows.find(&:active?)
      related_list = related_shifts || [ shift ]
      eval_shift = policy_shift || shift
      eval_related_list = policy_related_shifts || related_list
      policy_summary = PolicyEvaluator.shift_policy_summary(
        shift: eval_shift,
        breaks: break_rows,
        exceptions: own_exception_rows,
        related_shifts: eval_related_list,
        extra_exceptions: extra_exceptions,
        now: now
      )
      split_analysis = PolicyEvaluator.split_shift_analysis(
        shift: eval_shift,
        related_shifts: eval_related_list,
        now: now
      )
      affected_dates = PolicyEvaluator.affected_work_dates(eval_shift, now: now, breaks: break_rows)
      applicable_exception_rows = PolicyEvaluator.applicable_exceptions_for_shift(
        shift: eval_shift,
        own_exceptions: own_exception_rows,
        related_shifts: eval_related_list,
        affected_dates: affected_dates,
        split_pairs: split_analysis[:pairs],
        extra_exceptions: extra_exceptions
      )

      {
        "id" => shift.id.to_s,
        "status" => shift.status,
        "entry_source" => presented_entry_source(shift, punch_rows),
        "timezone" => shift.timezone,
        "clocked_in_at" => format_instant(shift.clocked_in_at, shift.timezone),
        "clocked_out_at" => shift.clocked_out_at ? format_instant(shift.clocked_out_at, shift.timezone) : nil,
        "clock_in_work_date" => shift.clock_in_work_date.iso8601,
        "clock_out_work_date" => shift.clock_out_work_date&.iso8601,
        "workweek_started_on" => shift.workweek_started_on.iso8601,
        "crosses_midnight" => shift.crosses_midnight?,
        "worked_seconds" => shift.worked_seconds,
        "work_choice" => choice_row ? Timekeeping::Assignments.serialize_shift_work_choice(choice_row) : nil,
        "work_category_switches" => serialize_history_switches(shift),
        "practice_choice" => Timekeeping::PracticeChoices.serialize_attribution(shift.work_attribution),
        "paid_break_seconds" => totals.fetch("paid_break_seconds"),
        "unpaid_break_seconds" => totals.fetch("unpaid_break_seconds"),
        "break_totals" => totals,
        "active_break" => active_break ? serialize_break(active_break) : nil,
        "punches" => punch_rows.map { |punch| serialize_punch(punch) },
        "breaks" => break_rows.map { |brk| serialize_break(brk) },
        "exceptions" => applicable_exception_rows.map do |exc|
          serialize_exception(
            exc,
            policy_summary: policy_summary,
            all_exceptions: applicable_exception_rows,
            exceeding_pairs: split_analysis[:exceeding_pairs]
          )
        end,
        "recoveries" => recovery_rows.map { |rec| serialize_recovery(rec) },
        "attendance" => Timekeeping::Attendance.shift_payload(shift.attendance),
        "policy_summary" => policy_summary,
        "correction" => serialize_effective_correction(shift)
      }
    end

    # Where each finished shift stands with the worker's manager, for the badge
    # in their history. A decision counts only while it still covers the shift,
    # by shift review's own check; otherwise the shift is waiting again.
    def worker_review_statuses(shifts, now)
      latest = shifts.reject(&:active?).to_h { |shift| [ shift, shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] } ] }
      decided = latest.compact.keys
      current = decided.empty? ? {} : Timekeeping::ShiftReview.new.decision_currency_for_shifts(company: company, shifts: decided, now: now)
      latest.to_h { |shift, decision| [ shift.id, current[shift.id] ? decision.review_status : "pending" ] }
    end

    # A reviewer's latest correction (a supervisor edit or an approved change
    # request) is how the shift counts now. The worker's history shows these
    # times and hours; the punches above stay as the recorded evidence.
    def serialize_effective_correction(shift)
      rows = shift.association(:corrections).loaded? ? shift.corrections : shift.corrections.to_a
      latest = rows.select { |row| row.company_id == shift.company_id }.max_by { |row| [ row.revision_number, row.id ] }
      return nil unless latest

      timezone = latest.timezone.presence || shift.timezone
      {
        "revision_number" => latest.revision_number,
        "clocked_in_at" => format_instant(latest.corrected_clocked_in_at, timezone),
        "clocked_out_at" => format_instant(latest.corrected_clocked_out_at, timezone),
        "clock_in_work_date" => latest.corrected_clock_in_work_date.iso8601,
        "clock_out_work_date" => latest.corrected_clock_out_work_date.iso8601,
        "worked_seconds" => latest.corrected_worked_seconds,
        "paid_break_seconds" => latest.corrected_paid_break_seconds,
        "unpaid_break_seconds" => latest.corrected_unpaid_break_seconds,
        "recorded_at" => format_instant(latest.recorded_at, timezone)
      }
    end

    # The shift's mid-shift category changes in order, so the worker's own
    # history shows every category they worked, not only the clock-in one.
    # Names only: who recorded a recovery switch stays on the staff screens.
    # Switches belong to clock rules: while timekeeping.clock_rules is off for
    # the company, the list stays empty, whatever rows exist.
    def serialize_history_switches(shift)
      return [] unless category_switches_visible?(shift)

      shift.work_category_switches.sort_by { |row| [ row.sequence_number, row.id ] }.map do |row|
        {
          "id" => row.id.to_s,
          "sequence_number" => row.sequence_number,
          "from_work_category_name" => row.from_work_category_name || Timekeeping::CategorySwitches::NO_CATEGORY_NAME,
          "to_work_category_id" => row.to_work_category_id.to_s,
          "to_work_category_name" => row.to_work_category_name,
          "switched_at" => format_instant(row.switched_at, shift.timezone),
          "capture_channel" => row.capture_channel
        }
      end
    end

    def category_switches_visible?(shift)
      @category_switches_visible ||= {}
      return @category_switches_visible[shift.company_id] if @category_switches_visible.key?(shift.company_id)

      @category_switches_visible[shift.company_id] = Timekeeping::ClockRules.available?(shift.company)
    end

    def serialize_break(brk)
      {
        "id" => brk.id.to_s,
        "break_type" => brk.break_type,
        "minimum_unpaid_meal_seconds" => brk.minimum_unpaid_meal_seconds,
        "capture_channel" => brk.capture_channel,
        "status" => brk.status,
        "started_at" => format_instant(brk.started_at, brk.timezone),
        "ended_at" => brk.ended_at ? format_instant(brk.ended_at, brk.timezone) : nil,
        "start_work_date" => brk.start_work_date.iso8601,
        "end_work_date" => brk.end_work_date&.iso8601,
        "workweek_started_on" => brk.workweek_started_on.iso8601,
        "timezone" => brk.timezone,
        "duration_seconds" => brk.duration_seconds,
        "fully_relieved" => brk.fully_relieved,
        "paid" => brk.paid?,
        "qualifying_unpaid_meal" => brk.qualifying_unpaid_meal?,
        "notes" => brk.notes,
        "company_break_type_id" => brk.company_break_type_id&.to_s,
        "break_type_label" => brk.break_type_label,
        "meal_relief_source" => brk.meal_relief_source
      }
    end

    def serialize_exception(exc, policy_summary:, all_exceptions:, exceeding_pairs:)
      if exc.review?
        # A review exception is a record for the manager, never an authorization.
        effective_eligible = false
        authorization_status = "not_applicable"
      elsif exc.exception_type == "meal_waiver"
        date_state = policy_summary.dig("workday_meal_waivers", exc.work_date.iso8601)
        if date_state.nil?
          effective_eligible = false
          authorization_status = "not_applicable"
        elsif !date_state.fetch("meal_waiver_eligible")
          effective_eligible = false
          authorization_status = "ineligible"
        elsif date_state.fetch("effective")
          effective_eligible = true
          authorization_status = "effective"
        else
          effective_eligible = false
          authorization_status = "pending_employer_attestation"
        end
      else
        matched_pair = exceeding_pairs.find { |pair| PolicyEvaluator.exception_matches_split_pair?(exc, pair: pair) }
        approved_for_pair = matched_pair.present? && matched_pair[:completed_pair] && all_exceptions.any? do |other|
          other.employer_attestation? && PolicyEvaluator.exception_matches_split_pair?(other, pair: matched_pair)
        end
        effective_eligible = approved_for_pair
        authorization_status = if matched_pair.nil?
          "not_applicable"
        elsif approved_for_pair
          "effective"
        else
          "pending_employer_approval"
        end
      end

      {
        "id" => exc.id.to_s,
        "shift_id" => exc.shift_id.to_s,
        "exception_type" => exc.exception_type,
        "authority_kind" => exc.authority_kind,
        "capture_channel" => exc.capture_channel,
        "related_shift_id" => exc.related_shift_id&.to_s,
        "recorded_at" => format_instant(exc.recorded_at, exc.timezone),
        "work_date" => exc.work_date.iso8601,
        "workweek_started_on" => exc.workweek_started_on.iso8601,
        "timezone" => exc.timezone,
        "worker_consented" => exc.worker_consented?,
        "employer_consented" => exc.employer_consented?,
        "extraordinary_emergency" => exc.extraordinary_emergency?,
        "reason" => exc.reason,
        "evidence_summary" => exc.evidence_summary,
        "actor_name" => actor_display_name(exc.actor_user, kiosk_device: exc.kiosk_device),
        "actor_label" => exc.actor_label,
        "authorization_status" => authorization_status,
        "effective_eligible" => effective_eligible,
        "metadata" => exc.metadata
      }
    end

    def serialize_recovery(rec)
      {
        "id" => rec.id.to_s,
        "recovery_kind" => rec.recovery_kind,
        "recovery_source" => rec.recovery_source,
        "entry_kind" => rec.changes_summary.is_a?(Hash) && rec.changes_summary["entry_kind"] == COMPLETED_WORK_ENTRY ? COMPLETED_WORK_ENTRY : "recovery",
        "reason" => rec.reason,
        "occurred_at" => format_instant(rec.occurred_at, rec.timezone),
        "work_date" => rec.work_date.iso8601,
        "workweek_started_on" => rec.workweek_started_on.iso8601,
        "timezone" => rec.timezone,
        "actor_name" => actor_display_name(rec.actor_user),
        "changes_summary" => rec.changes_summary
      }
    end

    def actor_display_name(user, kiosk_device: nil)
      return TimekeepingShiftException.kiosk_label(kiosk_device) if user.nil? && kiosk_device
      return "Recorded user" unless user

      user.name.presence || user.email.presence || "User ##{user.id}"
    end

    def serialize_punch(punch)
      {
        "id" => punch.id.to_s,
        "punch_type" => punch.punch_type,
        "capture_channel" => punch.capture_channel,
        "occurred_at" => format_instant(punch.occurred_at, punch.timezone),
        "work_date" => punch.work_date.iso8601,
        "workweek_started_on" => punch.workweek_started_on.iso8601,
        "timezone" => punch.timezone,
        "location_check" => punch.metadata&.dig("location_check")
      }
    end

    def format_instant(instant, timezone)
      instant.in_time_zone(timezone).iso8601
    end

    def audit_clock_action!(user:, company:, employee:, action:, shift:, punch:, link:, work_choice: nil, closed_break: nil)
      metadata = {
        shift_id: shift.id,
        punch_id: punch.id,
        punch_type: punch.punch_type,
        clock_subject_id: shift.clock_subject_id,
        employee_id: employee.id,
        employee_account_link_id: link.id,
        work_date: punch.work_date.iso8601,
        timezone: punch.timezone
      }
      if work_choice
        metadata.merge!(
          work_choice_record_id: work_choice.id,
          worker_assignment_id: work_choice.worker_assignment_id,
          assignment_version: work_choice.assignment_version,
          site_id: work_choice.site_id,
          work_category_id: work_choice.work_category_id
        )
      end
      if closed_break
        metadata.merge!(
          ended_break_id: closed_break.id,
          ended_break_type: closed_break.break_type,
          ended_break_paid: closed_break.paid?,
          ended_break_fully_relieved: closed_break.fully_relieved
        )
      end

      AuditLog.record!(
        user: user,
        organization_id: company.organization_id,
        company_id: company.id,
        action: action,
        record_type: "TimekeepingShift",
        record_id: shift.id,
        event_category: "employee_portal",
        metadata: metadata
      )
    end

    def handle_unique_or_exclusion_error!(error)
      message = error.message.to_s
      if message.include?("idx_timekeeping_shifts_one_active_per_subject")
        raise ConflictError.new("already_clocked_in", "You are already clocked in.")
      elsif message.include?("timekeeping_shifts_no_overlapping_intervals")
        raise ConflictError.new("overlapping_shift", "This punch overlaps an existing shift.")
      elsif message.include?("idx_timekeeping_breaks_one_active_per_shift")
        raise ConflictError.new("already_on_break", "You are already on a break.")
      elsif message.include?("timekeeping_breaks_no_overlapping_intervals")
        raise ConflictError.new("overlapping_break", "This break overlaps an existing break on this shift.")
      elsif message.include?("idx_timekeeping_shift_exceptions_meal_waiver_unique") ||
          message.include?("idx_timekeeping_shift_exceptions_meal_waiver_v2_unique") ||
          message.include?("idx_timekeeping_shift_exceptions_long_break_unique") ||
          message.include?("idx_timekeeping_shift_exceptions_split_unique") ||
          message.include?("idx_timekeeping_shift_exceptions_split_worker_unique") ||
          message.include?("idx_timekeeping_shift_exceptions_split_attestation_v2_unique")
        raise ConflictError.new("exception_already_recorded", "This exception has already been recorded for the shift.")
      elsif message.include?("idx_timekeeping_clock_actions_scoped_key") ||
          message.include?("idx_timekeeping_punches_scoped_action_key") ||
          message.include?("idx_timekeeping_breaks_scoped_start_key") ||
          message.include?("idx_timekeeping_breaks_scoped_end_key") ||
          message.include?("idx_timekeeping_shift_exceptions_scoped_key") ||
          message.include?("idx_timekeeping_recovery_events_scoped_key")
        raise ConflictError.new("clock_action_key_reused", "This action key was already used for another clock action.")
      end

      raise error
    end
  end
end
