# frozen_string_literal: true

module ExternalWorkforceHistory
  # Dark-merge gate: the snapshot workspace exists for a demo company with the
  # phone clock switched on, and for an active real company running live
  # payroll during its AIRE cutover. Phone clock and an active AIRE source
  # can't both be on for a real company (ModuleSwitch's single-clock rule), so
  # a real company qualifies either while its AIRE source is still active
  # (snapshot import and verification before cutover) or once the phone clock
  # is on and it has opted in with cutoff notices
  # (Timekeeping::RealCompanyRollout; mapping after cutover). A real company
  # with only the phone clock on (Cornerstone Tax) stays dark.
  module Gate
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    AIRE_SOURCE_TYPE = "aire_services"

    module_function

    def enabled?(company)
      return false unless company.present? && !company.practice_copy? && company.organization&.active?
      return ModuleSwitch.on?(company, SWITCH_KEY) if company.demo?
      return false unless company.active? && company.operating?

      aire_source_active?(company) ||
        (ModuleSwitch.on?(company, SWITCH_KEY) && Timekeeping::RealCompanyRollout.opted_in?(company))
    end

    def aire_source_active?(company, lock: nil)
      scope = TimeTrackingSource.active.where(company_id: company.id, source_type: AIRE_SOURCE_TYPE)
      scope = scope.lock(lock) if lock
      scope.exists?
    end

    # Canonical parent lock order for snapshot writes:
    #   Organization (FOR SHARE) -> Company (FOR SHARE) -> CompanyModuleSwitch (FOR SHARE)
    #   -> authorize.call(locked_company)
    # A real company before cutover holds its active AIRE source FOR SHARE in
    # place of the switch, so deactivating the source waits for the write.
    def with_locked_company(company, authorize:)
      Current.prevent_view_as_side_effects!

      ExternalWorkforceSnapshot.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_org.id && locked_org.active? &&
                locked_company.active? && locked_company.operating? && !locked_company.practice_copy?
              raise ModuleSwitch::Off, "This module is off"
            end

            locked_company.association(:organization).target = locked_org
            if !locked_company.demo? && aire_source_active?(locked_company, lock: "FOR SHARE")
              yield locked_company, authorize.call(locked_company)
            else
              ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
                Timekeeping::RealCompanyRollout.with_opt_in!(locked_company) do
                  actor = authorize.call(locked_company)
                  yield locked_company, actor
                end
              end
            end
          end
        end
      end
    end
  end
end
