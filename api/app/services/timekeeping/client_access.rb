# frozen_string_literal: true

module Timekeeping
  # Only the client namespace opts into this authority. Recheck it with
  # the fresh user and company under each service's existing write locks.
  module ClientAccess
    module_function

    def manager?(user, company)
      !Current.view_as_grant && user&.client? && user.client_access_level == "manager" &&
        company&.active? && company.operating? && !company.practice_copy? &&
        user.organization_id == company.organization_id &&
        user.payroll_access_allowed?(deactivate_closed_practice: false) &&
        user.effective_client_company_ids(fresh: true).include?(company.id)
    end

    def available?(user, company, history: false, write: false)
      return false unless manager?(user, company)
      return false unless history ? Kiosk.manageable_while_paused?(company) : ModuleSwitch.on?(company, PhoneClock::SWITCH_KEY)

      plan = PlatformEntitlements.for_company(company)
      plan.permits_switch?(PhoneClock::SWITCH_KEY) && (!write || plan.permits?(PlatformEntitlements::CLIENT_PORTAL_MODULE))
    end
  end
end
