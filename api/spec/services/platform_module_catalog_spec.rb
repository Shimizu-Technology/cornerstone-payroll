# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlatformModuleCatalog do
  let(:switches) { described_class::SWITCHES }

  def registered(registry)
    switches.select { |_key, definition| definition[:registry] == registry && !definition[:forthcoming] }.keys
  end

  it "defines the six company modules and three organization modules" do
    expect(described_class::COMPANY_MODULE_KEYS).to eq(%w[
      core.payroll company.portals_and_hr company.timekeeping company.register_import company.certified_payroll company.website
    ])
    expect(described_class::ORGANIZATION_MODULE_KEYS).to eq(%w[org.firm_ops org.tax_practice org.website])
  end

  it "maps every registered ModuleSwitch key to exactly one known owning module" do
    catalog_keys = described_class.switch_keys_for(:module_switch)
    expect(ModuleSwitch::KEYS - catalog_keys).to be_empty
    expect(registered(:module_switch) - ModuleSwitch::KEYS).to be_empty
  end

  it "maps every registered EmployeeAppSwitch key to Portals & HR" do
    expect(registered(:employee_app_switch)).to match_array(EmployeeAppSwitch::KEYS)
    expect(EmployeeAppSwitch::KEYS.map { |key| described_class.owning_module(key) }.uniq).to eq(%w[company.portals_and_hr])
  end

  it "maps every registered OrganizationModuleSwitch key 1:1 to its owning module" do
    catalog_keys = described_class.switch_keys_for(:organization_module_switch)
    expect(OrganizationModuleSwitch::KEYS - catalog_keys).to be_empty
    expect(registered(:organization_module_switch)).to match_array(OrganizationModuleSwitch::KEYS)
    expect(described_class.owning_module("org.firm_ops.enabled")).to eq("org.firm_ops")
    expect(described_class.owning_module("org.tax_staff_shared_login")).to eq("org.tax_practice")
  end

  it "maps all M4.5 switches as active in the registry with no forthcoming company module switches" do
    forthcoming = switches.select { |_key, definition| definition[:forthcoming] && definition[:registry] == :module_switch }.keys
    expect(forthcoming).to be_empty
  end

  it "registers payroll.firm_ops as a Firm Operations module switch" do
    expect(switches.fetch("payroll.firm_ops")).to include(owning_module: "org.firm_ops", registry: :module_switch, forthcoming: false)
    expect(ModuleSwitch::KEYS).to include("payroll.firm_ops")
    expect(described_class.enforcement_scope_for_switch("payroll.firm_ops")).to eq(:organization)
  end

  it "registers payroll.register_import under Register Import, also entitled by Firm Operations" do
    expect(switches.fetch("payroll.register_import")).to include(
      owning_module: "company.register_import", also_entitled_by: %w[org.firm_ops], registry: :module_switch, forthcoming: false
    )
    expect(ModuleSwitch::KEYS).to include(ModuleSwitch::REGISTER_IMPORT_KEY)
    expect(described_class.enforcement_scope_for_switch("payroll.register_import")).to eq(:company)
  end

  it "gives every switch one known owning module, known also_entitled_by modules, and a known registry" do
    switches.each do |key, definition|
      expect(described_class::MODULES).to have_key(definition.fetch(:owning_module)), key
      expect(definition.fetch(:owning_module)).to be_a(String)
      expect(definition.fetch(:also_entitled_by) - described_class::MODULES.keys).to be_empty
      expect(definition.fetch(:also_entitled_by)).not_to include(definition.fetch(:owning_module))
      expect(described_class::REGISTRIES).to include(definition.fetch(:registry))
    end
    expect(switches.keys.uniq.size).to eq(switches.size)
  end

  it "keeps organization switches on organization modules and company registries on company scope or a declared firm module" do
    described_class.switch_keys_for(:organization_module_switch).each do |key|
      expect(described_class.enforcement_scope_for_switch(key)).to eq(:organization)
    end
    expect(described_class.enforcement_scope_for_switch("payroll.filing_corrections_and_notices")).to eq(:organization)
    expect(described_class.enforcement_scope_for_switch("hr.checklists")).to eq(:company)
    expect(described_class.enforcement_scope_for_switch("timekeeping.phone_clock")).to eq(:company)
  end

  it "implies the organization website while Firm Operations or Tax Practice is entitled" do
    expect(described_class.with_implied(%w[org.firm_ops])).to eq(%w[org.firm_ops org.website])
    expect(described_class.with_implied(%w[org.tax_practice])).to eq(%w[org.tax_practice org.website])
    expect(described_class.with_implied(%w[org.firm_ops org.tax_practice])).to eq(%w[org.firm_ops org.tax_practice org.website])
    expect(described_class.with_implied([])).to eq([])
    expect(described_class.implied_by("org.website", %w[org.tax_practice])).to eq(%w[org.tax_practice])
  end

  it "makes Timekeeping require Portals & HR and keeps Core Payroll always entitled" do
    expect(described_class.module_definition("company.timekeeping")[:requires]).to eq(%w[company.portals_and_hr])
    expect(described_class.module_definition("core.payroll")[:always_entitled]).to be(true)
  end
end

RSpec.describe PlatformPlanCatalog do
  it "defines the three employer tiers as cumulative module presets" do
    expect(described_class::PLANS.transform_values { |plan| plan[:module_keys] }).to eq(
      "base" => %w[core.payroll],
      "portals_hr" => %w[core.payroll company.portals_and_hr],
      "workforce_suite" => %w[core.payroll company.portals_and_hr company.timekeeping]
    )
    described_class::PLANS.each_value do |plan|
      expect(PlatformModuleCatalog::COMPANY_MODULE_KEYS).to include(*plan[:module_keys])
    end
  end

  it "keeps add-ons in the catalog at their own scope" do
    expect(described_class::COMPANY_ADDON_KEYS.map { |key| PlatformModuleCatalog.scope_of(key) }.uniq).to eq([ :company ])
    expect(described_class::ORGANIZATION_ADDON_KEYS.map { |key| PlatformModuleCatalog.scope_of(key) }.uniq).to eq([ :organization ])
  end

  it "stays independent of the legacy operating profile offering" do
    source = Rails.root.join("app/services/platform_plan_catalog.rb").read
    expect(source).not_to include("OFFERING")
    expect(source).not_to include("offering_presets")
  end

  it "carries no pricing in the catalogs or their API payload" do
    payload = { modules: PlatformModuleCatalog.as_json_catalog, plans: described_class.as_json_catalog }
    keys = []
    walk = lambda do |value|
      case value
      when Hash then value.each { |key, child| keys << key.to_s; walk.call(child) }
      when Array then value.each { |child| walk.call(child) }
      end
    end
    walk.call(payload)
    expect(keys.grep(/price|amount|cost|fee|rate|monthly|annual|currency/i)).to be_empty
    expect(payload.to_json).not_to match(/\$\s*\d/)

    %w[app/services/platform_module_catalog.rb app/services/platform_plan_catalog.rb].each do |path|
      expect(Rails.root.join(path).read).not_to match(/\$\s*\d|(price|amount|cost|fee)\w*:|per month|per seat/i), path
    end
  end
end
