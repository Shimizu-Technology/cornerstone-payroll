# frozen_string_literal: true

module OrganizationModuleSwitchService
  KEYS = OrganizationModuleSwitch::KEYS

  LABELS = {
    OrganizationModuleSwitch::FIRM_OPS_KEY => "Firm Operations",
    OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY => "Tax staff shared login",
    OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY => "Tax Practice workspace",
    OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY => "Tax Client Portal",
    OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY => "Tax public intake",
    OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY => "Tax Practice timekeeping master",
    OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY => "Website publishing"
  }.freeze

  # Turning these switches on requires the actor's own second factor verified
  # within MfaPolicy::STEP_UP_MAX_AGE_MINUTES and rejects Clerk `act`
  # impersonation tokens. Turning them off stays available as a kill switch.
  SECOND_FACTOR_KEYS = [
    OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
    *OrganizationModuleSwitch::TAX_PRACTICE_KEYS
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

    # memo caches the checks every Tax Practice switch shares (the isolated
    # runtime and the Clerk enrollment lookup) across one status read.
    def evaluate_readiness(organization, key, memo = {})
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

      checks.concat(tax_practice_readiness(organization, label, memo)) if OrganizationModuleSwitch::TAX_PRACTICE_KEYS.include?(key)
      if key == OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY
        checks << readiness_check(
          "tax_practice_workspace_on",
          "Tax Practice workspace is on",
          OrganizationModuleSwitch.for_organization(organization).for_key(OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY).open.exists?,
          passed: "The Tax Practice workspace is on.",
          failed: "Turn on the Tax Practice workspace before turning on #{label}."
        )
      end
      if key == OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY
        checks.concat(website_publishing_readiness(label, memo))
      end
      if key == OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY
        checks << readiness_check(
          "portal_host_label_configured",
          "Branded portal host label is configured",
          organization.portal_host_label.present?,
          passed: "Branded portal host label is configured.",
          failed: "Configure a portal host label before turning on #{label}."
        )
      end
      checks
    end

    # The Tax Practice switches appear only for an organization that could use
    # them: a demo, one entitled to org.tax_practice, or one where a Tax switch
    # is already on (#970). Every other organization sees only the switches it
    # had before, and its status read never asks Clerk anything.
    #
    # The Tax Practice timekeeping master stays hidden until it is on: the
    # p4.08 cutover turns it on through turn_on!, not a settings screen.
    def visible_keys(organization, entitlement_view)
      open_keys = OrganizationModuleSwitch.for_organization(organization).open.distinct.pluck(:key)
      keys = if organization.demo? || entitlement_view.entitled?("org.tax_practice") ||
          open_keys.intersect?(OrganizationModuleSwitch::TAX_PRACTICE_KEYS)
        KEYS
      else
        KEYS - OrganizationModuleSwitch::TAX_PRACTICE_KEYS
      end
      return keys if open_keys.include?(OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY)

      keys - [ OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY ]
    end

    # readiness_memo seeds the shared readiness answers (see
    # evaluate_readiness); an offline caller such as the Tax cutover
    # preflight passes org_admin_mfa so the read never asks Clerk.
    def status_for(organization, readiness_memo: {})
      entitlement_view = PlatformEntitlements.for_organization(organization)
      keys = visible_keys(organization, entitlement_view)
      histories = keys.index_with do |key|
        OrganizationModuleSwitch.for_organization(organization).for_key(key).order(id: :desc).limit(5).to_a
      end
      user_ids = histories.values.flatten.flat_map { |row| [ row.turned_on_by_id, row.turned_off_by_id ] }.compact.uniq
      names = User.where(id: user_ids).pluck(:id, :name).to_h

      {
        organization_id: organization.id,
        organization_name: organization.name,
        enforcement_mode: entitlement_view.enforcement_mode,
        module_switches: keys.map do |key|
          rows = histories.fetch(key)
          open_row = rows.find(&:open?)
          owning_module = PlatformModuleCatalog.owning_module(key)
          entitled = entitlement_view.entitled?(owning_module)
          permitted = entitlement_view.permits?(owning_module)
          readiness = evaluate_readiness(organization, key, readiness_memo)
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
      # The Clerk enrollment lookup is outbound HTTP, so it runs before the
      # Organization lock and transaction; the readiness checks inside the
      # lock reuse it and re-read everything else (#970).
      readiness_memo = {}
      if OrganizationModuleSwitch::TAX_PRACTICE_KEYS.include?(key)
        readiness_memo[:org_admin_mfa] = OrganizationAdminMfaEnrollment.status(organization)
      end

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

        readiness = evaluate_readiness(locked_organization, key, readiness_memo)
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

    # Every Tax Practice switch needs (#970):
    # - RlsDatabase.verify_isolated_runtime! passing on this connection;
    # - an active organization admin with two-step sign-in set up, so grants
    #   can be managed under the unconditional second-factor step-up;
    # - an active tax_practice_counsel clearance, unless the organization is an
    #   immutable demo;
    # - a real malware scanner for Tax documents (the no-op scanner is refused
    #   outside the test environment) and a configured private Tax document
    #   storage target (#973), unless the organization is an immutable demo.
    #   Demo organizations may enable Tax switches without them so non-upload
    #   flows can be exercised; TaxReturnDocumentsController#create,
    #   ScanTaxReturnDocumentJob, and TaxReturnDocument#downloadable? stay
    #   100% fail-closed (503 / clean-only) for every organization, demo included.
    def tax_practice_readiness(organization, label, memo)
      isolation_failure = memo.fetch(:isolated_runtime) { memo[:isolated_runtime] = isolated_runtime_failure }
      mfa = memo.fetch(:org_admin_mfa) { memo[:org_admin_mfa] = OrganizationAdminMfaEnrollment.status(organization) }
      cleared = organization.demo? ||
        OrganizationComplianceClearance.active_for?(organization, OrganizationComplianceClearance::TAX_PRACTICE_COUNSEL)
      scanner_ready = TaxDocumentScanner.readiness_failure.nil?
      storage_ready = TaxDocumentStorage.configuration_failure.nil?
      region_result = memo.fetch(:tax_hosting_region) do
        setting = resolve_tax_practice_setting(organization)
        memo[:tax_hosting_region] = TaxComplianceRegionCheck.evaluate(setting: setting, demo: organization.demo?)
      end

      [
        readiness_check("tax_isolation_ready", "Tax data isolation is ready", isolation_failure.nil?,
          passed: "Tax data isolation is ready.",
          failed: "Tax data isolation isn't ready, so #{label} can't be turned on."),
        readiness_check("org_admin_mfa_enrolled", "An organization admin has two-step sign-in", mfa == :enrolled,
          passed: "An active organization admin has two-step sign-in set up.",
          failed: if mfa == :unknown
                    "Couldn't confirm that an organization admin has two-step sign-in. Try again shortly."
                  else
                    "An active organization admin must set up two-step sign-in before turning on #{label}."
                  end),
        readiness_check("tax_practice_counsel_clearance", "Counsel clearance is recorded", cleared,
          passed: organization.demo? ? "Demo organizations don't need counsel clearance." : "An active counsel clearance is on file.",
          failed: "A platform admin must record counsel clearance before turning on #{label}."),
        readiness_check("tax_malware_scanner_ready", "Tax document malware scanning is configured",
          scanner_ready || organization.demo?,
          passed: if scanner_ready
                    "Tax documents are scanned for malware before anyone can open them."
                  else
                    "Demo organizations can turn on #{label} without a malware scanner; Tax document uploads stay paused until a real scanner is configured."
                  end,
          failed: "A real malware scanner must be configured for Tax documents before turning on #{label}."),
        readiness_check("tax_document_storage_ready", "Private Tax document storage is configured",
          storage_ready || organization.demo?,
          passed: if storage_ready
                    "Tax documents have their own private storage and quarantine."
                  else
                    "Demo organizations can turn on #{label} without private Tax document storage; Tax document uploads stay paused until dedicated storage is configured."
                  end,
          failed: "Private Tax document storage must be configured before turning on #{label}."),
        readiness_check("tax_hosting_region_ready", "Tax hosting regions match compliance policy",
          region_result.passed?,
          passed: if organization.demo?
                    "Demo organizations are exempt from live Tax hosting region enforcement (#{region_result.detail})."
                  else
                    "#{region_result.summary}."
                  end,
          failed: "#{region_result.summary}. Update the hosting region or compliance policy before turning on #{label}.")
      ]
    end

    def resolve_tax_practice_setting(organization)
      TaxPracticeSetting.lookup_region_policy(organization)
    rescue ActiveRecord::StatementInvalid, RlsDatabase::IsolatedRuntimeNotReadyError
      TaxPracticeSetting.new(organization_id: organization.id)
    end

    def website_publishing_readiness(label, memo)
      isolation_failure = memo.fetch(:isolated_runtime) { memo[:isolated_runtime] = isolated_runtime_failure }
      [
        readiness_check("website_isolation_ready", "Website data isolation is ready", isolation_failure.nil?,
          passed: "Website data isolation is ready.",
          failed: "Website data isolation isn't ready, so #{label} can't be turned on.")
      ]
    end

    def isolated_runtime_failure
      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
      nil
    rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
      Rails.logger.warn("[OrganizationModuleSwitchService] Tax isolation not ready: #{error.class}")
      error
    end

    def readiness_check(key, label, ok, passed:, failed:)
      ReadinessCheck.new(key: key, label: label, status: ok ? "passed" : "failed", detail: ok ? passed : failed)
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
      event_category = SECOND_FACTOR_KEYS.include?(key) ? "security" : "configuration"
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
