# frozen_string_literal: true

require "rails_helper"

# "Invite someone" on a client's overview page (#1577): the server makes the
# login a client of the one client selected for the request, whatever else
# the caller sends, and only for firm admins who can invite today.
RSpec.describe "POST /api/v1/admin/client_invites", type: :request do
  include EmployeeLinkHelpers

  let(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let!(:other_client) { create(:company, organization: organization, name: "Harbor Finch Market") }
  let!(:admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_ci_admin", name: "Ana Admin") }

  let(:other_firm) { create(:organization, name: "Other Firm") }
  let!(:other_firm_company) { create(:company, organization: other_firm, name: "Other Firm Client") }

  before do
    allow_any_instance_of(Api::V1::Admin::UsersController)
      .to receive(:create_clerk_invitation)
      .and_return({ success: false, error: "Clerk API not configured" })
  end

  def headers_for(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company_id.to_s, "X-Organization-Id" => user.organization_id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def invite!(as: admin, company_id: company.id, header_company_id: company_id, **invite)
    body = { company_id: company_id, invite: { name: "Mina Cruz", email: "mina@harborfinch.example", access: "manager" }.merge(invite) }
    post "/api/v1/admin/client_invites", params: body.to_json, headers: headers_for(as, company_id: header_company_id)
  end

  it "creates a client login for the selected client only, with the chosen access" do
    expect { invite!(access: "viewer") }.to change(User, :count).by(1)

    expect(response).to have_http_status(:created), response.body
    user = User.find(response.parsed_body.dig("data", "id"))
    expect(user).to have_attributes(role: "client", client_access_level: "viewer", name: "Mina Cruz",
      email: "mina@harborfinch.example", organization_id: organization.id, company_id: company.id, invited_by_id: admin.id)
    expect(user.company_assignments.pluck(:company_id)).to eq([ company.id ])

    audit = AuditLog.find_by!(action: "users#created", record_id: user.id)
    expect(audit.metadata).to include("source" => "client_overview_invite")
    expect(audit.metadata.fetch("after_values")).to include("role" => "client")
  end

  it "ignores a role or other companies sent with the invite" do
    body = { company_id: company.id, role: "admin", company_ids: [ other_client.id ],
      invite: { name: "Mina Cruz", email: "mina@harborfinch.example", access: "manager", role: "org_admin", company_ids: [ other_client.id ] },
      user: { role: "admin", company_ids: [ other_client.id ] } }
    post "/api/v1/admin/client_invites", params: body.to_json, headers: headers_for(admin)

    expect(response).to have_http_status(:created), response.body
    user = User.find(response.parsed_body.dig("data", "id"))
    expect(user.role).to eq("client")
    expect(user.client_access_level).to eq("manager")
    expect(user.company_assignments.pluck(:company_id)).to eq([ company.id ])
  end

  it "refuses a client other than the one selected for the request" do
    expect { invite!(company_id: other_client.id, header_company_id: company.id) }.not_to change(User, :count)

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("client_invite_company_mismatch")
  end

  it "refuses another firm's client, named in the body or selected" do
    expect { invite!(company_id: other_firm_company.id, header_company_id: company.id) }.not_to change(User, :count)
    expect(response).to have_http_status(:forbidden)

    expect { invite!(company_id: other_firm_company.id) }.not_to change(User, :count)
    expect(response).to have_http_status(:forbidden)
  end

  it "refuses a client the admin can't open" do
    staff_admin = create(:user, role: :admin, organization: other_firm, company: other_firm_company, clerk_id: "user_ci_other_admin")

    expect { invite!(as: staff_admin) }.not_to change(User, :count)
    expect(response).to have_http_status(:forbidden)
  end

  it "refuses a view-only client, a client manager, an employee and a non-admin staff member" do
    viewer = create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", organization: organization,
      company: company, clerk_id: "user_ci_viewer")
    client_manager = create(:user, :with_client_assignment, role: :client, client_access_level: "manager", organization: organization,
      company: company, clerk_id: "user_ci_client_manager")
    employee = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ci_employee")
    staff_manager = create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_ci_manager")
    accountant = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_ci_accountant")

    [ viewer, client_manager, employee, staff_manager, accountant ].each_with_index do |caller, index|
      expect { invite!(as: caller, email: "blocked#{index}@harborfinch.example") }.not_to change(User, :count)
      expect(response).to have_http_status(:forbidden), "#{caller.role}: #{response.status} #{response.body}"
    end
  end

  it "refuses an admin whose session skipped the second step, with two-step sign-in on" do
    saved = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    headers = bearer(admin.clerk_id, fva: [ 0, -1 ]).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
    body = { company_id: company.id, invite: { name: "Mina Cruz", email: "mina@harborfinch.example", access: "manager" } }

    expect { post "/api/v1/admin/client_invites", params: body.to_json, headers: headers }.not_to change(User, :count)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to start_with("mfa_")
  ensure
    ENV["REQUIRE_MFA"] = saved
  end

  it "names each missing field" do
    expect { invite!(name: " ", email: "not-an-email", access: "owner") }.not_to change(User, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["field_errors"]).to eq(
      "name" => "Enter their name.",
      "email" => "Enter an email address like name@example.com.",
      "access" => "Choose what they can do."
    )
  end

  it "points to the person when the email is already used in this firm" do
    existing = create(:user, :with_client_assignment, role: :client, organization: organization, company: other_client,
      email: "mina@harborfinch.example", name: "Mina Cruz")

    expect { invite!(email: "MINA@harborfinch.example") }.not_to change(User, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    body = response.parsed_body
    expect(body["code"]).to eq("email_in_use")
    expect(body["existing_user"]).to eq("id" => existing.id, "name" => "Mina Cruz", "email" => "mina@harborfinch.example")
    expect(body.dig("field_errors", "email")).to eq("Mina Cruz already has a login with this email.")
  end

  it "says nothing about a login in another firm" do
    create(:user, role: :admin, organization: other_firm, company: other_firm_company, email: "mina@harborfinch.example", name: "Hidden Person")

    expect { invite! }.not_to change(User, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    body = response.parsed_body
    expect(body).to eq(
      "error" => "This email can't be invited right now. Try another email or contact support.",
      "code" => "email_unavailable",
      "field_errors" => { "email" => "This email can't be invited right now. Try another email or contact support." }
    )
    expect(response.body).not_to include("Hidden Person")
  end
end
