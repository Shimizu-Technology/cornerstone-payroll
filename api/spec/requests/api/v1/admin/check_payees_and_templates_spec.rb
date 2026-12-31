# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Saved payees and payment templates API", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company) }
  let!(:other_company) { create(:company, organization: company.organization) }
  let(:admin) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:manager) { create(:user, company: company, organization: company.organization, role: "manager") }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: "accountant") }
  let(:acting_user) { admin }

  let!(:payee) { CheckPayee.create!(company: company, name: "Treasurer of Guam", default_check_type: "grt") }
  let!(:template) do
    CheckPaymentTemplate.create!(company: company, check_payee: payee, name: "GRT monthly", check_type: "grt",
      payment_period_type: "month", memo_pattern: "{Month} {Year} GRT", default_description: "Gross receipts tax")
  end
  let!(:foreign_payee) { CheckPayee.create!(company: other_company, name: "Other Client Payee") }
  let!(:foreign_template) do
    CheckPaymentTemplate.create!(company: other_company, check_payee: foreign_payee, name: "Other template", check_type: "vendor")
  end

  before do
    [ Api::V1::Admin::CheckPayeesController, Api::V1::Admin::CheckPaymentTemplatesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user) { acting_user }
    end
  end

  def errors
    response.parsed_body["errors"].to_a.join(" ") + response.parsed_body["error"].to_s
  end

  describe "audit attribution" do
    let(:outside_org) { create(:organization) }
    let(:outside_company) { create(:company, organization: outside_org) }
    let(:acting_user) do
      create(:user, company: outside_company, organization: outside_org, role: :super_admin, view_as_allowed: true)
    end

    it "records payee and template audits under the client's organization, not the actor's" do
      post "/api/v1/admin/check_payees", params: { check_payee: { name: "Guam Power Authority", default_check_type: "vendor" } }, as: :json
      expect(response).to have_http_status(:created)
      post "/api/v1/admin/check_payment_templates",
        params: { check_payment_template: { check_payee_id: payee.id, name: "GRT quarterly", check_type: "grt", payment_period_type: "quarter" } }, as: :json
      expect(response).to have_http_status(:created)

      logs = AuditLog.where("action LIKE 'check_payees.%' OR action LIKE 'check_payment_templates.%'")
      expect(logs.pluck(:action)).to include("check_payees.created", "check_payment_templates.created")
      expect(logs.pluck(:organization_id).uniq).to eq([ company.organization_id ])
    end

    it "writes no audit row under the actor's organization for requests that change nothing" do
      acting_user
      post "/api/v1/admin/check_payees", params: { check_payee: { name: "Treasurer of Guam" } }, as: :json
      expect(response).to have_http_status(:ok)
      post "/api/v1/admin/check_payees/#{payee.id}/reactivate", params: { lock_version: payee.lock_version }, as: :json
      expect(response).to have_http_status(:ok)
      post "/api/v1/admin/check_payment_templates/#{template.id}/reactivate", params: { lock_version: template.lock_version }, as: :json
      expect(response).to have_http_status(:ok)
      before = [ payee.reload.slice(:updated_by_user_id, :updated_at, :lock_version),
        template.reload.slice(:updated_by_user_id, :updated_at, :lock_version) ]
      travel 1.minute do
        patch "/api/v1/admin/check_payees/#{payee.id}",
          params: { check_payee: { name: "Treasurer of Guam", lock_version: payee.lock_version } }, as: :json
        expect(response).to have_http_status(:ok)
        patch "/api/v1/admin/check_payment_templates/#{template.id}",
          params: { check_payment_template: { name: "GRT monthly", lock_version: template.lock_version } }, as: :json
        expect(response).to have_http_status(:ok)
      end

      expect([ payee.reload.slice(:updated_by_user_id, :updated_at, :lock_version),
        template.reload.slice(:updated_by_user_id, :updated_at, :lock_version) ]).to eq(before)
      expect(AuditLog.where(organization_id: outside_org.id)).to be_empty
      expect(AuditLog.where(company_id: company.id)).to be_empty
    end
  end

  describe "saved payees" do
    it "lists only this company's active payees, with search and inactive on request" do
      inactive = CheckPayee.create!(company: company, name: "Old Vendor", active: false, deactivated_at: Time.current)

      get "/api/v1/admin/check_payees"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["check_payees"].pluck("name")).to eq([ "Treasurer of Guam" ])
      expect(response.parsed_body["check_payees"].first).to include("active_template_count" => 1, "default_check_type" => "grt")
      expect(response.parsed_body["can_manage"]).to be(true)

      get "/api/v1/admin/check_payees", params: { include_inactive: "true" }
      expect(response.parsed_body["check_payees"].pluck("id")).to contain_exactly(payee.id, inactive.id)

      get "/api/v1/admin/check_payees", params: { q: "treas" }
      expect(response.parsed_body["check_payees"].pluck("id")).to eq([ payee.id ])
      get "/api/v1/admin/check_payees", params: { q: "Other Client" }
      expect(response.parsed_body["check_payees"]).to be_empty
    end

    it "adds a new payee, and naming an active one again returns it instead of a second one" do
      expect do
        post "/api/v1/admin/check_payees", params: { check_payee: { name: " Guam  Power Authority ", default_check_type: "vendor" } }, as: :json
      end.to change(CheckPayee, :count).by(1).and change(AuditLog.where(action: "check_payees.created"), :count).by(1)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["check_payee"]).to include("name" => "Guam Power Authority", "active" => true)

      expect do
        post "/api/v1/admin/check_payees", params: { check_payee: { name: "treasurer of guam" } }, as: :json
      end.not_to change(CheckPayee, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("existing" => true)
      expect(response.parsed_body["check_payee"]["id"]).to eq(payee.id)
    end

    it "refuses a blank name, an unknown type and a deactivated payee's name" do
      post "/api/v1/admin/check_payees", params: { check_payee: { name: "  " } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      post "/api/v1/admin/check_payees", params: { check_payee: { name: "Someone", default_check_type: "paycheck" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      CheckPayee.create!(company: company, name: "Old Vendor", active: false, deactivated_at: Time.current)
      post "/api/v1/admin/check_payees", params: { check_payee: { name: "old vendor" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(errors).to include("reactivate it instead")
    end

    it "renames a payee without changing any past payment's payable_to" do
      check = create(:non_employee_check, company: company, payable_to: "Treasurer of Guam")

      patch "/api/v1/admin/check_payees/#{payee.id}",
        params: { check_payee: { name: "Treasurer of Guam (DRT)", lock_version: payee.lock_version } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["check_payee"]["lock_version"]).to eq(1)
      expect(payee.reload.name).to eq("Treasurer of Guam (DRT)")
      expect(check.reload.payable_to).to eq("Treasurer of Guam")
      expect(AuditLog.where(action: "check_payees.updated", record_id: payee.id).sole.metadata)
        .to include("changes" => { "name" => [ "Treasurer of Guam", "Treasurer of Guam (DRT)" ] })
    end

    it "refuses deactivating a payee that active templates use, then deactivates and reactivates it" do
      post "/api/v1/admin/check_payees/#{payee.id}/deactivate", params: { lock_version: payee.lock_version }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(errors).to include("GRT monthly")
      expect(payee.reload).to be_active

      template.update!(active: false, deactivated_at: Time.current)
      post "/api/v1/admin/check_payees/#{payee.id}/deactivate", params: { lock_version: payee.lock_version }, as: :json
      expect(response).to have_http_status(:ok)
      expect(payee.reload).to have_attributes(active: false, deactivated_at: be_present, lock_version: 1)

      post "/api/v1/admin/check_payees/#{payee.id}/reactivate", params: { lock_version: payee.lock_version }, as: :json
      expect(response).to have_http_status(:ok)
      expect(payee.reload).to have_attributes(active: true, deactivated_at: nil, lock_version: 2)
    end

    it "never reaches another company's payee" do
      patch "/api/v1/admin/check_payees/#{foreign_payee.id}",
        params: { check_payee: { name: "Taken", lock_version: foreign_payee.lock_version } }, as: :json
      expect(response).to have_http_status(:not_found)
      post "/api/v1/admin/check_payees/#{foreign_payee.id}/deactivate", params: { lock_version: foreign_payee.lock_version }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(foreign_payee.reload).to have_attributes(name: "Other Client Payee", active: true)
    end
  end

  describe "templates" do
    let(:template_params) do
      { name: "SWICA quarterly", check_payee_id: payee.id, check_type: "swica", payment_period_type: "quarter",
        memo_pattern: "{Quarter} {Year} SWICA", default_description: "Quarterly SWICA" }
    end

    it "lists this company's active templates with an example memo" do
      get "/api/v1/admin/check_payment_templates"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["check_payment_templates"].pluck("id")).to eq([ template.id ])
      expected_memo = template.render_memo(**CheckPaymentTemplate.default_period("month"))
      expect(body["check_payment_templates"].first).to include("payee_name" => "Treasurer of Guam", "memo_example" => expected_memo)
      expect(body["memo_placeholders"]).to eq(%w[{Month} {Quarter} {Year}])
    end

    it "creates, edits, deactivates and reactivates a template" do
      post "/api/v1/admin/check_payment_templates", params: { check_payment_template: template_params }, as: :json
      expect(response).to have_http_status(:created)
      created = CheckPaymentTemplate.find(response.parsed_body["check_payment_template"]["id"])
      expect(created).to have_attributes(company_id: company.id, check_payee_id: payee.id, created_by_user_id: admin.id)

      patch "/api/v1/admin/check_payment_templates/#{created.id}",
        params: { check_payment_template: { memo_pattern: "SWICA {Quarter} {Year}", lock_version: created.lock_version } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(created.reload).to have_attributes(memo_pattern: "SWICA {Quarter} {Year}", lock_version: 1)

      post "/api/v1/admin/check_payment_templates/#{created.id}/deactivate", params: { lock_version: created.lock_version }, as: :json
      expect(created.reload).to have_attributes(active: false, lock_version: 2)
      post "/api/v1/admin/check_payment_templates/#{created.id}/reactivate", params: { lock_version: created.lock_version }, as: :json
      expect(created.reload).to have_attributes(active: true, lock_version: 3)
      expect(AuditLog.where(record_type: "CheckPaymentTemplate", record_id: created.id).pluck(:action)).to contain_exactly(
        "check_payment_templates.created", "check_payment_templates.updated", "check_payment_templates.deactivated",
        "check_payment_templates.reactivated"
      )
    end

    it "refuses another company's payee, a deactivated payee and a bad memo pattern" do
      post "/api/v1/admin/check_payment_templates", params: { check_payment_template: template_params.merge(check_payee_id: foreign_payee.id) }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(errors).to include("this client's saved payees")

      patch "/api/v1/admin/check_payment_templates/#{template.id}",
        params: { check_payment_template: { check_payee_id: foreign_payee.id, lock_version: template.lock_version } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(template.reload.check_payee_id).to eq(payee.id)

      post "/api/v1/admin/check_payment_templates", params: { check_payment_template: template_params.merge(memo_pattern: "{Month} SWICA") }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      old = CheckPayee.create!(company: company, name: "Old Vendor", active: false, deactivated_at: Time.current)
      post "/api/v1/admin/check_payment_templates", params: { check_payment_template: template_params.merge(check_payee_id: old.id) }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(errors).to include("deactivated")
    end

    it "prefills a payment from a template for last month or a chosen month, without creating anything" do
      expect do
        travel_to(Time.utc(2027, 1, 4, 2)) { get "/api/v1/admin/check_payment_templates/#{template.id}/prefill" }
      end.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["prefill"]).to include("payable_to" => "Treasurer of Guam", "check_type" => "grt",
        "payment_period_type" => "month", "tax_year" => 2026, "tax_month" => 12, "memo" => "December 2026 GRT",
        "description" => "Gross receipts tax", "period_defaulted" => true)

      get "/api/v1/admin/check_payment_templates/#{template.id}/prefill", params: { tax_year: 2026, tax_month: 11 }
      expect(response.parsed_body["prefill"]).to include("tax_month" => 11, "memo" => "November 2026 GRT", "period_defaulted" => false)

      get "/api/v1/admin/check_payment_templates/#{template.id}/prefill", params: { tax_year: 2026, tax_quarter: 4 }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "never reaches another company's template" do
      get "/api/v1/admin/check_payment_templates/#{foreign_template.id}/prefill"
      expect(response).to have_http_status(:not_found)
      patch "/api/v1/admin/check_payment_templates/#{foreign_template.id}",
        params: { check_payment_template: { name: "Taken", lock_version: foreign_template.lock_version } }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(foreign_template.reload.name).to eq("Other template")
    end
  end

  describe "optimistic locking" do
    it "includes lock_version on payee and template payloads" do
      get "/api/v1/admin/check_payees"
      expect(response.parsed_body["check_payees"].first).to include("lock_version" => 0)

      get "/api/v1/admin/check_payment_templates"
      expect(response.parsed_body["check_payment_templates"].first).to include("lock_version" => 0)
    end

    it "refuses a stale payee edit with 409 and returns the latest saved payee" do
      payee.update!(name: "Treasurer of Guam (DRT)", default_check_type: "tax_deposit")
      expect(payee.lock_version).to eq(1)

      patch "/api/v1/admin/check_payees/#{payee.id}",
        params: { check_payee: { name: "Old Rename", default_check_type: "vendor", lock_version: 0 } }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_object")
      expect(response.parsed_body["error"]).to include("Someone else changed this saved payee")
      expect(response.parsed_body["check_payee"]).to include(
        "id" => payee.id,
        "name" => "Treasurer of Guam (DRT)",
        "default_check_type" => "tax_deposit",
        "lock_version" => 1,
        "active_template_count" => 1
      )
      expect(payee.reload).to have_attributes(name: "Treasurer of Guam (DRT)", default_check_type: "tax_deposit", lock_version: 1)
      expect(AuditLog.where(action: "check_payees.updated", record_id: payee.id)).to be_empty

      # Retrying with the latest lock_version succeeds.
      patch "/api/v1/admin/check_payees/#{payee.id}",
        params: { check_payee: { name: "Guam DRT", default_check_type: "tax_deposit", lock_version: 1 } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["check_payee"]).to include("name" => "Guam DRT", "lock_version" => 2)
    end

    it "refuses a stale unchanged payee edit with 409" do
      payee.update!(default_check_type: "tax_deposit")

      patch "/api/v1/admin/check_payees/#{payee.id}",
        params: { check_payee: { name: payee.name, default_check_type: "tax_deposit", lock_version: 0 } }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_object")
    end

    it "refuses a stale template edit with 409 and returns the latest saved template" do
      template.update!(name: "GRT monthly (updated)", memo_pattern: "GRT {Month} {Year}")
      expect(template.lock_version).to eq(1)

      patch "/api/v1/admin/check_payment_templates/#{template.id}",
        params: { check_payment_template: { name: "My Rename", memo_pattern: "{Month} GRT", lock_version: 0 } }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_object")
      expect(response.parsed_body["error"]).to include("Someone else changed this payment template")
      expect(response.parsed_body["check_payment_template"]).to include(
        "id" => template.id,
        "name" => "GRT monthly (updated)",
        "memo_pattern" => "GRT {Month} {Year}",
        "payee_name" => "Treasurer of Guam",
        "lock_version" => 1
      )
      expect(template.reload).to have_attributes(name: "GRT monthly (updated)", lock_version: 1)
      expect(AuditLog.where(action: "check_payment_templates.updated", record_id: template.id)).to be_empty

      patch "/api/v1/admin/check_payment_templates/#{template.id}",
        params: { check_payment_template: { name: "GRT monthly final", lock_version: 1 } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["check_payment_template"]).to include("name" => "GRT monthly final", "lock_version" => 2)
    end

    it "refuses stale deactivate and reactivate on payees and templates with 409" do
      template.update!(name: "GRT monthly v2")
      post "/api/v1/admin/check_payment_templates/#{template.id}/deactivate", params: { lock_version: 0 }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_object")
      expect(response.parsed_body["check_payment_template"]).to include("name" => "GRT monthly v2", "lock_version" => 1, "active" => true)
      expect(template.reload).to be_active

      template.update!(active: false, deactivated_at: Time.current)
      post "/api/v1/admin/check_payment_templates/#{template.id}/reactivate", params: { lock_version: 1 }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["check_payment_template"]).to include("lock_version" => 2, "active" => false)

      payee.update!(name: "Treasurer of Guam v2")
      post "/api/v1/admin/check_payees/#{payee.id}/deactivate", params: { lock_version: 0 }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["check_payee"]).to include("name" => "Treasurer of Guam v2", "lock_version" => 1, "active" => true)

      payee.update!(active: false, deactivated_at: Time.current)
      post "/api/v1/admin/check_payees/#{payee.id}/reactivate", params: { lock_version: 1 }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["check_payee"]).to include("lock_version" => 2, "active" => false)
    end

    it "refuses missing or invalid lock_version with 422" do
      patch "/api/v1/admin/check_payees/#{payee.id}", params: { check_payee: { name: "No Version" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "lock_version_required")

      patch "/api/v1/admin/check_payees/#{payee.id}", params: { check_payee: { name: "Bad", lock_version: -1 } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      patch "/api/v1/admin/check_payment_templates/#{template.id}",
        params: { check_payment_template: { name: "No Version" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "lock_version_required")

      patch "/api/v1/admin/check_payment_templates/#{template.id}",
        params: { check_payment_template: { name: "Bad", lock_version: "abc" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      post "/api/v1/admin/check_payees/#{payee.id}/deactivate", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "lock_version_required")

      post "/api/v1/admin/check_payment_templates/#{template.id}/deactivate", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "lock_version_required")
    end
  end

  describe "who may do what" do
    context "as an accountant (payroll operations, no check settings access)" do
      let(:acting_user) { accountant }

      it "may list, pick, prefill and add a new payee" do
        get "/api/v1/admin/check_payees"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["can_manage"]).to be(false)
        get "/api/v1/admin/check_payment_templates"
        expect(response).to have_http_status(:ok)
        get "/api/v1/admin/check_payment_templates/#{template.id}/prefill"
        expect(response).to have_http_status(:ok)
        post "/api/v1/admin/check_payees", params: { check_payee: { name: "Guam Power Authority" } }, as: :json
        expect(response).to have_http_status(:created)
      end

      it "may not rename, deactivate or reactivate payees, or change templates" do
        patch "/api/v1/admin/check_payees/#{payee.id}", params: { check_payee: { name: "Renamed" } }, as: :json
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/check_payees/#{payee.id}/deactivate"
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/check_payees/#{payee.id}/reactivate"
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/check_payment_templates", params: { check_payment_template: { name: "New", check_payee_id: payee.id, check_type: "grt" } }, as: :json
        expect(response).to have_http_status(:forbidden)
        patch "/api/v1/admin/check_payment_templates/#{template.id}", params: { check_payment_template: { name: "Renamed" } }, as: :json
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/check_payment_templates/#{template.id}/deactivate"
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/check_payment_templates/#{template.id}/reactivate"
        expect(response).to have_http_status(:forbidden)

        expect(payee.reload).to have_attributes(name: "Treasurer of Guam", active: true)
        expect(template.reload).to have_attributes(name: "GRT monthly", active: true)
        expect(CheckPaymentTemplate.where(company_id: company.id).count).to eq(1)
      end

      it "may manage them with client management access for this client" do
        org_admin = create(:user, company: company, organization: company.organization, role: "org_admin")
        CompanyAssignment.create!(user: accountant, company: company, granted_by: org_admin, client_management: true)
        patch "/api/v1/admin/check_payees/#{payee.id}",
          params: { check_payee: { name: "Treasurer of Guam (DRT)", lock_version: payee.lock_version } }, as: :json
        expect(response).to have_http_status(:ok)
      end
    end

    context "as a manager" do
      let(:acting_user) { manager }

      it "may manage saved payees and templates" do
        patch "/api/v1/admin/check_payees/#{payee.id}",
          params: { check_payee: { default_check_type: "tax_deposit", lock_version: payee.lock_version } }, as: :json
        expect(response).to have_http_status(:ok)
        patch "/api/v1/admin/check_payment_templates/#{template.id}",
          params: { check_payment_template: { default_description: "GRT", lock_version: template.lock_version } }, as: :json
        expect(response).to have_http_status(:ok)
      end
    end
  end

  describe "practice copies" do
    def make_practice_copy!(**attrs)
      company.update_columns({ payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_source_company_id: other_company.id, migration_rehearsal_status: "ready",
        test_workspace_expires_at: 10.days.from_now }.merge(attrs))
    end

    def mutations
      {
        "add a payee" => -> { post "/api/v1/admin/check_payees", params: { check_payee: { name: "Guam Power Authority" } }, as: :json },
        "rename a payee" => lambda {
          patch "/api/v1/admin/check_payees/#{payee.id}",
            params: { check_payee: { name: "Renamed", lock_version: payee.lock_version } }, as: :json
        },
        "deactivate a payee" => -> { post "/api/v1/admin/check_payees/#{payee.id}/deactivate", params: { lock_version: payee.lock_version }, as: :json },
        "reactivate a payee" => -> { post "/api/v1/admin/check_payees/#{payee.id}/reactivate", params: { lock_version: payee.lock_version }, as: :json },
        "create a template" => lambda {
          post "/api/v1/admin/check_payment_templates", params: { check_payment_template: { name: "New", check_payee_id: payee.id, check_type: "grt" } }, as: :json
        },
        "edit a template" => lambda {
          patch "/api/v1/admin/check_payment_templates/#{template.id}",
            params: { check_payment_template: { name: "Renamed", lock_version: template.lock_version } }, as: :json
        },
        "deactivate a template" => lambda {
          post "/api/v1/admin/check_payment_templates/#{template.id}/deactivate", params: { lock_version: template.lock_version }, as: :json
        },
        "reactivate a template" => lambda {
          post "/api/v1/admin/check_payment_templates/#{template.id}/reactivate", params: { lock_version: template.lock_version }, as: :json
        }
      }
    end

    def saved_state
      [ CheckPayee.where(company_id: company.id).order(:id).pluck(:id, :name, :active),
        CheckPaymentTemplate.where(company_id: company.id).order(:id).pluck(:id, :name, :active) ]
    end

    it "says an admin can manage an editable practice copy" do
      make_practice_copy!
      get "/api/v1/admin/check_payees"
      expect(response.parsed_body["can_manage"]).to be(true)
      get "/api/v1/admin/check_payment_templates"
      expect(response.parsed_body["can_manage"]).to be(true)
    end

    it "says an admin can't manage a read-only practice copy, and its writes are refused" do
      make_practice_copy!(test_workspace_sealed_at: Time.current)

      get "/api/v1/admin/check_payees"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["can_manage"]).to be(false)
      get "/api/v1/admin/check_payment_templates"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["can_manage"]).to be(false)

      before_state = saved_state
      mutations.each do |label, request|
        request.call
        expect(response).to have_http_status(:forbidden), "#{label}: expected 403, got #{response.status}"
      end
      expect(saved_state).to eq(before_state)
    end

    # A transfer moved the client to another organization between the lock's
    # read and its lock: every write stops with nothing saved.
    it "refuses every write with a conflict when the client moves organization while it is saved" do
      template.update!(active: false, deactivated_at: Time.current)
      allow(CheckWriteLock).to receive(:lock!).and_raise(CheckWriteLock::OrganizationChanged, "moved")

      before_state = saved_state
      mutations.each do |label, request|
        request.call
        expect(response).to have_http_status(:conflict), "#{label}: expected 409, got #{response.status} #{response.body}"
        expect(response.parsed_body).to include("code" => "organization_changed")
        expect(errors).to include("organization changed", "Refresh and retry")
      end
      expect(saved_state).to eq(before_state)
      expect(CheckWriteLock).to have_received(:lock!).with(company_id: company.id).exactly(mutations.size).times
    end

    # The workspace is editable when the request is first authorized, then
    # sealed or archived before the write: the locked, reloaded company must
    # refuse it.
    %i[test_workspace_sealed_at test_workspace_archived_at].each do |column|
      it "refuses every write when the practice copy turns read-only (#{column}) after the first authorization" do
        make_practice_copy!
        template.update!(active: false, deactivated_at: Time.current) # so "deactivate a payee" would otherwise succeed
        allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **kwargs|
          Company.where(id: company.id).update_all(column => Time.current) if kwargs[:company_id] == company.id
          original.call(**kwargs)
        end

        before_state = saved_state
        mutations.each do |label, request|
          Company.where(id: company.id).update_all(column => nil)
          request.call
          expect(response).to have_http_status(:forbidden), "#{label}: expected 403, got #{response.status} #{response.body}"
          expect(response.parsed_body["code"]).to eq("company_context_unavailable")
        end
        expect(saved_state).to eq(before_state)
        expect(AuditLog.where("action LIKE 'check_payees.%' OR action LIKE 'check_payment_templates.%'")).to be_empty
      end
    end
  end
end
