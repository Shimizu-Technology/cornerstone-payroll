# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  class PhoneClock
    SWITCH_KEY = "timekeeping.phone_clock"
    RECENT_SHIFTS_LIMIT = 20
    MAX_ACTION_KEY_LENGTH = 128
    ACTION_KEY_PATTERN = /\A[A-Za-z0-9._:-]{1,128}\z/
    POSITIVE_ID_PATTERN = /\A[1-9]\d{0,18}\z/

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
      def initialize(code = "clock_unavailable", message = "Clock access is unavailable.")
        super(code, message, status: :not_found)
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
      def can_view?(link:, user:, impersonated: false, company: nil, employee: nil, check_switch: true, retire_windows: true)
        return false if impersonated || Current.view_as_grant.present?
        return false unless worker_session_eligible?(
          link: link,
          user: user,
          company: company,
          employee: employee,
          require_active_link: false,
          retire_windows: retire_windows
        )

        target_company = company || link.company
        !check_switch || ModuleSwitch.on?(target_company, SWITCH_KEY)
      end

      def can_clock?(link:, user:, impersonated: false, company: nil, employee: nil, check_switch: true, retire_windows: true)
        return false if impersonated || Current.view_as_grant.present?
        return false unless worker_session_eligible?(
          link: link,
          user: user,
          company: company,
          employee: employee,
          require_active_link: true,
          retire_windows: retire_windows
        )

        target_company = company || link.company
        !check_switch || ModuleSwitch.on?(target_company, SWITCH_KEY)
      end

      private

      def worker_session_eligible?(link:, user:, company:, employee:, require_active_link:, retire_windows:)
        return false unless link.is_a?(EmployeeAccountLink) && user.is_a?(User)
        return false unless user.active? && user.payroll_access_allowed?(deactivate_closed_practice: false)
        return false unless link.user_id == user.id
        return false if link.activation_locked?

        target_company = company || link.company
        target_employee = employee || link.employee
        return false unless target_company && target_employee
        return false unless link.company_id == target_company.id && link.employee_id == target_employee.id &&
          target_employee.company_id == target_company.id
        return false unless EmployeeAccountLink.portal_enabled_for?(target_company, retire_windows: retire_windows)

        if require_active_link
          return false unless link.active? && target_employee.active?
          return false if target_employee.termination_date.present? && target_employee.termination_date <= PayrollBusinessClock.today
        else
          now = Time.current
          eligible_link = link.active? || (link.former? && link.former_access_until.present? && link.former_access_until > now)
          return false unless eligible_link
        end

        true
      end
    end

    def initialize(context:, actor:, link: nil, azp: nil, origin: nil, impersonated: false,
                   verified_session: nil, verified_assisted_fence_generation: nil)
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

      now = Time.current
      calendar = resolve_calendar(company.id, now)
      subject = TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)

      active_shift = nil
      recent_shifts = []
      if subject
        shifts = subject.shifts.where(company_id: company.id)
        recent_ids = shifts.recent_first.limit(RECENT_SHIFTS_LIMIT).select(:id)
        # One statement reads both sets and their punches from the same snapshot.
        snapshot = shifts.where(id: recent_ids).or(shifts.active).recent_first
          .eager_load(:punches, work_choice_record: %i[site work_category schedule review_group])
          .to_a
        active_shift = snapshot.find(&:active?)
        recent_shifts = snapshot.first(RECENT_SHIFTS_LIMIT)
      end

      {
        "status" => active_shift ? active_shift.status : "clocked_out",
        "can_clock" => self.class.can_clock?(
          link: link,
          user: actor,
          impersonated: impersonated,
          company: company,
          employee: employee,
          check_switch: false
        ),
        "timezone" => calendar[:timezone],
        "server_now" => format_instant(now, calendar[:timezone]),
        "local_date" => calendar[:work_date].iso8601,
        "active_shift" => active_shift ? serialize_shift(active_shift) : nil,
        "recent_shifts" => recent_shifts.map { |shift| serialize_shift(shift) },
        "work_choices" => Timekeeping::Assignments.available_choices_payload(company: company, clock_subject: subject)
      }
    end

    def clock_in!(action_key:, site_id: nil, work_category_id: nil, assignment_version: nil)
      key = normalize_action_key!(action_key)
      requested_choice = normalize_optional_work_choice!(
        site_id: site_id,
        work_category_id: work_category_id,
        assignment_version: assignment_version
      )

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fingerprint = build_fingerprint(
          action_type: "clock_in",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          shift_id: nil,
          work_choice: requested_choice
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_in", fingerprint))
          next replayed
        end

        validated_choice = validate_clock_in_work_choice!(
          company: locked_company,
          subject: subject,
          requested_choice: requested_choice
        )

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
        calendar = resolve_calendar(locked_company.id, occurred_at)

        overlapping = subject.shifts.where(company_id: locked_company.id)
          .overlapping_interval(occurred_at, nil).includes(:punches, work_choice_record: %i[site work_category schedule review_group]).first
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
          validated_choice: validated_choice
        )
      end
    end

    def clock_out!(action_key:, shift_id: nil)
      key = normalize_action_key!(action_key)
      requested_shift_id = normalize_optional_shift_id!(shift_id)

      with_fenced_write_locks(create_subject: true) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        fingerprint = build_fingerprint(
          action_type: "clock_out",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          shift_id: requested_shift_id
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_out", fingerprint))
          next replayed
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active.lock("FOR UPDATE").first
        occurred_at = capture_punch_at!(fresh_employee)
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

        if shift.on_break?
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
          .overlapping_interval(shift.clocked_in_at, occurred_at).includes(:punches).first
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

        shift.update!(
          status: "completed",
          clocked_out_at: occurred_at,
          clock_out_work_date: calendar[:work_date],
          worked_seconds: TimekeepingShift.rounded_interval_seconds(shift.clocked_in_at, occurred_at)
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
          existing_punches: nil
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
            locked_organization = Organization.lock("FOR SHARE").find(company.organization_id)
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise AuthorizationError unless locked_company.organization_id == locked_organization.id
            raise AuthorizationError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              fresh_employee, fresh_link, fresh_user = lock_and_reverify_worker!(locked_organization, locked_company)
              subject = lock_clock_subject!(locked_company, fresh_employee, create_if_missing: create_subject)
              require_punch_date_eligible!(fresh_employee, Time.current)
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

      fresh_features = CompanyFeatures.for(locked_company, retire_windows: false)
      allowed = self.class.can_clock?(
        link: fresh_link,
        user: fresh_user,
        impersonated: impersonated,
        company: locked_company,
        employee: fresh_employee,
        check_switch: false,
        retire_windows: false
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

      now = Time.current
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

    def capture_punch_at!(fresh_employee)
      # Use the precision that PostgreSQL stores for both evidence and rounding.
      occurred_at = Time.current.floor(6)
      require_punch_date_eligible!(fresh_employee, occurred_at)
      occurred_at
    end

    def require_punch_date_eligible!(fresh_employee, instant)
      termination = fresh_employee.termination_date
      raise AuthorizationError if termination && termination <= PayrollBusinessClock.date_for(instant)
    end

    def record_clock_evidence!(
      action_type:, response_status:, company:, activation:, subject:, employee:, shift:,
      user:, link:, occurred_at:, calendar:, action_key:, fingerprint:, existing_punches:,
      validated_choice: nil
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
        metadata: {}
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

      punches = existing_punches ? existing_punches + [ punch ] : shift.punches.order(:occurred_at, :id).to_a
      payload = build_outcome_payload(
        action: action_type,
        action_key: action_key,
        shift: shift,
        punch: punch,
        punches: punches,
        work_choice: work_choice_record
      )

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
        work_choice: work_choice_record
      )

      Result.new(status_code: response_status, payload: payload, replayed: false)
    end

    def record_rejected_outcome!(
      action_type:, code:, message:, company:, subject:, employee:, user:, link:,
      action_key:, fingerprint:, details: {}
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
        capture_channel: "phone",
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "rejected",
        response_status: 409,
        outcome_payload: payload
      )

      Result.new(status_code: 409, payload: payload, replayed: false)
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
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
      unless text.match?(POSITIVE_ID_PATTERN) && text.to_i <= 2**63 - 1
        raise ValidationError.new("invalid_shift_id", "Supply a valid shift ID.")
      end

      text.to_i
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

    def normalize_optional_positive_id!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
      unless text.match?(POSITIVE_ID_PATTERN) && text.to_i <= 2**63 - 1
        raise ValidationError.new(code, message)
      end

      text.to_i
    end

    def validate_clock_in_work_choice!(company:, subject:, requested_choice:)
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
        expected_assignment_version: requested_choice[:assignment_version]
      )
    rescue Timekeeping::Assignments::ConflictError => error
      raise ConflictError.new(error.code, error.message, details: error.details)
    rescue Timekeeping::Assignments::ValidationError => error
      raise ValidationError.new(error.code, error.message, details: error.details)
    end

    def build_fingerprint(action_type:, company_id:, clock_subject_id:, shift_id:, work_choice: nil)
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
      Digest::SHA256.hexdigest(JSON.generate(payload))
    end

    # Phase 1 always evaluates clock dates and effective workweek boundaries in
    # approved Pacific/Guam business dates even if a workweek row carries a
    # different configured timezone.
    def resolve_calendar(company_id, instant)
      work_date = PayrollBusinessClock.date_for(instant)
      workweek = CompanyWorkweek.for_date(company_id, work_date)
      start_weekday = workweek&.starts_on_weekday || 0
      workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days

      {
        timezone: PayrollBusinessClock::TIME_ZONE,
        work_date: work_date,
        workweek_started_on: workweek_started_on
      }
    end

    def build_outcome_payload(action:, action_key:, shift:, punch:, punches:, work_choice: nil)
      {
        "action" => action,
        "action_key" => action_key,
        "saved" => true,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "punch" => serialize_punch(punch),
        "shift" => serialize_shift(shift, punches: punches, work_choice: work_choice)
      }
    end

    def serialize_shift(shift, punches: nil, work_choice: :load)
      punch_rows = punches || shift.punches.sort_by { |row| [ row.occurred_at, row.id ] }
      choice_row = work_choice == :load ? shift.work_choice_record : work_choice
      {
        "id" => shift.id.to_s,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "clocked_in_at" => format_instant(shift.clocked_in_at, shift.timezone),
        "clocked_out_at" => shift.clocked_out_at ? format_instant(shift.clocked_out_at, shift.timezone) : nil,
        "clock_in_work_date" => shift.clock_in_work_date.iso8601,
        "clock_out_work_date" => shift.clock_out_work_date&.iso8601,
        "workweek_started_on" => shift.workweek_started_on.iso8601,
        "crosses_midnight" => shift.crosses_midnight?,
        "worked_seconds" => shift.worked_seconds,
        "work_choice" => choice_row ? Timekeeping::Assignments.serialize_shift_work_choice(choice_row) : nil,
        "punches" => punch_rows.map { |punch| serialize_punch(punch) }
      }
    end

    def serialize_punch(punch)
      {
        "id" => punch.id.to_s,
        "punch_type" => punch.punch_type,
        "capture_channel" => punch.capture_channel,
        "occurred_at" => format_instant(punch.occurred_at, punch.timezone),
        "work_date" => punch.work_date.iso8601,
        "workweek_started_on" => punch.workweek_started_on.iso8601,
        "timezone" => punch.timezone
      }
    end

    def format_instant(instant, timezone)
      instant.in_time_zone(timezone).iso8601
    end

    def audit_clock_action!(user:, company:, employee:, action:, shift:, punch:, link:, work_choice: nil)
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
      elsif message.include?("idx_timekeeping_clock_actions_scoped_key") ||
          message.include?("idx_timekeeping_punches_scoped_action_key")
        raise ConflictError.new("clock_action_key_reused", "This action key was already used for another clock action.")
      end

      raise error
    end
  end
end
