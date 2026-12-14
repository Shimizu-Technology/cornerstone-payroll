# frozen_string_literal: true

# Turns an organization's Tax Practice timekeeping master (p4.05) on or off
# without the admin flow, for specs of the readers it switches over.
module NativeClockMasterHelpers
  def native_clock_master_on!(organization)
    TenantScope.as_system(reason: "Spec native clock master") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY,
        turned_on_at: Time.current)
    end
  end

  def native_clock_master_off!(organization, actor:)
    TenantScope.as_system(reason: "Spec native clock master") do
      OrganizationModuleSwitch.open.find_by!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY)
        .update!(turned_off_at: Time.current, turned_off_by: actor, off_reason: "Spec rollback")
    end
  end
end

RSpec.configure { |config| config.include NativeClockMasterHelpers }
