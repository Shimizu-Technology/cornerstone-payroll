# frozen_string_literal: true

module PlatformEntitlements
  # Platform Admin writer and dry-run previewer for Organization and Company
  # entitlements. Every write takes effect immediately on Guam today, validates
  # permissions/impersonation/fresh second-factor step-up, evaluates conflicts
  # inside canonical locks, refuses downgrades/revocations with active dependent
  # activations (409 Conflict until atomic cascade ships), syncs
  # organizations.client_limit atomically, and appends one insert-only AuditLog.
  class Updater
    include Locking

    class Error < StandardError; end
    class Forbidden < Error; end
    class StepUpRequired < Error; end

    class Invalid < Error
      attr_reader :code

      def initialize(message, code: "invalid_entitlement")
        super(message)
        @code = code
      end
    end

    class Conflict < Error
      attr_reader :code, :conflicts, :requires_confirmation, :confirmation_flags_required

      def initialize(message, code:, conflicts:, requires_confirmation:, confirmation_flags_required:)
        super(message)
        @code = code
        @conflicts = conflicts
        @requires_confirmation = requires_confirmation
        @confirmation_flags_required = confirmation_flags_required
      end
    end

    Result = Struct.new(
      :dry_run, :record, :current_view, :proposed_view, :conflicts,
      :can_apply, :requires_confirmation, :confirmation_flags_required,
      keyword_init: true
    )

    SYSTEM_REASON = "Update platform entitlements"

    def initialize(actor:, session_claims: nil, impersonated: false)
      @actor = actor
      @session_claims = session_claims
      @impersonated = impersonated
    end

    def update_organization!(organization:, params:, dry_run: false)
      input = normalize_params(params)
      authorize_request!(dry_run: dry_run)
      reason = validate_reason!(input["reason"], required: !dry_run)
      confirm_limit_below_current = cast_boolean(input["confirm_limit_below_current"])

      in_scope do
        if dry_run
          preview_organization(organization: organization, input: input, reason: reason,
            confirm_limit_below_current: confirm_limit_below_current)
        else
          persist_organization!(organization: organization, input: input, reason: reason,
            confirm_limit_below_current: confirm_limit_below_current)
        end
      end
    end

    def update_company!(company:, params:, dry_run: false)
      input = normalize_params(params)
      authorize_request!(dry_run: dry_run)
      raise InitialAssigner::PracticeCopyRefused, CompanyEntitlement::PRACTICE_COPY_ERROR if company.practice_copy?

      reason = validate_reason!(input["reason"], required: !dry_run)

      in_scope(company_id: company.id) do
        if dry_run
          preview_company(company: company, input: input, reason: reason)
        else
          persist_company!(company: company, input: input, reason: reason)
        end
      end
    end

    private

    attr_reader :actor, :session_claims, :impersonated

    def preview_organization(organization:, input:, reason:, confirm_limit_below_current:)
      today = PayrollBusinessClock.today
      validate_effective_on!(input["effective_on"], today: today)
      previous = OrganizationEntitlement.current.find_by(organization_id: organization.id)
      current_view = OrganizationView.new(organization, previous)
      record = build_organization_record(organization: organization, previous: previous, input: input, today: today,
        reason: reason.presence || "Dry-run preview")
      validate_record!(record)

      proposed_view = OrganizationView.new(organization, record)
      conflicts = ConflictChecker.for_organization(
        organization: organization, proposed_view: proposed_view, previous_record: previous, today: today
      )
      build_result(
        dry_run: true, record: nil, current_view: current_view, proposed_view: proposed_view,
        conflicts: conflicts, confirm_limit_below_current: confirm_limit_below_current
      )
    end

    def persist_organization!(organization:, input:, reason:, confirm_limit_below_current:)
      ApplicationRecord.transaction do
        locked = lock_organization(organization.id, mode: :for_no_key_update)
        previous = OrganizationEntitlement.current.lock.find_by(organization_id: locked.id)
        today = PayrollBusinessClock.today
        validate_effective_on!(input["effective_on"], today: today)

        current_view = OrganizationView.new(locked, previous)
        record = build_organization_record(organization: locked, previous: previous, input: input, today: today, reason: reason)
        validate_record!(record)

        proposed_view = OrganizationView.new(locked, record)
        conflicts = ConflictChecker.for_organization(
          organization: locked, proposed_view: proposed_view, previous_record: previous, today: today
        )
        enforce_conflicts!(conflicts, confirm_limit_below_current: confirm_limit_below_current)

        close!(previous, today: today)
        record.save!
        if locked.client_limit != record.limits["client_limit"]
          locked.update!(client_limit: record.limits["client_limit"])
        end
        audit!(record, previous, organization_id: locked.id, company_id: nil, reason: reason,
          extra_metadata: (confirm_limit_below_current ? { confirm_limit_below_current: true } : {}))

        build_result(
          dry_run: false, record: record, current_view: current_view,
          proposed_view: OrganizationView.new(locked, record),
          conflicts: conflicts, confirm_limit_below_current: confirm_limit_below_current
        )
      end
    end

    def preview_company(company:, input:, reason:)
      today = PayrollBusinessClock.today
      validate_effective_on!(input["effective_on"], today: today)
      organization = company.organization
      organization_view = PlatformEntitlements.for_organization(organization)
      previous = CompanyEntitlement.current.find_by(company_id: company.id)
      current_view = CompanyView.new(company, previous, organization_view)
      record = build_company_record(company: company, organization: organization, previous: previous, input: input,
        today: today, reason: reason.presence || "Dry-run preview")
      validate_record!(record)

      proposed_view = CompanyView.new(company, record, organization_view)
      conflicts = ConflictChecker.for_company(company: company, proposed_view: proposed_view, today: today)
      build_result(
        dry_run: true, record: nil, current_view: current_view, proposed_view: proposed_view,
        conflicts: conflicts, confirm_limit_below_current: false
      )
    end

    def persist_company!(company:, input:, reason:)
      ApplicationRecord.transaction do
        organization = lock_organization(company.organization_id, mode: :for_share)
        locked = Company.lock("FOR UPDATE").find(company.id)
        raise Error, "Company moved to another organization; try again" unless locked.organization_id == organization.id
        raise InitialAssigner::PracticeCopyRefused, CompanyEntitlement::PRACTICE_COPY_ERROR if locked.practice_copy?

        previous = CompanyEntitlement.current.lock.find_by(company_id: locked.id)
        today = PayrollBusinessClock.today
        validate_effective_on!(input["effective_on"], today: today)

        organization_view = PlatformEntitlements.for_organization(organization)
        current_view = CompanyView.new(locked, previous, organization_view)
        record = build_company_record(company: locked, organization: organization, previous: previous, input: input,
          today: today, reason: reason)
        validate_record!(record)

        proposed_view = CompanyView.new(locked, record, organization_view)
        conflicts = ConflictChecker.for_company(company: locked, proposed_view: proposed_view, today: today)
        enforce_conflicts!(conflicts, confirm_limit_below_current: false)

        close!(previous, today: today)
        record.save!
        audit!(record, previous, organization_id: organization.id, company_id: locked.id, reason: reason)

        build_result(
          dry_run: false, record: record, current_view: current_view,
          proposed_view: CompanyView.new(locked, record, organization_view),
          conflicts: conflicts, confirm_limit_below_current: false
        )
      end
    end

    def authorize_request!(dry_run:)
      unless StaffRolePolicy.allowed?(actor, :manage_platform)
        raise Forbidden, StaffRolePolicy.error_message(:manage_platform)
      end

      if impersonated || Current.view_as_grant.present? || clerk_impersonation?(session_claims)
        raise Forbidden, "Exit Sign in as before changing platform entitlements."
      end

      return if dry_run
      return if session_claims.is_a?(Hash) && MfaPolicy.recently_verified_second_factor?(session_claims)

      raise StepUpRequired, "Fresh two-step verification is required before changing platform entitlements."
    end

    def build_organization_record(organization:, previous:, input:, today:, reason:)
      enforcement_mode = input.key?("enforcement_mode") ? input["enforcement_mode"] : (previous&.enforcement_mode || ADVISORY)
      enabled_module_keys = if input.key?("enabled_module_keys")
        input["enabled_module_keys"]
      else
        previous ? Array(previous.enabled_module_keys) : []
      end
      base_limits = previous ? previous.limits.to_h.stringify_keys : { "client_limit" => organization.client_limit }
      limits = merge_limits(base_limits, input["limits"], key_present: input.key?("limits"))
      seasonal_until = if input.key?("seasonal_seats_active_until")
        parse_optional_date!(input["seasonal_seats_active_until"], field_name: "seasonal_seats_active_until")
      else
        previous&.seasonal_seats_active_until
      end

      OrganizationEntitlement.new(
        organization: organization,
        enforcement_mode: enforcement_mode,
        enabled_module_keys: enabled_module_keys,
        limits: limits,
        seasonal_seats_active_until: seasonal_until,
        effective_on: today,
        ends_on: nil,
        superseded_at: nil,
        version: OrganizationEntitlement.where(organization_id: organization.id).maximum(:version).to_i + 1,
        changed_by: (actor if actor.is_a?(User)),
        reason: reason
      )
    end

    def build_company_record(company:, organization:, previous:, input:, today:, reason:)
      plan_key = input.key?("plan_key") ? input["plan_key"] : previous&.plan_key
      addon_module_keys = if input.key?("addon_module_keys")
        input["addon_module_keys"]
      else
        previous ? Array(previous.addon_module_keys) : []
      end
      payer_type = input.key?("payer_type") ? input["payer_type"] : (previous&.payer_type || "firm")
      enforcement_mode = input.key?("enforcement_mode") ? input["enforcement_mode"] : (previous&.enforcement_mode || ADVISORY)
      base_limits = previous ? previous.limits.to_h.stringify_keys : {}
      limits = merge_limits(base_limits, input["limits"], key_present: input.key?("limits"))

      CompanyEntitlement.new(
        company: company,
        organization: organization,
        plan_key: plan_key,
        addon_module_keys: addon_module_keys,
        payer_type: payer_type,
        enforcement_mode: enforcement_mode,
        limits: limits,
        effective_on: today,
        ends_on: nil,
        superseded_at: nil,
        version: CompanyEntitlement.where(company_id: company.id).maximum(:version).to_i + 1,
        changed_by: (actor if actor.is_a?(User)),
        reason: reason
      )
    end

    def validate_record!(record)
      return if record.valid?

      raise Invalid.new(record.errors.full_messages.join(", "), code: "invalid_entitlement")
    end

    def enforce_conflicts!(conflicts, confirm_limit_below_current:)
      if conflicts[:has_blocking_conflicts]
        raise Conflict.new(
          "Cannot apply entitlement change while dependent features remain active.",
          code: "entitlement_conflicts",
          conflicts: conflicts,
          requires_confirmation: conflicts[:requires_confirmation],
          confirmation_flags_required: conflicts[:confirmation_flags_required]
        )
      end

      return unless conflicts[:requires_confirmation] && !confirm_limit_below_current

      raise Conflict.new(
        "Proposed client limit is below the current active live payroll company count. " \
        "Pass confirm_limit_below_current: true to confirm (existing companies will not be deleted).",
        code: "client_limit_below_current",
        conflicts: conflicts,
        requires_confirmation: true,
        confirmation_flags_required: conflicts[:confirmation_flags_required]
      )
    end

    def build_result(dry_run:, record:, current_view:, proposed_view:, conflicts:, confirm_limit_below_current:)
      requires_confirmation = conflicts[:requires_confirmation]
      can_apply = !conflicts[:has_blocking_conflicts] && (!requires_confirmation || confirm_limit_below_current)
      Result.new(
        dry_run: dry_run,
        record: record,
        current_view: current_view,
        proposed_view: proposed_view,
        conflicts: conflicts,
        can_apply: can_apply,
        requires_confirmation: requires_confirmation,
        confirmation_flags_required: conflicts[:confirmation_flags_required]
      )
    end

    def close!(previous, today:)
      return unless previous

      attributes = { superseded_at: Time.current }
      attributes[:ends_on] = today - 1.day if previous.effective_on < today
      previous.update!(attributes)
    end

    def audit!(record, previous, organization_id:, company_id:, reason:, extra_metadata: {})
      table = record.class.table_name
      action = previous ? "#{table}#updated" : "#{table}#assigned"
      AuditLog.record!(
        user: actor,
        organization_id: organization_id,
        company_id: company_id,
        action: action,
        record_type: record.class.name,
        record_id: record.id,
        event_category: "configuration",
        metadata: {
          version: record.version,
          previous_version: previous&.version,
          reason: reason,
          before: previous && snapshot(previous),
          after: snapshot(record)
        }.merge(extra_metadata)
      )
    end

    def snapshot(record)
      record.attributes.slice(
        "effective_on", "enforcement_mode", "enabled_module_keys", "limits", "seasonal_seats_active_until",
        "plan_key", "addon_module_keys", "payer_type"
      ).transform_values { |value| value.respond_to?(:iso8601) ? value.iso8601 : value }
    end

    def validate_reason!(raw_reason, required:)
      if raw_reason.nil?
        raise Invalid.new("Reason is required (1 to #{EntitlementVersioning::REASON_MAX_LENGTH} characters)", code: "invalid_reason") if required

        return nil
      end

      unless raw_reason.is_a?(String)
        raise Invalid.new("Reason must be a string", code: "invalid_reason")
      end

      trimmed = raw_reason.strip
      if required && trimmed.empty?
        raise Invalid.new("Reason is required (1 to #{EntitlementVersioning::REASON_MAX_LENGTH} characters)", code: "invalid_reason")
      end
      if trimmed.length > EntitlementVersioning::REASON_MAX_LENGTH
        raise Invalid.new("Reason must be at most #{EntitlementVersioning::REASON_MAX_LENGTH} characters", code: "invalid_reason")
      end

      trimmed
    end

    def validate_effective_on!(raw_effective_on, today:)
      return if raw_effective_on.nil? || (raw_effective_on.is_a?(String) && raw_effective_on.strip.empty?)

      parsed = parse_strict_date!(raw_effective_on, field_name: "effective_on")
      return if parsed == today

      raise Invalid.new(
        "Entitlement changes take effect immediately on Guam today (#{today.iso8601}); " \
        "backdated or future-dated effective dates are not supported.",
        code: "invalid_effective_date"
      )
    end

    def parse_optional_date!(value, field_name:)
      return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)

      parse_strict_date!(value, field_name: field_name)
    end

    def parse_strict_date!(value, field_name:)
      return value if value.is_a?(Date) && !value.is_a?(DateTime)
      unless value.is_a?(String) && value.strip.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise Invalid.new("#{field_name} must be an ISO date (YYYY-MM-DD)", code: "invalid_date")
      end

      Date.iso8601(value.strip)
    rescue Date::Error
      raise Invalid.new("#{field_name} must be a valid ISO date (YYYY-MM-DD)", code: "invalid_date")
    end

    def merge_limits(base_limits, raw_limits, key_present:)
      return base_limits.dup unless key_present
      unless raw_limits.is_a?(Hash) || raw_limits.is_a?(ActionController::Parameters)
        raise Invalid.new("limits must be an object", code: "invalid_entitlement")
      end

      incoming = raw_limits.is_a?(ActionController::Parameters) ? raw_limits.to_unsafe_h : raw_limits
      base_limits.merge(incoming.stringify_keys)
    end

    def normalize_params(params)
      hash = params.is_a?(ActionController::Parameters) ? params.to_unsafe_h : params.to_h
      hash.stringify_keys
    end

    def clerk_impersonation?(claims)
      claims.is_a?(Hash) && (claims.key?("act") || claims.key?(:act))
    end

    def cast_boolean(value)
      ActiveModel::Type::Boolean.new.cast(value) == true
    end

    def in_scope(company_id: nil, &block)
      if company_id
        return yield if TenantScope.current&.mode == "system"

        TenantScope.with_company(company_id, &block)
      else
        TenantScope.as_system(reason: SYSTEM_REASON, &block)
      end
    end
  end
end
