# frozen_string_literal: true

module ClientOperatingProfiles
  class UpdateService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class Conflict < StandardError; end

    AUDIT_ACTION = "client_operating_profile.update"
    PROFILE_SWITCH_IDS = (OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS | EmployeeAppSwitch::KEYS).freeze
    # Profile flags that turn on a plan-gated module (Portals & HR).
    ENTITLEMENT_GATED_IDS = ([ EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL ] | EmployeeAppSwitch::KEYS).freeze
    LIFECYCLE_MODE = "client_portal.employee_lifecycle_mode"

    def initialize(company:, actor:, effective_on:, changes:, reason:, lock_version:)
      @company = company
      @actor = actor
      @effective_on = effective_on
      @changes = changes
      @reason = reason
      @lock_version = lock_version
    end

    def call
      validate_request!
      Company.transaction(requires_new: true) do
        # Organization FOR SHARE before the company, matching the entitlement
        # writers, so the re-read in save_profile! sees a committed plan.
        OrganizationLock.acquire!(@company.organization_id, mode: "FOR SHARE")
        @company.lock!
        reload_actor!
        authorize!
        previous = @company.client_operating_profiles.history_order.first
        unless @lock_version == (previous&.lock_version || 0)
          raise Conflict, "The operating profile changed. Reload the latest version before saving."
        end

        blocked = blocked_lifecycle_revert_profile
        next save_profile!(blocked, amend: true) if blocked

        dates = EffectiveDates.new(company: @company, latest: previous, changed_keys: @changes.keys, changes: @changes)
        dates.validate!(@effective_on)
        previous ||= create_baseline!
        save_profile!(previous, amend: dates.amend?(@effective_on))
      end
    end

    private

    def blocked_lifecycle_revert_profile
      return unless @changes == { "client_portal.employee_lifecycle_mode" => "approval_first" }

      active = @company.client_operating_profiles.active_on(PayrollBusinessClock.today).first
      return unless active&.effective_on == @effective_on && active.client_portal_enabled? &&
        active.option_value("client_portal.employee_lifecycle_mode") == "client_managed" &&
        active.lifecycle_mode_activated_at.nil? && active.lifecycle_mode_activation_failed_at.present?

      active
    end

    def validate_request!
      unless @effective_on.is_a?(String) && @effective_on.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise Invalid, "Enter an effective date in YYYY-MM-DD format."
      end
      @effective_on = Date.iso8601(@effective_on)
      raise Invalid, "Provide a valid lock_version." unless @lock_version.is_a?(Integer) && @lock_version >= 0
      raise Invalid, "Enter a reason for the change." unless @reason.is_a?(String) && @reason.strip.present?
      raise Invalid, "Provide at least one setting to change." unless @changes.is_a?(Hash) && @changes.present?

      @changes = @changes.stringify_keys
      @entries = @changes.keys.map do |key|
        OperatingProfileCatalog.find(key) || raise(Invalid, "Unknown operating profile setting: #{key}")
      end
    rescue Date::Error
      raise Invalid, "Enter a valid effective date."
    end

    def reload_actor!
      @actor = User.lock.find_by(id: @actor&.id)
      @company.company_assignments.where(user_id: @actor&.id).lock.load
    end

    def authorize!
      unless @actor&.payroll_access_allowed? && @actor.can_access_company?(@company.id) &&
          StaffRolePolicy.allowed?(@actor, :payroll_operations)
        raise Forbidden, "Payroll operations access to this client is required."
      end

      unless TestWorkspaceAccessPolicy.allowed?(user: @actor, company: @company, request_method: "PATCH",
          capability: :payroll_operations)
        raise Forbidden, @company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action."
      end
      if @company.test_workspace? && !@company.test_workspace_ready?
        raise Conflict, "This test workspace is still being prepared."
      end

      editable = OperatingProfileCatalog.editable_keys_for(user: @actor, company: @company)
      @entries.each do |entry|
        unless editable.include?(entry.id)
          raise Forbidden, "You do not have permission to change #{entry.label}."
        end

        if OperatingProfileCatalog.locked_milestone_for(entry)
          locked_default = OperatingProfileCatalog.locked_default_for(entry.id)
          if !PROFILE_SWITCH_IDS.include?(entry.id) || @changes.fetch(entry.id) != locked_default
            if EmployeeAppSwitch::KEYS.include?(entry.id)
              raise Invalid, "#{entry.label} is locked here. Turn it on from the Employee app switch screen."
            end
            raise Invalid, "#{entry.label} is locked until its milestone launches."
          end
        end
      end
    end

    def create_baseline!
      # A company may have opened its first run on the day the change begins.
      # Give its legacy baseline a non-overlapping interval in that case.
      ClientOperatingProfile.create!(LegacyProfileBuilder.baseline_attributes_for(@company, before: @effective_on))
    end

    def save_profile!(previous, amend:)
      before = OperatingProfileCatalog.values_for(previous, on: @effective_on)
      base = amend ? before : BaselineSplit.values(company: @company, baseline: previous, values: before, on: @effective_on)
      after = base.merge(@changes)
      require_entitled!(before, after)
      apply_workbook_overtime_defaults(previous, after)
      # A switch the Employee app switch turned on (M4-9d) may stay on through
      # an ordinary profile edit; every other forthcoming switch stays at its locked default.
      if PROFILE_SWITCH_IDS.any? { |key| after[key] != OperatingProfileCatalog.locked_default_for(key) && !switch_kept_on?(key, before, after) }
        raise Invalid, "All forthcoming feature switches must be off."
      end
      errors = OperatingProfileCatalog.change_errors(after, before: before)
      raise Invalid, errors.to_sentence if errors.present?
      changed_fields = after.keys.reject { |key| after.fetch(key) == before.fetch(key) }
      # A baseline split's own carried values aren't a change anyone asked for.
      raise Invalid, "Change at least one setting before saving." if after == base

      lifecycle_attrs = resolve_lifecycle_activation_attributes!(previous: previous, before: before, after: after)
      inherit_workbook_defaults = previous.inherits_legacy_workbook_defaults? &&
        intake_rules_format(after) == "cornerstone_workbook" && (@changes.keys & OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS).empty?
      attributes = OperatingProfileCatalog.attributes_from(after, inherit_workbook_defaults: inherit_workbook_defaults)
        .merge(lifecycle_attrs)
        .merge(previous.carried_provenance)
        .merge(changed_by: @actor, reason: @reason.strip)
      profile = if amend
        previous.update!(**attributes)
        previous
      else
        append_profile!(previous, attributes)
      end
      # A version that doesn't follow its parent's number names the parent, so
      # operating_profiles:parity replays it from there.
      metadata = {
        version: profile.version, effective_on: profile.effective_on.iso8601, reason: profile.reason,
        amended: amend, changed_fields: changed_fields, before_values: before.slice(*changed_fields), after_values: after.slice(*changed_fields)
      }
      metadata[:parent_version] = previous.version unless amend || profile.version == previous.version + 1
      # Setting a value the baseline already stores, but the split would have
      # resolved differently (a workbook tip default, say), changes no stored
      # field. Record what it changed from the resolved values instead.
      if changed_fields.empty? && !amend && previous.legacy_workbook_baseline?
        resolved_fields = after.keys.reject { |key| after.fetch(key) == base.fetch(key) }
        metadata.merge!(baseline_split: true, resolved_before_values: base.slice(*resolved_fields),
          resolved_after_values: after.slice(*resolved_fields))
      end
      AuditLog.record!(
        user: @actor, company_id: @company.id, organization_id: @company.organization_id,
        action: AUDIT_ACTION, record_type: profile.class.name, record_id: profile.id,
        subject_name: @company.name, event_category: "configuration",
        metadata: metadata
      )
      profile
    end

    # Turning the client portal (or an employee app part) on, today or in a
    # scheduled version, needs Portals & HR while the plan is enforced, and so
    # does switching to client-managed lifecycle mode, even where the portal
    # stayed on through a downgrade. Turning things off, or editing other
    # settings around a flag that's already on, never does.
    def require_entitled!(before, after)
      ENTITLEMENT_GATED_IDS.each do |key|
        PlatformEntitlements.require_switch!(@company, key) if after[key] == true && before[key] != true
      end
      if after[LIFECYCLE_MODE] == "client_managed" && before[LIFECYCLE_MODE] != "client_managed"
        PlatformEntitlements.require_switch!(@company, EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL)
      end
    end

    def intake_rules_format(values)
      format = values.fetch(OperatingProfileCatalog::INTAKE_RULES_FORMAT)
      format == "inherit" ? values.fetch("intake_adapter") : format
    end

    def apply_workbook_overtime_defaults(previous, after)
      adapter = intake_rules_format(after)
      return unless adapter == "cornerstone_workbook"

      # A mode saved for the previous hours source isn't a workbook choice.
      workbook_options = previous.effective_intake_rules_format == adapter ? previous.options : {}
      return if workbook_options.dig("overtime", "mode").present?

      defaults = if previous.inherits_legacy_workbook_defaults?
        PayrollIntake::EffectiveSettings.legacy_workbook_defaults(company: @company, start_date: @effective_on)
      else
        PayrollIntake::EffectiveSettings.period_totals_workbook_defaults(company: @company, source_type: adapter, start_date: @effective_on)
      end
      return unless defaults

      overtime = @changes.fetch("overtime.mode", defaults.fetch(:overtime_mode))
      default_alignment = if overtime == defaults.fetch(:overtime_mode)
        defaults.fetch(:workweek_alignment)
      else
        PayrollIntake::EffectiveSettings.default_workweek_alignment(overtime)
      end
      after["overtime.mode"] = overtime
      after["workweek.alignment"] = @changes.fetch("workweek.alignment") do
        workbook_options.dig("workweek", "alignment").presence || default_alignment
      end
    end

    def resolve_lifecycle_activation_attributes!(previous:, before:, after:)
      mode = after["client_portal.employee_lifecycle_mode"]
      unless mode == "client_managed" && after["client_portal_enabled"] == true
        return {
          lifecycle_mode_activated_at: nil,
          lifecycle_mode_activation_failed_at: nil,
          lifecycle_mode_activation_blockers: {}
        }
      end

      already_activated = previous.persisted? &&
        before["client_portal_enabled"] == true &&
        before["client_portal.employee_lifecycle_mode"] == "client_managed" &&
        previous.lifecycle_mode_activated_at.present?
      if already_activated
        return {
          lifecycle_mode_activated_at: previous.lifecycle_mode_activated_at,
          lifecycle_mode_activation_failed_at: nil,
          lifecycle_mode_activation_blockers: {}
        }
      end

      activating = @effective_on <= PayrollBusinessClock.today
      # Activating inline skips LifecycleModeActivationService, so re-check
      # its entitlement guard here (a retry after a blocked activation, say).
      PlatformEntitlements.require_switch!(@company, EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL) if activating
      preflight = LifecycleModePreflight.evaluate(@company)
      raise Invalid, preflight.error_messages.join(" ") unless preflight.passed?

      {
        lifecycle_mode_activated_at: (activating ? Time.current : nil),
        lifecycle_mode_activation_failed_at: nil,
        lifecycle_mode_activation_blockers: {}
      }
    end

    def switch_kept_on?(key, before, after)
      EmployeeAppSwitch::KEYS.include?(key) && before[key] == true && after[key] == true
    end

    def append_profile!(previous, attributes)
      # A backfilled baseline can already start on the first draft date. Retain
      # its settings and provenance on the preceding day, as for a lazy baseline.
      if previous.effective_on == @effective_on
        previous.update!(effective_on: @effective_on - 1, ends_on: @effective_on - 1)
      elsif previous.ends_on.nil? || previous.ends_on >= @effective_on
        previous.update!(ends_on: @effective_on - 1)
      end

      # The employee app switch can split an earlier version ahead of a
      # scheduled one, so the next number follows the highest, not the parent.
      @company.client_operating_profiles.create!(
        **attributes,
        effective_on: @effective_on,
        version: @company.client_operating_profiles.maximum(:version).to_i + 1,
        lock_version: @lock_version + 1
      )
    end
  end
end
