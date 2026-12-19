# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Close-out checklist admin APIs", type: :request do
  let(:organization) { create(:organization, name: "Checklist Firm") }
  let(:other_org) { create(:organization, name: "Other Firm") }
  let(:company) { create(:company, organization: organization, name: "Alpha Co") }
  let(:second_company) { create(:company, organization: organization, name: "Beta Co") }
  let(:other_company) { create(:company, organization: other_org) }

  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin) }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, name: "Olive Admin") }
  let(:admin) { create(:user, organization: organization, company: company, role: :admin) }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager) }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant, name: "Casey Accountant") }
  let(:tax_only) { create(:user, organization: organization, company: company, role: :tax_only) }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client) }
  let(:portal_employee) { create(:user, organization: organization, company: company, role: :portal_employee) }

  let(:template) do
    { "item_key" => "federal_deposit", "label" => "Federal deposit", "category" => "tax_remittance",
      "default_enabled" => true, "auto_check_signal" => "eftps_recorded", "proof_required" => true }
  end

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def expect_no_store
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
  end

  def contained_workspaces
    demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "checklist-demo" })
    practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    [ demo, practice ]
  end

  describe "organization checklist defaults" do
    let(:path) { "/api/v1/admin/organizations/#{organization.id}/checklist_defaults" }

    it "shows platform fallbacks, then saves core step defaults and templates with an insert-only audit row" do
      sign_in(org_admin)

      get path
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      body = response.parsed_body
      expect(body).to include("organization_id" => organization.id, "custom_item_templates" => [], "core_step_defaults" => {})
      expect(body["generation"]).to eq("firm_ops_permitted" => true, "firm_ops_switch_on" => false, "active" => false)
      expect(body["resolved_core_steps"].find { |row| row["step_key"] == "drop_tax_checks" })
        .to include("due_offset_days_from_payday" => 1, "source" => "platform")

      patch path, params: {
        core_step_defaults: { drop_tax_checks: { due_offset_days_from_payday: 2 } },
        custom_item_templates: [ template.except("auto_check_signal", "proof_required") ]
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      body = response.parsed_body
      expect(body["resolved_core_steps"].find { |row| row["step_key"] == "drop_tax_checks" })
        .to include("due_offset_days_from_payday" => 2, "proof_required" => true, "source" => "organization")
      expect(body["custom_item_templates"]).to eq([ template.merge("auto_check_signal" => "none", "proof_required" => false) ])
      expect(body["updated_by_name"]).to eq("Olive Admin")

      audit = AuditLog.find_by!(action: "organization_checklist_defaults#updated")
      expect(audit).to have_attributes(organization_id: organization.id, company_id: nil, user_id: org_admin.id, event_category: "configuration")
      expect(audit.metadata["before_values"]).to eq("core_step_defaults" => {}, "custom_item_templates" => [])

      # Replacing only the templates keeps the core step defaults.
      patch path, params: { custom_item_templates: [ template ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["core_step_defaults"]).to eq("drop_tax_checks" => { "due_offset_days_from_payday" => 2 })
      expect(AuditLog.where(action: "organization_checklist_defaults#updated").count).to eq(2)
    end

    it "rejects invalid input with 422" do
      sign_in(org_admin)

      patch path, params: { custom_item_templates: [ template.merge("item_key" => "company_bonus") ] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("kept for company items")

      patch path, params: { core_step_defaults: { prep_tax_checks: { due_offset_days_from_payday: 99 } } }, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      patch path, params: {}, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(OrganizationFulfillmentStepDefault.where(organization: organization)).to be_empty
    end

    it "allows super_admin and org_admin only" do
      [ admin, manager, accountant, tax_only, client_user, portal_employee ].each do |user|
        sign_in(user)
        get path
        expect(response).to have_http_status(:forbidden), "GET for #{user.role}"
        expect_no_store
        patch path, params: { custom_item_templates: [ template ] }, as: :json
        expect(response).to have_http_status(:forbidden), "PATCH for #{user.role}"
      end

      sign_in(super_admin)
      patch "/api/v1/admin/organizations/#{other_org.id}/checklist_defaults", params: { custom_item_templates: [ template ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(OrganizationFulfillmentStepDefault.find_by!(organization: other_org).updated_by_id).to eq(super_admin.id)
    end

    it "refuses other organizations, mismatched X-Organization-Id, invalid ids and View-As" do
      sign_in(org_admin)

      get "/api/v1/admin/organizations/#{other_org.id}/checklist_defaults"
      expect(response).to have_http_status(:forbidden)
      patch "/api/v1/admin/organizations/#{other_org.id}/checklist_defaults", params: { custom_item_templates: [ template ] }, as: :json
      expect(response).to have_http_status(:forbidden)
      patch path, params: { custom_item_templates: [ template ] }, headers: { "X-Organization-Id" => other_org.id.to_s }, as: :json
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/organizations/0/checklist_defaults"
      expect(response).to have_http_status(:not_found)

      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
      patch path, params: { custom_item_templates: [ template ] }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      expect(OrganizationFulfillmentStepDefault.count).to eq(0)
    end

    it "blocks changes while a demo company or practice copy is selected and keeps reads available" do
      sign_in(org_admin)

      contained_workspaces.each do |contained|
        headers = { "X-Company-Id" => contained.id.to_s }
        get path, headers: headers
        expect(response).to have_http_status(:ok), contained.name

        patch path, params: { custom_item_templates: [ template ] }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden), contained.name
        expect(response.parsed_body["code"]).to eq(Company::CONTAINED_COMPANY_RESTRICTED_CODE)
      end
      expect(OrganizationFulfillmentStepDefault.count).to eq(0)
    end
  end

  describe "company checklist items" do
    let(:path) { "/api/v1/admin/companies/#{company.id}/checklist_items" }
    let!(:defaults) do
      OrganizationFulfillmentStepDefault.create!(organization: organization, custom_item_templates: [
        template, template.merge("item_key" => "retirement_remittance", "label" => "Retirement remittance",
          "category" => "benefits_remittance", "default_enabled" => false, "auto_check_signal" => "none", "proof_required" => false)
      ])
    end
    let(:items) do
      [
        { item_key: "retirement_remittance", enabled: true, label: "401(k) remittance", due_offset_days_from_payday: 2,
          default_assignee_id: accountant.id },
        { item_key: "company_child_support", label: "Child support remittance", category: "garnishment_remittance", proof_required: true }
      ]
    end

    before do
      CompanyAssignment.create!(user: accountant, company: company)
    end

    it "merges firm templates with company overrides and company items by key" do
      sign_in(manager)

      get path
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      expect(response.parsed_body["items"].pluck("item_key", "source", "enabled"))
        .to eq([ [ "federal_deposit", "firm_default", true ], [ "retirement_remittance", "firm_default", false ] ])

      patch path, params: { items: items }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      body = response.parsed_body
      expect(body["items"].pluck("item_key", "source", "enabled")).to eq([
        [ "federal_deposit", "firm_default", true ], [ "retirement_remittance", "firm_override", true ],
        [ "company_child_support", "company_custom", true ]
      ])
      expect(body["items"].second).to include("label" => "401(k) remittance", "due_offset_days_from_payday" => 2,
        "default_assignee" => { "id" => accountant.id, "name" => "Casey Accountant" })
      audit = AuditLog.find_by!(action: "company_checklist_items#updated")
      expect(audit).to have_attributes(company_id: company.id, organization_id: organization.id, user_id: manager.id)

      # Leaving an override out returns that item to the firm template.
      patch path, params: { items: [ items.second ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["items"].pluck("item_key", "source")).to eq([
        %w[federal_deposit firm_default], %w[retirement_remittance firm_default], %w[company_child_support company_custom]
      ])

      # Omitting enabled on a firm_override inherits the firm template's default_enabled (false here).
      patch path, params: { items: [ { item_key: "retirement_remittance", label: "401(k) remittance" } ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      retirement = response.parsed_body["items"].find { |row| row["item_key"] == "retirement_remittance" }
      expect(retirement).to include("source" => "firm_override", "label" => "401(k) remittance", "enabled" => false)
    end

    it "refuses a save from a stale revision with 409 and writes nothing" do
      sign_in(manager)

      get path
      loaded = response.parsed_body.fetch("revision")
      expect(loaded).to match(/\A\h{64}\z/)
      get path
      expect(response.parsed_body.fetch("revision")).to eq(loaded)

      patch path, params: { items: items, expected_revision: loaded }, as: :json
      expect(response).to have_http_status(:ok), response.body
      saved = response.parsed_body.fetch("revision")
      expect(saved).not_to eq(loaded)
      get path
      expect(response.parsed_body.fetch("revision")).to eq(saved)
      overrides = CompanyChecklistItemOverride.where(company: company).order(:id).map(&:attributes)
      audits = AuditLog.where(action: "company_checklist_items#updated").count

      # A second editor still holding the first revision.
      patch path, params: { items: [ items.second ], expected_revision: loaded }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq(
        "code" => "stale_closeout_checklist_revision", "current_revision" => saved,
        "error" => "This client's closeout checklist was changed by someone else. Refresh to review the latest settings before saving."
      )
      expect(CompanyChecklistItemOverride.where(company: company).order(:id).map(&:attributes)).to eq(overrides)
      expect(AuditLog.where(action: "company_checklist_items#updated").count).to eq(audits)

      # A save that changes nothing keeps the revision.
      patch path, params: { items: items, expected_revision: saved }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("revision")).to eq(saved)

      # Blank, null, non-string and malformed revisions are refused; an older caller that sends none still saves.
      [ "", nil, 42, "not-a-revision", saved.upcase ].each do |value|
        patch path, params: { items: [ items.second ], expected_revision: value }, as: :json
        expect(response).to have_http_status(:unprocessable_content), value.inspect
        expect(response.parsed_body["error"]).to include("expected_revision")
      end
      expect(CompanyChecklistItemOverride.where(company: company).order(:id).map(&:attributes)).to eq(overrides)

      patch path, params: { items: [ items.second ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("revision")).not_to eq(saved)
    end

    it "refuses unknown firm keys, cross-organization assignees, out-of-range positions and malformed lists" do
      sign_in(admin)
      outsider = create(:user, organization: other_org, company: other_company, role: :admin)

      patch path, params: { items: [ { item_key: "state_deposit" } ] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("company_")

      patch path, params: { items: [ { item_key: "retirement_remittance", default_assignee_id: outsider.id } ] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("active staff member")

      patch path, params: { items: [ { item_key: "company_x", label: "X", category: "other", position: 2**31 } ] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      patch path, params: { items: [ { item_key: "company_x", label: "X", category: "other", owner: 1 } ] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      patch path, params: {}, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(CompanyChecklistItemOverride.count).to eq(0)
    end

    it "authorizes a delegated client-management accountant against the URL company, not the workspace header" do
      CompanyAssignment.create!(user: accountant, company: second_company, client_management: true, granted_by: org_admin)
      sign_in(accountant)

      patch "/api/v1/admin/companies/#{second_company.id}/checklist_items", params: { items: [ items.second ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(CompanyChecklistItemOverride.where(company: second_company).count).to eq(1)

      # No delegation on the home company, even with the delegated company in the header.
      patch path, params: { items: [ items.second ] }, as: :json
      expect(response).to have_http_status(:forbidden)
      patch path, params: { items: [ items.second ] }, headers: { "X-Company-Id" => second_company.id.to_s }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(CompanyChecklistItemOverride.where(company: company)).to be_empty
    end

    it "refuses roles without client configuration, other organizations' companies and View-As writes" do
      [ tax_only, client_user, portal_employee ].each do |user|
        sign_in(user)
        get path
        expect(response).to have_http_status(:forbidden), user.role
      end
      sign_in(accountant)
      patch path, params: { items: [ items.second ] }, as: :json
      expect(response).to have_http_status(:forbidden)

      sign_in(org_admin)
      get "/api/v1/admin/companies/#{other_company.id}/checklist_items"
      expect(response).to have_http_status(:not_found)
      expect_no_store

      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
      patch path, params: { items: [ items.second ] }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      expect(CompanyChecklistItemOverride.count).to eq(0)
    end

    it "stays usable for a demo company" do
      demo, = contained_workspaces
      sign_in(org_admin)

      patch "/api/v1/admin/companies/#{demo.id}/checklist_items", params: { items: [ items.second ] },
        headers: { "X-Company-Id" => demo.id.to_s }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(CompanyChecklistItemOverride.where(company: demo).pluck(:item_key)).to eq([ "company_child_support" ])
    end
  end

  describe "pay run custom checklist items" do
    let(:period) { create(:pay_period, :committed, company: company) }
    let(:headers) { { "X-Company-Id" => company.id.to_s } }
    let!(:eftps_item) do
      PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "federal_deposit", label: "Federal deposit",
        category: "tax_remittance", auto_check_signal: "eftps_recorded", proof_required: true, position: 0)
    end
    let!(:plain_item) do
      PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "company_child_support",
        label: "Child support", category: "garnishment_remittance", position: 1)
    end

    def item_path(item, pay_period: period)
      "/api/v1/admin/pay_periods/#{pay_period.id}/custom_checklist_items/#{item.id}"
    end

    before { CompanyAssignment.create!(user: accountant, company: company) }

    it "lists items with read-only status hints and lets an operator complete one whose hint is unmet" do
      sign_in(accountant)

      get "/api/v1/admin/pay_periods/#{period.id}/custom_checklist_items", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      listed = response.parsed_body["items"]
      expect(listed.first).to include("item_key" => "federal_deposit", "signal_status" => "not_met", "editable" => true)
      expect(listed.first["signal_hint"]).to include("No EFTPS payment")
      expect(listed.second).to include("signal_status" => "not_applicable", "signal_hint" => nil)

      patch item_path(eftps_item), params: { status: "completed" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("needs proof")

      patch item_path(eftps_item), params: { status: "completed", proof_notes: "EFTPS acknowledgement number recorded" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      expect(response.parsed_body["item"]).to include("status" => "completed", "completed_by_id" => accountant.id,
        "completed_by_name" => "Casey Accountant", "signal_status" => "not_met", "proof_notes" => "EFTPS acknowledgement number recorded")
      audit = AuditLog.find_by!(action: "pay_period_custom_checklist_item#completed", record_id: eftps_item.id)
      expect(audit).to have_attributes(company_id: company.id, user_id: accountant.id)

      # The snapshot keeps the record readable after the user reference is cleared.
      eftps_item.reload.update_columns(completed_by_id: nil)
      get "/api/v1/admin/pay_periods/#{period.id}/custom_checklist_items", headers: headers
      expect(response.parsed_body["items"].first).to include("completed_by_id" => nil, "completed_by_name" => "Casey Accountant")

      patch item_path(eftps_item), params: { status: "pending" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(eftps_item.reload).to have_attributes(status: "pending", completed_at: nil, completed_by_id: nil, completed_by_name: nil)
      expect(AuditLog.where(action: "pay_period_custom_checklist_item#reopened", record_id: eftps_item.id).count).to eq(1)
    end

    it "uses the user's email when they have no name" do
      admin.update_columns(name: "")
      sign_in(admin)

      patch item_path(plain_item), params: { status: "completed" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(plain_item.reload.completed_by_name).to eq(admin.email)
    end

    it "refuses cancelled items, voided runs, bad statuses, other companies' runs and View-As" do
      sign_in(manager)
      plain_item.update!(status: "cancelled")
      patch item_path(plain_item), params: { status: "completed" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      patch item_path(eftps_item), params: { status: "skipped" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      other_period = create(:pay_period, :committed, company: second_company)
      patch item_path(eftps_item, pay_period: other_period), params: { status: "pending" }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)

      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
      patch item_path(eftps_item), params: { status: "completed", proof_notes: "x" }, headers: headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      allow(Current).to receive(:view_as_grant).and_call_original

      period.update_columns(correction_status: "voided")
      patch item_path(eftps_item), params: { status: "completed", proof_notes: "x" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("voided")
      expect(eftps_item.reload).to be_pending
    end

    it "requires payroll operations access" do
      [ tax_only, client_user, portal_employee ].each do |user|
        sign_in(user)
        patch item_path(plain_item), params: { status: "completed" }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden), user.role
      end
      expect(plain_item.reload).to be_pending
    end

    it "stays usable for a demo company" do
      demo, = contained_workspaces
      demo_period = create(:pay_period, :committed, company: demo)
      demo_item = PayPeriodCustomChecklistItem.create!(company: demo, pay_period: demo_period, item_key: "federal_deposit",
        label: "Federal deposit", category: "tax_remittance")
      sign_in(org_admin)

      patch item_path(demo_item, pay_period: demo_period), params: { status: "completed" }, headers: { "X-Company-Id" => demo.id.to_s }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(demo_item.reload).to be_completed
    end

    it "records audit logs under the target company's organization when a cross-org super_admin completes or reopens an item" do
      other_period = create(:pay_period, :committed, company: other_company)
      other_item = PayPeriodCustomChecklistItem.create!(company: other_company, pay_period: other_period,
        item_key: "company_child_support", label: "Child support", category: "garnishment_remittance")
      sign_in(super_admin)

      patch item_path(other_item, pay_period: other_period), params: { status: "completed" },
        headers: { "X-Company-Id" => other_company.id.to_s }, as: :json
      expect(response).to have_http_status(:ok), response.body
      completed_audit = AuditLog.find_by!(action: "pay_period_custom_checklist_item#completed", record_id: other_item.id)
      expect(completed_audit.organization_id).to eq(other_org.id)
      expect(completed_audit.organization_id).not_to eq(organization.id)

      patch item_path(other_item, pay_period: other_period), params: { status: "pending" },
        headers: { "X-Company-Id" => other_company.id.to_s }, as: :json
      expect(response).to have_http_status(:ok), response.body
      reopened_audit = AuditLog.find_by!(action: "pay_period_custom_checklist_item#reopened", record_id: other_item.id)
      expect(reopened_audit.organization_id).to eq(other_org.id)
      expect(reopened_audit.organization_id).not_to eq(organization.id)
    end
  end
end
