# frozen_string_literal: true

require "rails_helper"

# p4.05 (#997): org.tax_practice.native_clock_master, off everywhere until the
# p4.08 cutover.
RSpec.describe TaxPracticeNativeMaster do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:other) { create(:organization) }
  let(:admin) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:key) { OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY }

  it "is off by default and follows the open switch, in every scope that belongs to the organization" do
    expect(described_class.enabled?(organization)).to be(false)
    expect(described_class.enabled?(nil)).to be(false)

    native_clock_master_on!(organization)
    expect(described_class.enabled?(organization)).to be(true)
    expect(described_class.enabled?(organization.id)).to be(true)
    expect(described_class.enabled?(other)).to be(false)
    expect(TenantScope.with_company(company.id) { described_class.enabled?(organization) }).to be(true)
    expect(TenantScope.with_tax_staff(organization.id) { described_class.enabled?(organization) }).to be(true)
    expect(TenantScope.as_system(reason: "Spec") { described_class.enabled?(organization) }).to be(true)

    native_clock_master_off!(organization, actor: admin)
    expect(described_class.enabled?(organization)).to be(false)
  end

  it "is a Tax Practice switch that also needs the Tax Practice workspace on" do
    expect(OrganizationModuleSwitch::TAX_PRACTICE_KEYS).to include(key)
    expect(OrganizationModuleSwitchService.second_factor_required?(key)).to be(true)
    expect(PlatformModuleCatalog.owning_module(key)).to eq("org.tax_practice")
    allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)

    checks = ->(org) { OrganizationModuleSwitchService.evaluate_readiness(org, key).to_h { |check| [ check.key, check.status ] } }
    expect(checks.call(organization)).to include("tax_isolation_ready" => "passed", "tax_practice_counsel_clearance" => "failed",
                                                 "tax_practice_workspace_on" => "failed")

    TenantScope.as_system(reason: "Spec workspace switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
                                       turned_on_at: Time.current)
    end
    expect(checks.call(organization)).to include("tax_practice_workspace_on" => "passed")
    demo = create(:organization, demo: true)
    expect(checks.call(demo)).to include("tax_practice_counsel_clearance" => "passed")
  end

  it "stays out of the organization's switch list until it is on" do
    demo = create(:organization, demo: true)
    allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)
    listed = -> { OrganizationModuleSwitchService.status_for(demo)[:module_switches].pluck(:key) }

    expect(listed.call).to include(OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY)
    expect(listed.call).not_to include(key)
    native_clock_master_on!(demo)
    expect(listed.call).to include(key)
  end
end
