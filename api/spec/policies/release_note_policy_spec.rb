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

    it "fails closed without crashing when a note stores an unknown module, capability, or switch key" do
      bad_module_note = create(:release_note, :published, organization: organization)
      bad_module_note.update_columns(platform_module_key: "retired.module")

      bad_cap_note = create(:release_note, :published, organization: organization)
      bad_cap_note.update_columns(required_capability: "retired_capability")

      bad_switch_note = create(:release_note, :published, organization: organization)
      bad_switch_note.update_columns(module_switch_key: "retired.switch")

      bad_emp_feature_note = create(:release_note, :published, organization: organization)
      bad_emp_feature_note.update_columns(module_switch_key: "employee_portal.features.retired_feature")

      valid_note = create(:release_note, :published, organization: organization)

      policy = described_class.new(admin, company: company_a)
      expect(policy.visible?(bad_module_note)).to be(false)
      expect(policy.visible?(bad_cap_note)).to be(false)
      expect(policy.visible?(bad_switch_note)).to be(false)
      expect(policy.visible?(bad_emp_feature_note)).to be(false)
      expect(policy.visibility.visible_notes.map(&:id)).to eq([ valid_note.id ])
    end

    it "hides future-dated published notes until published_at passes" do
      future_note = create(:release_note, :published, organization: organization, published_at: 5.minutes.from_now)

      policy = described_class.new(admin, company: company_a)
      expect(policy.visible?(future_note)).to be(false)
      expect(policy.visibility.visible_notes).not_to include(future_note)
    end

    it "scopes super admins to organization.companies rather than calling accessible_company_ids across all orgs" do
      other_org = create(:organization)
      other_company = create(:company, organization: other_org)
      super_admin = create(:user, organization: organization, company: company_a, role: "super_admin")
      ModuleSwitch.turn_on!(other_company, "hr.checklists", actor: super_admin, expected_id: nil)

      note = create(:release_note, :published, organization: organization, module_switch_key: "hr.checklists")

      expect(super_admin).not_to receive(:accessible_company_ids)
      expect(described_class.new(super_admin, company: company_a).visible?(note)).to be(false)

      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: super_admin, expected_id: nil)
      expect(described_class.new(super_admin, company: company_a).visible?(note)).to be(true)
    end

    it "batches feature and switch checks in bounded queries regardless of company count" do
      extra_companies = 10.times.map { |i| create(:company, organization: organization, name: "Client #{i}") }
      target_company = extra_companies.last

      target_company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_portals",
        hours_source: "manual",
        client_portal_enabled: true,
        employee_portal_enabled: true,
        options: {
          subdomain_enabled: true,
          employee_portal: { features: { stubs: true } }
        }
      )
      activate_employee_app!(
        target_company,
        [ EmployeeAppSwitch::MASTER, EmployeeAppSwitch::SUBDOMAIN, "employee_portal.features.stubs" ],
        actor: admin
      )
      ModuleSwitch.turn_on!(target_company, "hr.checklists", actor: admin, expected_id: nil)

      portal_note = create(:release_note, :published, organization: organization, module_switch_key: "client_portal_enabled")
      emp_note = create(:release_note, :published, organization: organization, module_switch_key: "employee_portal_enabled")
      subdomain_note = create(:release_note, :published, organization: organization, module_switch_key: "subdomain_enabled")
      stubs_note = create(:release_note, :published, organization: organization, module_switch_key: "employee_portal.features.stubs")
      switch_note = create(:release_note, :published, :major, organization: organization, module_switch_key: "hr.checklists")
      entitlement_note = create(:release_note, :published, organization: organization, platform_module_key: "company.timekeeping")

      ReleaseNoteRead.mark_read!(organization_id: organization.id, user: admin, release_note_ids: [ portal_note.id ])

      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:cached] || payload[:name].in?(%w[SCHEMA TRANSACTION])
        next if payload[:sql].start_with?("BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE")

        queries << payload[:sql]
      end

      visibility = described_class.new(admin, company: company_a).visibility
      visible_ids = nil
      unread_total = nil
      banner_note = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        visible_ids = visibility.visible_notes.map(&:id)
        unread_total = visibility.unread_count
        banner_note = visibility.major_banner_note
      end

      expect(visible_ids).to include(portal_note.id, emp_note.id, subdomain_note.id, stubs_note.id, switch_note.id, entitlement_note.id)
      expect(unread_total).to eq(5)
      expect(banner_note&.id).to eq(switch_note.id)
      # Across 12 companies and 6 gated notes, visibility + single receipt query for
      # unread_count and major_banner_note must stay strictly bounded.
      receipt_queries = queries.select { |sql| sql.include?("release_note_reads") }
      expect(receipt_queries.size).to eq(1)
      expect(queries.size).to be <= 16
    end

    it "keeps an older note unread when its switch is enabled later or when a client switches companies" do
      older_gated_staff = create(:release_note, :published, organization: organization,
        module_switch_key: "hr.checklists", published_at: 3.days.ago)
      newer_staff = create(:release_note, :published, organization: organization, published_at: 1.day.ago)

      # Admin reads the newer note while older_gated_staff is still gated off.
      staff_vis_before = described_class.new(admin, company: company_a).visibility
      expect(staff_vis_before.visible_regular_notes.map(&:id)).to eq([ newer_staff.id ])
      staff_vis_before.mark_read!(note_ids: [ newer_staff.id ])
      expect(staff_vis_before.unread_count).to eq(0)

      # Turning on the switch makes older_gated_staff visible and unread.
      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      staff_vis_after = described_class.new(admin, company: company_a).visibility
      expect(staff_vis_after.unread_count).to eq(1)
      expect(staff_vis_after.note_unread?(older_gated_staff)).to be(true)
      expect(staff_vis_after.note_unread?(newer_staff)).to be(false)

      # Multi-company client reads a newer note in company_a, then switches to company_b with an older gated note.
      create(:company_assignment, user: client_a, company: company_b)
      client_a.reload
      ModuleSwitch.turn_on!(company_b, "hr.checklists.client_view", actor: admin, expected_id: nil,
        checks: { "staff_script" => "Passed walkthrough" })

      older_company_b_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        module_switch_key: "hr.checklists.client_view", published_at: 4.days.ago)
      newer_client_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        published_at: 1.day.ago)

      client_vis_a = described_class.new(client_a, company: company_a).visibility
      client_vis_a.mark_read!(note_ids: client_vis_a.visible_regular_notes.map(&:id))
      expect(client_vis_a.unread_count).to eq(0)

      client_vis_b = described_class.new(client_a, company: company_b).visibility
      expect(client_vis_b.unread_count).to eq(1)
      expect(client_vis_b.note_unread?(older_company_b_note)).to be(true)
      expect(client_vis_b.note_unread?(newer_client_note)).to be(false)
    end
  end

  describe "#can_manage? and #can_approve?" do
    let!(:super_admin) { create(:user, organization: organization, company: company_a, role: "super_admin") }
    let!(:org_admin) { create(:user, organization: organization, company: company_a, role: "org_admin") }
    let!(:manager) { create(:user, organization: organization, company: company_a, role: "manager") }
    let!(:other_org) { create(:organization) }

    it "allows super_admin and org_admin to manage release notes for their organization, and refuses other roles" do
      expect(described_class.new(super_admin, organization: organization).can_manage?).to be(true)
      expect(described_class.new(super_admin, organization: other_org).can_manage?).to be(true)
      expect(described_class.new(org_admin, organization: organization).can_manage?).to be(true)
      expect(described_class.new(org_admin, organization: other_org).can_manage?).to be(false)

      [ admin, manager, accountant, client_a, employee_user, tax_only_user, supervisor_user ].each do |actor|
        expect(described_class.new(actor, organization: organization).can_manage?).to be(false)
      end
    end

    it "allows only super_admin to approve client_portal release notes" do
      client_note = create(:release_note, :client_portal, organization: organization, status: "draft")
      staff_note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")

      expect(described_class.new(super_admin, organization: organization).can_approve?).to be(true)
      expect(described_class.new(super_admin, organization: organization).can_approve?(client_note)).to be(true)
      expect(described_class.new(super_admin, organization: organization).can_approve?(staff_note)).to be(false)
      expect(described_class.new(super_admin, organization: other_org).can_approve?(client_note)).to be(false)

      [ org_admin, admin, manager, accountant, client_a ].each do |actor|
        expect(described_class.new(actor, organization: organization).can_approve?).to be(false)
        expect(described_class.new(actor, organization: organization).can_approve?(client_note)).to be(false)
      end
    end
  end
end
