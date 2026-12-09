# frozen_string_literal: true

require "rails_helper"

# p1.11: the closed list of organization-defaultable settings.
RSpec.describe PlatformConfigCatalog do
  it "allowlists exactly seven options with owning module, pay-calculation sensitivity, validation and help text" do
    options = described_class::ORG_DEFAULTABLE_KEYS
    expect(options.map(&:key)).to eq(%w[
      tips.default overtime.mode+workweek.alignment payday.non_business_day_rule payday.calendar withholding.supplemental_method
      client_portal.sensitive_documents_visible employee_portal.former_access_years
    ])
    expect(options.map { |option| [ option.key, option.owning_module, option.pay_calc ] }).to eq([
      [ "tips.default", "core.payroll", true ],
      [ "overtime.mode+workweek.alignment", "core.payroll", true ],
      [ "payday.non_business_day_rule", "core.payroll", false ],
      [ "payday.calendar", "core.payroll", false ],
      [ "withholding.supplemental_method", "core.payroll", true ],
      [ "client_portal.sensitive_documents_visible", "company.portals_and_hr", false ],
      [ "employee_portal.former_access_years", "company.portals_and_hr", false ]
    ])
    expect(options.find(&:coupled?).keys).to eq(%w[overtime.mode workweek.alignment])
    options.each do |option|
      expect(option.validation).to be_present
      expect(option.help_text).to be_present
      expect(PlatformModuleCatalog::MODULES).to have_key(option.owning_module)
      option.keys.each { |key| expect(OperatingProfileCatalog.find(key)).to be_present.and(have_attributes(storage: :option)) }
    end
    expect(described_class::SETTING_KEYS).to eq(%w[
      tips.default overtime.mode workweek.alignment payday.non_business_day_rule payday.calendar withholding.supplemental_method
      client_portal.sensitive_documents_visible employee_portal.former_access_years
    ])
    expect(described_class::PAY_CALC_KEYS).to eq(%w[tips.default overtime.mode workweek.alignment withholding.supplemental_method])
  end

  it "never allowlists required columns, Employee app switches, locked-off keys, uploaders, lifecycle mode, or dead options" do
    forbidden = OperatingProfileCatalog.column_ids + EmployeeAppSwitch::KEYS + CompanyFeatures::LOCKED_OFF +
      %w[year_end.kind_of_employer client_portal.employee_lifecycle_mode client_portal.uploaders]
    expect(OperatingProfileCatalog.column_ids).to include(
      "offering", "hours_source", "intake_adapter", "client_portal_enabled", "employee_portal_enabled", "intake_rules_format"
    )
    expect(described_class::SETTING_KEYS & forbidden).to be_empty

    (forbidden + %w[unknown.key]).uniq.each do |key|
      value = OperatingProfileCatalog.find(key)&.default
      expect(described_class.validation_errors(key => value)).to include("#{key} can't be a firm default."), key
    end
  end

  it "keeps employee_portal.former_access_years out of the milestone lock while its portal flag stays locked" do
    expect(OperatingProfileCatalog.locked_keys).not_to include("employee_portal.former_access_years")
    expect(OperatingProfileCatalog.locked_keys).to include("employee_portal_enabled")
    expect(OperatingProfileCatalog.locked_milestone_for(OperatingProfileCatalog.fetch("employee_portal.former_access_years"))).to be_nil
  end

  it "validates values, the coupled pair together, and 29 CFR 778.104" do
    expect(described_class.validation_errors("tips.default" => "already_paid_out")).to be_empty
    expect(described_class.validation_errors("employee_portal.former_access_years" => 5)).to be_empty
    expect(described_class.validation_errors("client_portal.sensitive_documents_visible" => "yes")).to be_present
    expect(described_class.validation_errors("overtime.mode" => "weekly_split")).to include(/together/)
    expect(described_class.validation_errors("overtime.mode" => "source_reports", "workweek.alignment" => "warn_if_offset")).to be_empty
    OperatingProfileCatalog::OVERTIME_MODES.excluding("source_reports").each do |mode|
      expect(described_class.validation_errors("overtime.mode" => mode, "workweek.alignment" => "warn_if_offset"))
        .to eq([ described_class::PAIR_ERROR ]), mode
    end
    expect(described_class.validation_errors([ "tips.default" ])).to be_present
  end

  it "defines no plan defaults and publishes the catalog without prices" do
    expect(described_class::PLAN_DEFAULTS.keys).to eq(PlatformPlanCatalog::PLAN_KEYS)
    expect(described_class::PLAN_DEFAULTS.values).to all(be_empty)
    json = described_class.as_json_catalog
    expect(json.fetch(:provenance_labels)).to eq([
      "Platform default", "Workbook default", "Adapter/Legacy settings", "Plan default", "Firm default", "Client override", "Pinned to client"
    ])
    expect(json.to_json).not_to match(/price|\$\d/i)
  end
end
