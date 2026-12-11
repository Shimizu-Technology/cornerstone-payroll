# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::TaxPractice compliance templates", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:admin) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tct_req_admin") }
  let(:staff) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tct_req_staff") }
  let(:other_admin) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tct_req_other") }
  let(:payroll_company) { create(:company, organization: organization) }
  let(:payroll_admin) { create(:user, organization: organization, company: payroll_company, role: :admin, clerk_id: "user_tct_req_payroll") }
  let(:path) { "/api/v1/tax_practice/compliance_templates" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_workspace_on!(other_org)
    tax_grant!(admin, organization, tax_role: "admin")
    tax_grant!(staff, organization)
    tax_grant!(other_admin, other_org, tax_role: "admin")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  it "lets Tax staff read effective built-in templates while refusing write actions for non-admins and Payroll-only users" do
    get path, headers: tax_sign_in(staff)
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body.fetch("effective_templates").size).to eq(6)
    expect(body.fetch("effective_templates").pluck("source")).to all(eq("builtin_default"))

    get "#{path}/payroll_entity_link", headers: tax_sign_in(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("compliance_template", "version")).to eq("2026.12.1")

    post path, headers: tax_sign_in(staff), as: :json, params: {
      compliance_template: {
        template_key: "public_intake_notice",
        version: "2026.12.2",
        title: "Notice",
        body_text: "Updated notice text."
      }
    }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")

    get path, headers: tax_sign_in(payroll_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
  end

  it "creates drafts, edits drafts, validates with the linter on publish, supersedes prior active, and blocks mutating/deleting published rows" do
    valid_use = TaxComplianceTemplate::DEFAULTS.fetch("payroll_entity_link")[:body_text]

    # Create draft
    post path, headers: tax_sign_in(admin), as: :json, params: {
      compliance_template: {
        template_key: "payroll_entity_link",
        version: "2026.12.2",
        title: "Use Consent v2",
        body_text: "Missing mandatory Rev. Proc. wording.",
        default_expiry_days: 365
      }
    }
    expect(response).to have_http_status(:created), response.body
    draft_id = response.parsed_body.dig("compliance_template", "id")

    # Publish fails linter cleanly with 422
    post "#{path}/#{draft_id}/publish", headers: tax_sign_in(admin), as: :json, params: { change_note: "Bad publish" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_compliance_template_invalid")
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/5\.04\(1\)\(c\)/))

    # Update draft to valid Rev. Proc. text
    patch "#{path}/#{draft_id}", headers: tax_sign_in(admin), as: :json, params: {
      compliance_template: { body_text: "#{valid_use}\nCustom firm note." }
    }
    expect(response).to have_http_status(:ok), response.body

    # Publish succeeds
    post "#{path}/#{draft_id}/publish", headers: tax_sign_in(admin), as: :json, params: { change_note: "Added firm note" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("compliance_template", "status")).to eq("active")

    # Editing or deleting active template returns 409 Conflict
    patch "#{path}/#{draft_id}", headers: tax_sign_in(admin), as: :json, params: { compliance_template: { title: "Tamper" } }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("code")).to eq("tax_compliance_template_immutable")

    delete "#{path}/#{draft_id}", headers: tax_sign_in(admin)
    expect(response).to have_http_status(:conflict)

    # Cross-org access returns 404
    get "#{path}/#{draft_id}", headers: tax_sign_in(other_admin)
    expect(response).to have_http_status(:not_found)

    # Create with publish: true supersedes prior active immediately
    post path, headers: tax_sign_in(admin), as: :json, params: {
      publish: true,
      compliance_template: {
        template_key: "payroll_entity_link",
        version: "2026.12.3",
        title: "Use Consent v3",
        body_text: "#{valid_use}\nUpdated note v3.",
        default_expiry_days: 365,
        change_note: "Publish v3 directly"
      }
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("compliance_template", "status")).to eq("active")
    expect(response.parsed_body.dig("compliance_template", "supersedes_id")).to eq(draft_id)

    # Draft delete succeeds with 204
    post path, headers: tax_sign_in(admin), as: :json, params: {
      compliance_template: {
        template_key: "public_intake_notice",
        version: "2026.12.2",
        title: "Draft Notice",
        body_text: TaxComplianceTemplate::DEFAULTS.fetch("public_intake_notice")[:body_text]
      }
    }
    expect(response).to have_http_status(:created)
    removable_id = response.parsed_body.dig("compliance_template", "id")

    # Non-admin Tax staff see only active templates (never drafts or superseded) and cannot fetch drafts by ID
    get path, headers: tax_sign_in(staff)
    expect(response).to have_http_status(:ok), response.body
    statuses = response.parsed_body.fetch("templates").map { |row| row.fetch("status") }
    expect(statuses).to all(eq("active"))
    expect(response.parsed_body.fetch("templates").map { |row| row.fetch("id") }).not_to include(removable_id, draft_id)

    get "#{path}/#{removable_id}", headers: tax_sign_in(staff)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")

    delete "#{path}/#{removable_id}", headers: tax_sign_in(admin)
    expect(response).to have_http_status(:no_content)
  end
end
