# frozen_string_literal: true

module ExternalWorkforceHistory
  # Dark-merge gate: the snapshot workspace exists only for a demo company with
  # the phone clock switched on, exactly like the other timekeeping pages.
  module Gate
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY

    module_function

    def enabled?(company)
      company.present? && company.demo? && !company.practice_copy? && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    # Canonical parent lock order for snapshot writes:
    #   Organization (FOR SHARE) -> Company (FOR SHARE) -> CompanyModuleSwitch (FOR SHARE)
    #   -> authorize.call(locked_company)
    def with_locked_company(company, authorize:)
      Current.prevent_view_as_side_effects!

      ExternalWorkforceSnapshot.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_org.id && locked_org.active? &&
                locked_company.active? && locked_company.operating? && locked_company.demo? && !locked_company.practice_copy?
              raise ModuleSwitch::Off, "This module is off"
            end

            locked_company.association(:organization).target = locked_org
            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
              actor = authorize.call(locked_company)
              yield locked_company, actor
            end
          end
        end
      end
    end
  end
end
