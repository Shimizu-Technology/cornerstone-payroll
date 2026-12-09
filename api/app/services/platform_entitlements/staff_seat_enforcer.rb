# frozen_string_literal: true

module PlatformEntitlements
  # Enforces billable staff seat limits (with Guam-calendar seasonal seat boosts)
  # across every user-adding, role-promotion, and reactivation path.
  #
  # Must be called inside an open database transaction that already holds
  # OrganizationLock on the target organization at FOR NO KEY UPDATE (or stronger).
  class StaffSeatEnforcer
    CODE = "staff_seat_limit_reached"
    ADVISORY_WARNING_CODE = "staff_seat_limit_exceeded"
    OVERRIDE_AUDIT_ACTION = "organization_entitlements#staff_seat_limit_overridden"

    class LimitReached < StandardError
      attr_reader :code, :details

      def initialize(message, details:, code: CODE)
        super(message)
        @code = code
        @details = details
      end
    end

    Result = Data.define(:warnings, :override_applied, :override_reason, :details, :actor, :organization) do
      def record_override_audit!(target_user:, action_source:)
        return unless override_applied

        AuditLog.record!(
          user: actor,
          organization_id: organization.id,
          company_id: nil,
          action: OVERRIDE_AUDIT_ACTION,
          record_type: "users",
          record_id: target_user.id,
          subject_name: target_user.name.presence || target_user.email,
          event_category: "security",
          metadata: {
            reason: override_reason,
            action_source: action_source,
            target_role: target_user.role,
            **details
          }
        )
      end
    end

    def self.billable_role?(role)
      Capacity::BILLABLE_STAFF_ROLES.include?(role.to_s)
    end

    def self.consumes_additional_seat?(was_active:, was_role:, will_be_active:, will_be_role:)
      was_billable = was_active == true && billable_role?(was_role)
      will_be_billable = will_be_active == true && billable_role?(will_be_role)
      !was_billable && will_be_billable
    end

    def initialize(organization:, actor:, override_seat_limit: false, override_reason: nil)
      @organization = organization
      @actor = actor
      @override_seat_limit = override_seat_limit == true
      @override_reason = override_reason.to_s.strip
    end

    def check!(was_active:, was_role:, will_be_active:, will_be_role:, on: PayrollBusinessClock.today)
      return empty_result unless self.class.consumes_additional_seat?(
        was_active: was_active,
        was_role: was_role,
        will_be_active: will_be_active,
        will_be_role: will_be_role
      )

      in_system_scope do
        locked_org = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        org_view = PlatformEntitlements.for_organization(locked_org)
        regular_limit = org_view.limits["staff_seat_limit"]
        return empty_result if regular_limit.nil?

        seasonal_limit = org_view.limits["seasonal_seat_limit"].to_i
        seasonal_boost_active = Capacity.seasonal_boost_active?(org_view, on: on)
        effective_limit = Capacity.staff_seat_capacity(org_view, on: on)
        current_count = Capacity.billable_staff_seat_count(locked_org)

        return empty_result if current_count + 1 <= effective_limit

        details = {
          current_count: current_count,
          staff_seat_limit: regular_limit,
          seasonal_seat_limit: seasonal_limit,
          seasonal_seats_active_until: org_view.seasonal_seats_active_until&.iso8601,
          seasonal_boost_active: seasonal_boost_active,
          effective_seat_limit: effective_limit
        }

        unless org_view.enforced?
          warning = {
            code: ADVISORY_WARNING_CODE,
            message: "Billable staff seat limit (#{effective_limit}) exceeded (#{current_count + 1}/#{effective_limit}) in advisory mode.",
            **details
          }
          return Result.new(
            warnings: [ warning ],
            override_applied: false,
            override_reason: nil,
            details: details,
            actor: @actor,
            organization: locked_org
          )
        end

        if @override_seat_limit && @actor&.super_admin?
          if @override_reason.blank? || @override_reason.length > EntitlementVersioning::REASON_MAX_LENGTH
            raise LimitReached.new(
              "An audit reason of 1–#{EntitlementVersioning::REASON_MAX_LENGTH} characters is required to override the billable staff seat limit.",
              details: details
            )
          end

          return Result.new(
            warnings: [],
            override_applied: true,
            override_reason: @override_reason,
            details: details,
            actor: @actor,
            organization: locked_org
          )
        end

        raise LimitReached.new(
          "Billable staff seat limit reached for this organization (#{current_count}/#{effective_limit}).",
          details: details
        )
      end
    end

    private

    def empty_result
      Result.new(
        warnings: [],
        override_applied: false,
        override_reason: nil,
        details: {},
        actor: @actor,
        organization: @organization
      )
    end

    def in_system_scope(&block)
      return yield if TenantScope.current&.mode == "system"

      TenantScope.as_system(reason: "Evaluate organization staff seat entitlements", &block)
    end
  end
end
