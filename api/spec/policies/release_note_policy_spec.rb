# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReleaseNotePolicy, type: :policy do
  let!(:organization) { create(:organization) }
  let!(:company_a) { create(:company, organization: organization, name: "Alpha Co") }
  let!(:company_b) { create(:company, organization: organization, name: "Beta Co") }
  let!(:admin) { create(:user, organization: organization, company: company_a, role: "admin") }
  let!(:accountant) { create(:user, organization: organization, company: company_a, role: "accountant") }
  let!(:client_a) { create(:user, :with_client_assignment, organization: organization, company: company_a, role: "client") }
  let!(:employee_user) { create(:user, organization: organization, company: company_a, role: "portal_employee") }
  let!(:tax_only_user) { create(:user, organization: organization, company: company_a, role: "tax_only") }
  let!(:supervisor_user) { create(:user, organization: organization, company: company_a, role: "time_supervisor") }

  describe ".audience_for" do
    it "maps staff to firm_staff, clients to client_portal, and excludes out-of-scope roles" do
      expect(described_class.audience_for(admin)).to eq("firm_staff")
      expect(described_class.audience_for(accountant)).to eq("firm_staff")
      expect(described_class.audience_for(client_a)).to eq("client_portal")
      expect(described_class.audience_for(employee_user)).to be_nil
      expect(described_class.audience_for(tax_only_user)).to be_nil
      expect(described_class.audience_for(supervisor_user)).to be_nil
    end
  end

  describe "#visible?" do
    it "shows published firm_staff notes only to firm staff and never drafts or approved-only notes" do
      draft = create(:release_note, organization: organization, status: "draft")
      approved = create(:release_note, :approved, organization: organization, approver: admin)
      published = create(:release_note, :published, organization: organization)

      staff_policy = described_class.new(admin, company: company_a)
      client_policy = described_class.new(client_a, company: company_a)

      expect(staff_policy.visible?(draft)).to be(false)
      expect(staff_policy.visible?(approved)).to be(false)
      expect(staff_policy.visible?(published)).to be(true)
      expect(client_policy.visible?(published)).to be(false)
    end

    it "shows module-switch gated notes to staff when enabled on at least one accessible company" do
      note = create(:release_note, :published, organization: organization, module_switch_key: "hr.checklists")

      # Off everywhere initially
      expect(described_class.new(admin, company: company_a).visible?(note)).to be(false)

      # Turn on only for company_b; admin can access both company_a and company_b
      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      expect(described_class.new(admin, company: company_a).visible?(note)).to be(true)

      # Accountant only assigned to company_a cannot see it
      create(:company_assignment, user: accountant, company: company_a)
      accountant.update!(explicit_company_assignments: true)
      expect(described_class.new(accountant.reload, company: company_a).visible?(note)).to be(false)

      # Once accountant is also assigned to company_b, they can see it
      create(:company_assignment, user: accountant, company: company_b)
      expect(described_class.new(accountant.reload, company: company_a).visible?(note)).to be(true)
    end

    it "shows module-switch gated client notes strictly when enabled on the client's active company" do
      note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        module_switch_key: "hr.checklists.client_view")

      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      ModuleSwitch.turn_on!(company_b, "hr.checklists.client_view", actor: admin, expected_id: nil,
        checks: { "staff_script" => "Passed walkthrough" })

      # Client in company_a cannot see company_b's gated note
      expect(described_class.new(client_a, company: company_a).visible?(note)).to be(false)

      # Even if client_a is also assigned to company_b, viewing company_a context hides it while viewing company_b shows it
      create(:company_assignment, user: client_a, company: company_b)
      client_a.reload
      expect(described_class.new(client_a, company: company_a).visible?(note)).to be(false)
      expect(described_class.new(client_a, company: company_b).visible?(note)).to be(true)
    end

    it "enforces platform_module_key entitlements when enforced" do
      note = create(:release_note, :published, organization: organization, platform_module_key: "company.timekeeping")

      CompanyEntitlement.create!(company: company_a, organization: organization, plan_key: "base", payer_type: "firm",
        enforcement_mode: "enforced", version: 1, effective_on: Date.new(2026, 1, 1), reason: "Spec setup")
      CompanyEntitlement.create!(company: company_b, organization: organization, plan_key: "base", payer_type: "firm",
        enforcement_mode: "enforced", version: 1, effective_on: Date.new(2026, 1, 1), reason: "Spec setup")

      expect(described_class.new(admin, company: company_a).visible?(note)).to be(false)

      CompanyEntitlement.where(company: company_b).update_all(plan_key: "workforce_suite")
      expect(described_class.new(admin, company: company_a).visible?(note)).to be(true)
    end

    it "enforces organization module switches and organization entitlements" do
      org_switch_note = create(:release_note, :published, organization: organization, module_switch_key: "org.firm_ops.enabled")
      org_entitlement_note = create(:release_note, :published, organization: organization, platform_module_key: "org.tax_practice")

      OrganizationEntitlement.create!(organization: organization, enabled_module_keys: %w[org.firm_ops],
        enforcement_mode: "enforced", version: 1, effective_on: Date.new(2026, 1, 1), reason: "Spec setup")

      expect(described_class.new(admin, company: company_a).visible?(org_switch_note)).to be(false)
      expect(described_class.new(admin, company: company_a).visible?(org_entitlement_note)).to be(false)

      OrganizationModuleSwitch.create!(organization: organization, key: "org.firm_ops.enabled", turned_on_at: Time.current)
      expect(described_class.new(admin, company: company_a).visible?(org_switch_note)).to be(true)
    end

    it "enforces required_capability including delegated accountant client_management" do
      admin_note = create(:release_note, :published, organization: organization, required_capability: "manage_organization")
      config_note = create(:release_note, :published, organization: organization, required_capability: "manage_client_configuration")

      expect(described_class.new(admin, company: company_a).visible?(admin_note)).to be(true)
      expect(described_class.new(accountant, company: company_a).visible?(admin_note)).to be(false)
      expect(described_class.new(accountant, company: company_a).visible?(config_note)).to be(false)

      create(:company_assignment, user: accountant, company: company_a, client_management: true, granted_by: admin)
      expect(described_class.new(accountant.reload, company: company_a).visible?(config_note)).to be(true)
    end
  end
end
