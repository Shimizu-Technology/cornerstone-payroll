# frozen_string_literal: true

require "rails_helper"

# p1.06: demo setup never bypasses entitlements. Inside an enforced
# organization Create and Seed assign the demo plan before anything turns on;
# EnableFeatures respects whatever plan a demo company holds and reports a
# refused switch instead of aborting.
RSpec.describe DemoCompany::Entitlements do
  let(:organization) { create(:organization, client_limit: 2) }
  let!(:live) { create(:company, organization: organization, name: "Live Client") }
  let!(:admin) { create(:user, company: live, organization: organization, role: "admin") }
  let(:owner) { create(:user, company: live, organization: organization, role: "super_admin") }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: owner, reason: "Assign the spec plan") }

  def enforce_organization!
    assigner.assign_organization!(organization: organization, enforcement_mode: "enforced")
  end

  def create_demo(fixture_key: "demo-diner")
    DemoCompany::Create.new(organization: organization, actor: admin, name: "Demo Diner", fixture_key: fixture_key).call
  end

  def view(company) = PlatformEntitlements.for_company(company.reload)

  describe "DemoCompany::Create" do
    it "assigns the demo plan inside an enforced organization" do
      enforce_organization!
      company = create_demo
      expect(view(company)).to have_attributes(plan_key: "workforce_suite", enforcement_mode: "enforced", payer_type: "firm")
      expect(view(company).permits_switch?("client_portal_enabled")).to be(true)
      expect(AuditLog.where(action: "company_entitlements#assigned", company_id: company.id).sole.metadata)
        .to include("reason" => described_class::REASON)
    end

    it "leaves a demo company in an advisory organization unassigned" do
      company = create_demo
      expect(view(company)).to be_legacy
      expect(CompanyEntitlement.where(company_id: company.id)).to be_empty
    end
  end

  describe ".ensure!" do
    it "keeps a plan that already covers the demo and upgrades one that doesn't, carrying add-ons over" do
      enforce_organization!
      company = create_demo
      expect { described_class.ensure!(company, actor: admin) }.not_to change(CompanyEntitlement, :count)

      assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: %w[company.register_import])
      described_class.ensure!(company, actor: admin)
      expect(view(company)).to have_attributes(plan_key: "workforce_suite", addon_module_keys: %w[company.register_import])
    end

    it "takes Organization FOR SHARE then Company FOR UPDATE before reading the plan it carries over" do
      enforce_organization!
      company = create_demo
      assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: %w[company.register_import])
      expect(OrganizationLock).to receive(:acquire!).with(organization.id, mode: "FOR SHARE").ordered.and_call_original
      expect(Company).to receive(:lock).with("FOR UPDATE").ordered.and_call_original
      expect(PlatformEntitlements).to receive(:for_organization).at_least(:once).ordered.and_call_original
      allow(OrganizationLock).to receive(:acquire!).and_call_original
      allow(Company).to receive(:lock).and_call_original

      described_class.ensure!(company, actor: admin)
      expect(view(company)).to have_attributes(plan_key: "workforce_suite", addon_module_keys: %w[company.register_import])
    end
  end

  describe "DemoCompany::Seed" do
    before do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      allow(Resend::Emails).to receive(:send).and_raise("The seed must not send email")
      # Payroll history isn't what this checks.
      allow_any_instance_of(DemoCompany::Seed).to receive(:seed_quickbooks_history!)
      allow_any_instance_of(DemoCompany::Seed).to receive(:seed_native_payroll!)
    end

    it "assigns the demo plan to every seeded employer before its profile is set up" do
      enforce_organization!
      planned_before_profile = []
      original = DemoCompany::Seed.instance_method(:apply_company_profile!)
      allow_any_instance_of(DemoCompany::Seed).to receive(:apply_company_profile!) do |seed, company|
        planned_before_profile << PlatformEntitlements.for_company(company).plan_key
        original.bind_call(seed, company)
      end

      companies = DemoCompany::Seed.new(organization: organization, actor: admin).call.companies
      expect(companies.size).to eq(2)
      expect(companies.map { |company| view(company).plan_key }).to all(eq("workforce_suite"))
      expect(planned_before_profile).to eq(%w[workforce_suite workforce_suite])
    end

    it "assigns a plan to an existing employer seeded before enforcement" do
      existing = create_demo(fixture_key: DemoCompany::Roster::KITCHEN)
      expect(view(existing)).to be_legacy
      enforce_organization!

      DemoCompany::Seed.new(organization: organization, actor: admin).call
      expect(view(existing).plan_key).to eq("workforce_suite")
    end

    it "leaves an advisory organization's employers unassigned" do
      DemoCompany::Seed.new(organization: organization, actor: admin).call
      expect(CompanyEntitlement.count).to eq(0)
    end
  end

  describe "DemoCompany::EnableFeatures" do
    let(:org_admin) { create(:user, company: live, organization: organization, role: "org_admin") }
    let(:demo) do
      create(:company, organization: organization, name: "Minimal Demo Co", payroll_environment: "live", demo: true,
        pay_frequency: "biweekly", test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "minimal-demo" })
    end

    before do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      allow(Resend::Emails).to receive(:send).and_raise("Demo setup must never send outbound email")
    end

    it "reports switches its enforced plan refuses and carries on" do
      enforce_organization!
      assigner.assign_company!(company: demo, plan_key: "base", enforcement_mode: "enforced")

      result = nil
      expect { result = DemoCompany::EnableFeatures.new(company: demo, actor: org_admin).call }.not_to raise_error
      expect(result.switches_enabled).not_to include("hr.checklists", ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
      expect(result.switches_left_off.fetch("hr.checklists")).to start_with("module_not_entitled (company.portals_and_hr)")
      expect(result.switches_left_off.fetch(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)).to start_with("module_not_entitled (org.firm_ops)")
      expect(result.notes.join("\n")).to include("Skipped enabling hr.checklists", "module_not_entitled")
      expect(CompanyModuleSwitch.where(company: demo).open.pluck(:key)).to all(start_with("payroll."))
    end
  end
end
