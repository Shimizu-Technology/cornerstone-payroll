# frozen_string_literal: true

# The authoritative list of platform modules (what a company or an
# organization may be entitled to) and the one module that owns each
# operational switch. Entitlement answers "is this tenant allowed to use the
# module"; the switch registries still answer "has it passed its readiness
# checks and been turned on". Commercial terms never live here: no prices.
module PlatformModuleCatalog
  VERSION = 1

  SCOPES = %i[company organization].freeze

  MODULES = {
    "core.payroll" => {
      scope: :company, label: "Core Payroll", kind: :base, always_entitled: true,
      description: "Payroll engine, Guam and federal taxes, checks and stubs, standard quarterly and year-end filings, manual and workbook intake, and remittances."
    },
    "company.portals_and_hr" => {
      scope: :company, label: "Portals & HR", kind: :tier,
      description: "Client Portal, Employee App, and HR and onboarding tools."
    },
    "company.timekeeping" => {
      scope: :company, label: "Timekeeping", kind: :tier, requires: %w[company.portals_and_hr],
      description: "Phone clock, kiosk, schedules, leave, and shift review."
    },
    "company.register_import" => {
      scope: :company, label: "Register Import", kind: :addon,
      description: "Import payroll registers from another provider."
    },
    "company.certified_payroll" => {
      scope: :company, label: "Certified Payroll", kind: :addon,
      description: "Prevailing-wage projects, wage determinations, weekly certified payroll reports (WH-347), and Guam government contract rules."
    },
    "company.website" => {
      scope: :company, label: "Website", kind: :addon,
      description: "A client employer's own website."
    },
    "org.firm_ops" => {
      scope: :organization, label: "Firm Operations", kind: :addon, implies: %w[org.website],
      surfaces: %w[InvoiceCenter FinanceBook FinanceApiToken Expense GeneralTransmittals ClientProfitability],
      description: "Firm operations, invoicing, finance books, expenses, general transmittals, and client profitability."
    },
    "org.tax_practice" => {
      scope: :organization, label: "Tax Practice", kind: :addon, implies: %w[org.website],
      description: "The firm's tax practice workspace, client portal, public intake, and Tax staff shared login."
    },
    "org.website" => {
      scope: :organization, label: "Website", kind: :addon,
      description: "The firm's own website. Included while Firm Operations or Tax Practice is entitled."
    }
  }.freeze

  COMPANY_MODULE_KEYS = MODULES.select { |_key, definition| definition[:scope] == :company }.keys.freeze
  ORGANIZATION_MODULE_KEYS = MODULES.select { |_key, definition| definition[:scope] == :organization }.keys.freeze

  HR_SWITCH_KEYS = %w[
    hr.checklists hr.checklists.client_view hr.i9_dates hr.new_hire_report hr.policies hr.credentials
    hr.final_pay_proof hr.w4_summary hr.w4_digital hr.w4_assisted_signing hr.w9_digital
    hr.signed_form_uploads hr.pto_handoff hr.form_requests
  ].freeze

  EMPLOYEE_APP_SWITCH_KEYS = %w[
    employee_portal_enabled subdomain_enabled employee_portal.features.stubs employee_portal.features.tax_forms
    employee_portal.features.profile_requests employee_portal.features.delivery_consent employee_portal.features.w4_requests
  ].freeze

  # registry: which switch store holds the key. forthcoming: mapped before
  # its registry ships (M4.5 Phase 2 and the organization switches), so the
  # completeness spec doesn't require it in the registry yet.
  SWITCHES = {
    **HR_SWITCH_KEYS.index_with { { registry: :module_switch, owning_module: "company.portals_and_hr" } },
    "payroll.remittance_estimates" => { registry: :module_switch, owning_module: "core.payroll" },
    "payroll.remittance_recording" => { registry: :module_switch, owning_module: "core.payroll" },
    "payroll.remittance_tax_dates" => { registry: :module_switch, owning_module: "core.payroll" },
    "payroll.remittance_queue" => { registry: :module_switch, owning_module: "core.payroll" },
    "payroll.remittance_client_view" => { registry: :module_switch, owning_module: "company.portals_and_hr" },
    "payroll.filing_corrections_and_notices" => { registry: :module_switch, owning_module: "org.firm_ops" },
    "payroll.accounting_entries" => { registry: :module_switch, owning_module: "org.firm_ops" },
    "timekeeping.phone_clock" => { registry: :module_switch, owning_module: "company.timekeeping" },
    "payroll.firm_ops" => { registry: :module_switch, owning_module: "org.firm_ops" },
    "payroll.loan_deduction_schedules" => { registry: :module_switch, owning_module: "core.payroll" },
    "timekeeping.cutoff_controls" => { registry: :module_switch, owning_module: "company.timekeeping" },
    "timekeeping.clock_rules" => { registry: :module_switch, owning_module: "company.timekeeping" },
    "timekeeping.final_pay_rehearsal" => { registry: :module_switch, owning_module: "company.timekeeping" },
    "payroll.register_import" => {
      registry: :module_switch, owning_module: "company.register_import", also_entitled_by: %w[org.firm_ops]
    },
    "company.website.publishing" => { registry: :module_switch, owning_module: "company.website" },
    "payroll.certified_payroll" => { registry: :module_switch, owning_module: "company.certified_payroll" },
    "payroll.certified_payroll.portal_exports" => { registry: :module_switch, owning_module: "company.certified_payroll" },
    **EMPLOYEE_APP_SWITCH_KEYS.index_with { { registry: :employee_app_switch, owning_module: "company.portals_and_hr" } },
    "client_portal_enabled" => { registry: :operating_profile, owning_module: "company.portals_and_hr" },
    "org.firm_ops.enabled" => { registry: :organization_module_switch, owning_module: "org.firm_ops" },
    "org.tax_staff_shared_login" => { registry: :organization_module_switch, owning_module: "org.tax_practice" },
    "org.tax_practice.workspace" => { registry: :organization_module_switch, owning_module: "org.tax_practice" },
    "org.tax_practice.client_portal" => { registry: :organization_module_switch, owning_module: "org.tax_practice" },
    "org.tax_practice.public_intake" => { registry: :organization_module_switch, owning_module: "org.tax_practice" },
    "org.tax_practice.native_clock_master" => { registry: :organization_module_switch, owning_module: "org.tax_practice" },
    "org.website.publishing" => { registry: :organization_module_switch, owning_module: "org.website" }
  }.transform_values { |definition| { also_entitled_by: [], forthcoming: false }.merge(definition).freeze }.freeze

  REGISTRIES = %i[module_switch employee_app_switch operating_profile organization_module_switch].freeze

  class << self
    def module_definition(key)
      MODULES.fetch(key)
    end

    def switch_definition(key)
      SWITCHES.fetch(key)
    end

    def scope_of(module_key)
      MODULES.fetch(module_key).fetch(:scope)
    end

    def owning_module(switch_key)
      SWITCHES.fetch(switch_key).fetch(:owning_module)
    end

    # Switches owned by an organization module enforce on the organization's
    # mode; every other switch enforces on the company's mode.
    def enforcement_scope_for_switch(switch_key)
      scope_of(owning_module(switch_key))
    end

    def switch_keys_for(registry)
      SWITCHES.select { |_key, definition| definition[:registry] == registry }.keys
    end

    # Organization keys plus the modules they imply (org.website while
    # Firm Operations or Tax Practice is entitled).
    def with_implied(module_keys)
      keys = Array(module_keys).map(&:to_s)
      implied = keys.flat_map { |key| MODULES.dig(key, :implies) || [] }
      (keys | implied).sort_by { |key| MODULES.keys.index(key) || MODULES.size }
    end

    def implied_by(module_key, module_keys)
      Array(module_keys).map(&:to_s).select { |key| Array(MODULES.dig(key, :implies)).include?(module_key) }
    end

    def as_json_catalog
      {
        version: VERSION,
        modules: MODULES.map do |key, definition|
          {
            key: key, scope: definition[:scope].to_s, label: definition[:label], kind: definition[:kind].to_s,
            description: definition[:description], always_entitled: definition[:always_entitled] == true,
            placeholder: definition[:placeholder] == true, requires: definition[:requires] || [],
            implies: definition[:implies] || [], surfaces: definition[:surfaces] || [],
            switch_keys: SWITCHES.select { |_switch, switch| switch[:owning_module] == key }.keys
          }
        end,
        switches: SWITCHES.map do |key, definition|
          {
            key: key, registry: definition[:registry].to_s, owning_module: definition[:owning_module],
            also_entitled_by: definition[:also_entitled_by], forthcoming: definition[:forthcoming],
            enforcement_scope: enforcement_scope_for_switch(key).to_s
          }
        end
      }
    end
  end
end
