# frozen_string_literal: true

require "rails_helper"

RSpec.describe "HR offboarding options", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:home) { create(:company, organization: company.organization) }
  let(:admin) { create(:user, company: company, role: "super_admin", clerk_id: "user_offboarding_admin", view_as_allowed: true) }
  let(:path) { "/api/v1/admin/companies/#{company.id}/hr_offboarding_options" }
  let(:payload) { { property_items: [ "Example laptop" ], support_order_owner: "cornerstone" } }

  def headers(user, company_id: nil)
    result = bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
    result["X-Company-Id"] = company_id.to_s if company_id
    result
  end

  def activate
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
  end

  def save(user, attributes = payload, request_headers: headers(user))
    patch path, headers: request_headers, as: :json, params: attributes
  end

  it "returns JSON while checklists are off and leaves configuration untouched" do
    get path, headers: headers(admin)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("error" => "HR checklists are turned off")
    expect { save(admin) }.not_to change(CompanyHrTaskOption, :count)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("error" => "HR checklists are turned off")
  end

  it "rejects an assigned accountant without client management" do
    activate
    accountant = create(:user, company: home, role: "accountant", clerk_id: "user_offboarding_accountant")
    create(:company_assignment, company: company, user: accountant, granted_by: admin, client_management: false)
    get path, headers: headers(accountant)
    expect(response).to have_http_status(:forbidden)
    expect { save(accountant) }.not_to change(CompanyHrTaskOption, :count)
    expect(response).to have_http_status(:forbidden)
  end

  it "lets a manager and a delegated accountant manage the route company from another home company" do
    activate
    manager = create(:user, company: home, role: "manager", clerk_id: "user_offboarding_manager")
    accountant = create(:user, company: home, role: "accountant", clerk_id: "user_offboarding_delegate")
    create(:company_assignment, company: company, user: manager, granted_by: admin)
    create(:company_assignment, company: company, user: accountant, granted_by: admin, client_management: true)

    [ manager, accountant ].each do |staff|
      get path, headers: headers(staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("can_manage_offboarding")).to be(true)
      save(staff, payload.merge(property_items: [ " Example laptop ", "", "Example laptop", "Badge " ]))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("can_manage_offboarding" => true, "property_items" => [ "Example laptop", "Badge" ],
        "support_order_owner" => "cornerstone")
    end

    expect(CompanyHrTaskOption.where(company: home)).to be_empty
    expect(CompanyHrTaskOption.find_by!(company: company, task_key: "property_return").items).to eq([ "Example laptop", "Badge" ])
    audit = AuditLog.where(company: company, action: "hr_offboarding_options#updated").order(:id).last
    expect(audit.metadata).to include("property_items" => [ "Example laptop", "Badge" ], "property_item_count" => 2)
  end

  it "denies a cross-company header and view-as access" do
    activate
    cross_company = headers(admin, company_id: home.id)
    get path, headers: cross_company
    expect(response).to have_http_status(:forbidden)
    expect { save(admin, request_headers: cross_company) }.not_to change(CompanyHrTaskOption, :count)
    expect(response).to have_http_status(:forbidden)

    client = create(:user, :with_client_assignment, company: company, role: "client")
    post "/api/v1/auth/view_as", headers: headers(admin, company_id: company.id), as: :json,
      params: { target_type: "client", target_id: client.id, reason: "Review the example client experience" }
    expect(response).to have_http_status(:created)
    view = headers(admin, company_id: company.id).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    get path, headers: view
    expect(response).to have_http_status(:forbidden)
    expect { save(admin, request_headers: view) }.not_to change(CompanyHrTaskOption, :count)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("view_as_read_only")
  end

  it "rejects invalid counts, lengths, and owners without saving or auditing" do
    activate
    invalid = [
      payload.merge(property_items: Array.new(21) { |index| "Item #{index}" }),
      payload.merge(property_items: [ "a" * 121 ]),
      payload.merge(support_order_owner: "employee")
    ]
    invalid.each do |attributes|
      expect { save(admin, attributes) }.not_to change(CompanyHrTaskOption, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to be_present
    end
    expect(AuditLog.where(company: company, action: "hr_offboarding_options#updated")).to be_empty
  end
end
