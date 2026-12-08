# frozen_string_literal: true

module OrganizationModuleSwitchService
  KEYS = OrganizationModuleSwitch::KEYS

  LABELS = {
    OrganizationModuleSwitch::FIRM_OPS_KEY => "Firm Operations",
    OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY => "Tax staff shared login"
  }.freeze

  # Turning these switches on requires the actor's own second factor verified
  # within MfaPolicy::STEP_UP_MAX_AGE_MINUTES and rejects Clerk `act`
  # impersonation tokens. Turning them off stays available as a kill switch.
  SECOND_FACTOR_KEYS = [
    OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY
  ].freeze

  ReadinessCheck = Data.define(:key, :label, :status, :detail) do
    def blocking?
      status == "failed"
    end

    def as_json(*)
      { key: key, label: label, status: status, detail: detail }
    end
  end

  class Error < StandardError; end
  class Conflict < Error; end
  class Forbidden < Error; end
  class Invalid < Error; end
  class StepUpRequired < Error; end

  class NotReady < Invalid
    attr_reader :failures

    def initialize(failures)
      @failures = failures
      super(failures.map(&:detail).join(" "))
    end
  end

  class ModuleNotEntitled < Forbidden
    attr_reader :module_key, :switch_key

    def initialize(message, module_key:, switch_key:)
      @module_key = module_key
      @switch_key = switch_key
      super(message)
    end
  end

  class << self
    def on?(organization, key)
      validate_key!(key)
      return false unless organization.present?

      OrganizationModuleSwitch.for_organization(organization).for_key(key).open.exists?
    end

    def allowed?(actor, organization)
      actor.present? &&
        organization.present? &&
        StaffRolePolicy.allowed?(actor, :manage_organization_modules) &&
        actor.payroll_access_allowed? &&
        (actor.super_admin? || actor.organization_id == organization.id)
    end

    def second_factor_required?(key)
      SECOND_FACTOR_KEYS.include?(key)
    end

    def label_for(key)
      LABELS.fetch(key)
    end

    def evaluate_readiness(organization, key)
      validate_key!(key)
      label = LABELS.fetch(key)
      checks = [
        if organization.active?
          ReadinessCheck.new(
            key: "organization_active",
            label: "Organization is active",
            status: "passed",
            detail: "Organization is active."
          )
        else
          ReadinessCheck.new(
            key: "organization_active",
            label: "Organization is active",
            status: "failed",
            detail: "Organization must be active before turning on #{label}."
          )
        end
      ]

      if key == OrganizationModuleSwitch::FIRM_OPS_KEY
        has_default_book = FinanceBook.where(
          organization_id: organization.id,
          kind: "organization",
          is_default: true,
          active: true
        ).exists?
        checks << if has_default_book
          ReadinessCheck.new(
            key: "default_finance_book",
            label: "Default organization finance book exists",
            status: "passed",
            detail: "Default organization finance book is ready."
          )
        else
          ReadinessCheck.new(
            key: "default_finance_book",
            label: "Default organization finance book exists",
            status: "failed",
            detail: "Organization must have an active default finance book before turning on #{label}."
          )
        end
      end

      checks
    end

    def status_for(organization)
      entitlement_view = PlatformEntitlements.for_organization(organization)
      histories = KEYS.index_with do |key|
        OrganizationModuleSwitch.for_organization(organization).for_key(key).order(id: :desc).limit(5).to_a
      end
      user_ids = histories.values.flatten.flat_map { |row| [ row.turned_on_by_id, row.turned_off_by_id ] }.compact.uniq
      names = User.where(id: user_ids).pluck(:id, :name).to_h

      {
        organization_id: organization.id,
        organization_name: organization.name,
        enforcement_mode: entitlement_view.enforcement_mode,
        module_switches: KEYS.map do |key|
          rows = histories.fetch(key)
          open_row = rows.find(&:open?)
          owning_module = PlatformModuleCatalog.owning_module(key)
          entitled = entitlement_view.entitled?(owning_module)
          permitted = entitlement_view.permits?(owning_module)
          readiness = evaluate_readiness(organization, key)
          failing = readiness.select(&:blocking?)
          blocker = if !permitted
            "Organization is not entitled to #{PlatformModuleCatalog.module_definition(owning_module).fetch(:label)}."
          elsif failing.any?
            failing.map(&:detail).join(" ")
          end

          {
            key: key,
            label: LABELS.fetch(key),
            on: open_row.present?,
            open_switch_id: open_row&.id,
            expected_id: open_row&.id,
            latest_id: rows.first&.id,
            turned_on_at: open_row&.turned_on_at&.iso8601,
            turned_on_by: open_row ? names[open_row.turned_on_by_id] : nil,
            owning_module: owning_module,
            entitled: entitled,
            permitted: permitted,
            enforcement_mode: entitlement_view.enforcement_mode,
            second_factor_required: second_factor_required?(key),
            checks: open_row&.checks || {},
            readiness_checks: readiness.map(&:as_json),
            ready: failing.empty?,
            activation_blocker: blocker,
            history: rows.flat_map { |row| history_entries_for(row, names) }.first(5)
          }
        end
      }
    end

    # Atomically turns ON an organization operational module switch.
    #
    # Canonical lock order:
    #   Organization (FOR NO KEY UPDATE)
    #   -> open OrganizationModuleSwitch rows for (organization_id, key) (FOR UPDATE)
    #
    # Re-reads PlatformEntitlements inside the Organization lock so concurrent
    # entitlement revocations or enforcement flips can never race an activation.
    def turn_on!(organization, key, actor:, expected_id:, checks: {}, reason: nil, session_claims: nil)
      Current.prevent_view_as_side_effects!
      validate_key!(key)
      raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, organization)

      validate_checks_input!(checks)
      normalized_reason = normalize_optional_reason!(reason)
      validate_expected_id!(expected_id)

      OrganizationModuleSwitch.transaction do
        locked_organization = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, locked_organization)

        open_switch = lock_open_switch(locked_organization, key)

        ensure_entitled!(locked_organization, key)

        if expected_id == :unset
          if open_switch.present?
            require_second_factor!(key, session_claims)
            if key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY && !locked_organization.tax_staff_shared_login_enabled?
              before_values = { "on" => true, "tax_staff_shared_login_enabled" => false }
              locked_organization.update!(tax_staff_shared_login_enabled: true)
              after_values = { "on" => true, "tax_staff_shared_login_enabled" => true }
              record_audit!(
                organization: locked_organization,
                actor: actor,
                key: key,
                switch: open_switch,
                event: "turned_on",
                before_values: before_values,
                after_values: after_values,
                reason: normalized_reason
              )
            end
            next open_switch
          end
        elsif open_switch.present? || !expected_id.nil?
          raise Conflict, "This organization module switch changed. Reload its status and try again."
        end

        readiness = evaluate_readiness(locked_organization, key)
        failures = readiness.select(&:blocking?)
        raise NotReady, failures if failures.any?

        # Check step-up after entitlement, conflict, and readiness checks so an
        # admin isn't prompted to re-verify for a request that would be refused.
        require_second_factor!(key, session_claims)

        now = ApplicationRecord.database_now
        before_values = build_audit_values(locked_organization, key, on: false)
        recorded_checks = snapshot_readiness_checks(readiness)

        switch = OrganizationModuleSwitch.create!(
          organization: locked_organization,
          key: key,
          turned_on_at: now,
          turned_on_by: actor,
          checks: recorded_checks
        )

        if key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY
          locked_organization.update!(tax_staff_shared_login_enabled: true)
        end

        after_values = build_audit_values(locked_organization, key, on: true)
        record_audit!(
          organization: locked_organization,
          actor: actor,
          key: key,
          switch: switch,
          event: "turned_on",
          before_values: before_values,
          after_values: after_values,
          reason: normalized_reason
        )

        switch
      end
    end

    # Atomically turns OFF an organization operational module switch.
    #
    # Canonical lock order:
    #   Organization (FOR NO KEY UPDATE)
    #   -> open OrganizationModuleSwitch rows for (organization_id, key) (FOR UPDATE)
    def turn_off!(organization, key, actor:, expected_id:, reason:)
      Current.prevent_view_as_side_effects!
      validate_key!(key)
      raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, organization)

      normalized_reason = normalize_required_reason!(reason)
      validate_expected_id!(expected_id)

      OrganizationModuleSwitch.transaction do
        locked_organization = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, locked_organization)

        open_switch = lock_open_switch(locked_organization, key)

        if expected_id == :unset
          if open_switch.nil?
            if key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY && locked_organization.tax_staff_shared_login_enabled?
              before_values = { "on" => false, "tax_staff_shared_login_enabled" => true }
              locked_organization.update!(tax_staff_shared_login_enabled: false)
              after_values = { "on" => false, "tax_staff_shared_login_enabled" => false }
              record_audit!(
                organization: locked_organization,
                actor: actor,
                key: key,
                switch: nil,
                event: "turned_off",
                before_values: before_values,
                after_values: after_values,
                reason: normalized_reason,
                off_reason: normalized_reason
              )
            end
            next nil
          end
        elsif open_switch.nil? || open_switch.id != expected_id
          raise Conflict, "This organization module switch changed. Reload its status and try again."
        end

        now = [ ApplicationRecord.database_now, open_switch.turned_on_at ].max
        before_values = build_audit_values(locked_organization, key, on: true)

        open_switch.update!(
          turned_off_at: now,
          turned_off_by: actor,
          off_reason: normalized_reason
        )

        if key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY
          locked_organization.update!(tax_staff_shared_login_enabled: false)
        end

        after_values = build_audit_values(locked_organization, key, on: false)
        record_audit!(
          organization: locked_organization,
          actor: actor,
          key: key,
          switch: open_switch,
          event: "turned_off",
          before_values: before_values,
          after_values: after_values,
          reason: normalized_reason,
          off_reason: normalized_reason
        )

        open_switch
      end
    end

    private

    def validate_key!(key)
      return if KEYS.include?(key)

      raise Invalid, "Unknown organization module key"
    end

    def validate_checks_input!(checks)
      return if checks.nil? || checks.is_a?(Hash)

      raise Invalid, "Checks must be a JSON object"
    end

    def validate_expected_id!(expected_id)
      return if expected_id == :unset || expected_id.nil? || (expected_id.is_a?(Integer) && expected_id.positive?)

      raise Invalid, "Supply the requested state and the current open switch ID"
    end

    def normalize_required_reason!(reason)
      trimmed = reason.is_a?(String) ? reason.strip : nil
      if trimmed.present? && trimmed.length <= OrganizationModuleSwitch::REASON_MAX_LENGTH
        return trimmed
      end

      raise Invalid, "Enter a reason of up to #{OrganizationModuleSwitch::REASON_MAX_LENGTH} characters"
    end

    def normalize_optional_reason!(reason)
      return nil if reason.nil?
      raise Invalid, "Reason must be a string" unless reason.is_a?(String)

      trimmed = reason.strip
      return nil if trimmed.empty?
      return trimmed if trimmed.length <= OrganizationModuleSwitch::REASON_MAX_LENGTH

      raise Invalid, "Enter a reason of up to #{OrganizationModuleSwitch::REASON_MAX_LENGTH} characters"
    end

    def lock_open_switch(organization, key)
      OrganizationModuleSwitch
        .where(organization_id: organization.id, key: key)
        .open
        .order(:id)
        .lock("FOR UPDATE")
        .to_a
        .first
    end

    def ensure_entitled!(organization, key)
      entitlement_view = PlatformEntitlements.for_organization(organization)
      owning_module = PlatformModuleCatalog.owning_module(key)
      return if entitlement_view.permits?(owning_module)

      label = PlatformModuleCatalog.module_definition(owning_module).fetch(:label)
      raise ModuleNotEntitled.new(
        "Organization is not entitled to #{label} (#{owning_module}).",
        module_key: owning_module,
        switch_key: key
      )
    end

    # A Clerk impersonation token ("act") carries the impersonator's session,
    # not the actor's own second factor, so it never passes.
    def require_second_factor!(key, session_claims)
      return unless second_factor_required?(key)
      return if session_claims.is_a?(Hash) && !session_claims.key?("act") &&
        MfaPolicy.recently_verified_second_factor?(session_claims)

      raise StepUpRequired, "Confirm it's you with your second sign-in step to turn on #{LABELS.fetch(key)}."
    end

    def snapshot_readiness_checks(readiness)
      readiness.each_with_object({}) do |check, acc|
        acc[check.key] = {
          "status" => check.status,
          "label" => check.label,
          "detail" => check.detail
        }
      end
    end

    def build_audit_values(organization, key, on:)
      values = { "on" => on }
      if key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY
        values["tax_staff_shared_login_enabled"] = organization.tax_staff_shared_login_enabled?
      end
      values
    end

    def record_audit!(organization:, actor:, key:, switch:, event:, before_values:, after_values:, reason: nil, off_reason: nil)
      event_category = key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY ? "security" : "configuration"
      AuditLog.record!(
        user: actor,
        organization_id: organization.id,
        company_id: nil,
        action: "organization_module_switch##{event}",
        record_type: "OrganizationModuleSwitch",
        record_id: switch&.id,
        subject_name: "#{organization.name} (#{key})",
        event_category: event_category,
        metadata: {
          "switch_key" => key,
          "switch_id" => switch&.id,
          "before_values" => before_values,
          "after_values" => after_values,
          "checks" => switch&.checks,
          "reason" => reason,
          "off_reason" => off_reason
        }.compact
      )
    end

    def history_entries_for(row, names)
      started = {
        id: row.id,
        on: true,
        at: row.turned_on_at&.iso8601,
        by: names[row.turned_on_by_id],
        checks: row.checks
      }
      return [ started ] if row.open?

      closed = {
        id: row.id,
        on: false,
        at: row.turned_off_at&.iso8601,
        by: names[row.turned_off_by_id],
        reason: row.off_reason
      }
      [ closed, started ]
    end
  end
end
