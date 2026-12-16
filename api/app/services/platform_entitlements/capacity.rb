# frozen_string_literal: true

module PlatformEntitlements
  # Shared counts behind organization capacity limits. The client limit
  # counts active live payroll clients only (no demos, practice copies or
  # inactive companies); staff seats count active billable staff only.
  module Capacity
    BILLABLE_STAFF_ROLES = %w[org_admin admin manager accountant tax_only].freeze

    class << self
      def live_payroll_clients(organization)
        organization.companies.live_payroll.active
      end

      def active_live_payroll_client_count(organization)
        live_payroll_clients(organization).count
      end

      def billable_staff(organization)
        User.where(organization_id: organization.id, role: BILLABLE_STAFF_ROLES, active: true)
      end

      def billable_staff_seat_count(organization)
        billable_staff(organization).count
      end

      # The seasonal boost lasts through seasonal_seats_active_until on the
      # Guam calendar.
      def seasonal_boost_active?(organization_view, on: PayrollBusinessClock.today)
        active_until = organization_view.seasonal_seats_active_until
        active_until.present? && active_until >= on
      end

      # nil when staff seats are unlimited.
      def staff_seat_capacity(organization_view, on: PayrollBusinessClock.today)
        limits = organization_view.limits
        regular = limits["staff_seat_limit"]
        return if regular.nil?

        regular + (seasonal_boost_active?(organization_view, on: on) ? limits["seasonal_seat_limit"].to_i : 0)
      end

      def summary(organization_view, on: PayrollBusinessClock.today)
        organization = organization_view.organization
        limits = organization_view.limits
        clients = active_live_payroll_client_count(organization)
        seats = billable_staff_seat_count(organization)
        seat_capacity = staff_seat_capacity(organization_view, on: on)
        {
          live_payroll_clients: {
            count: clients, limit: limits["client_limit"], unlimited: limits["client_limit"].nil?,
            over_limit: !limits["client_limit"].nil? && clients > limits["client_limit"]
          },
          staff_seats: {
            count: seats, regular_limit: limits["staff_seat_limit"], seasonal_limit: limits["seasonal_seat_limit"],
            seasonal_seats_active_until: organization_view.seasonal_seats_active_until&.iso8601,
            seasonal_boost_active: seasonal_boost_active?(organization_view, on: on),
            capacity: seat_capacity, unlimited: seat_capacity.nil?, over_limit: !seat_capacity.nil? && seats > seat_capacity
          },
          custom_domain_limit: limits["custom_domain_limit"]
        }
      end
    end
  end
end
