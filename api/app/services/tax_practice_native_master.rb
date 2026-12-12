# frozen_string_literal: true

# Whether an organization's Payroll readers use the native Tax Practice
# records (p4.05, #997): org.tax_practice.native_clock_master is on. Off
# everywhere until the p4.08 cutover turns it on, and while it is off every
# profitability, work hours and practice timekeeping path behaves as before.
#
# Once it is on:
# - client profitability matches hours to client and staff links by the
#   native Tax IDs p4.04 backfilled (ClientProfitability::LinkResolver);
# - "Refresh hours from Tax" and the nightly refresh stop importing from the
#   legacy Tax app, so its feed never overwrites the organization's hours;
# - the practice company's client, category and task choices come from the
#   organization's own TaxClient, PracticeServiceType and PracticeServiceTask
#   rows (CHOICE_SOURCE), and new work lines record their native IDs.
#
# Read through organization_module_runtime_state, which answers in every
# scope (Payroll company or system, Tax, or none) for the organization the
# scope belongs to, so no caller nests one scope inside another to ask.
module TaxPracticeNativeMaster
  KEY = OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY
  # TimekeepingPracticeChoice#source_instance of choices read from the
  # native records; their source_id is the native record's ID.
  CHOICE_SOURCE = "tax_practice"

  module_function

  def enabled?(organization_or_id)
    organization_id = organization_or_id.is_a?(Organization) ? organization_or_id.id : organization_or_id
    return false if organization_id.blank?

    sql = ActiveRecord::Base.sanitize_sql_array([
      "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)", KEY, Integer(organization_id)
    ])
    ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
  end
end
