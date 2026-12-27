# frozen_string_literal: true

require "rails_helper"

# "Invite someone" on a client's overview page (#1577): the server makes the
# login a client of the one client selected for the request, whatever else
# the caller sends, and only for firm admins who can invite today.
RSpec.describe "POST /api/v1/admin/client_invites", type: :request do
  include EmployeeLinkHelpers
  include DemoCompanyHelpers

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

  it "answers an email that isn't text with the address message, not an error page" do
    [ 12_345, true, 1.5, [ "mina@harborfinch.example" ], { address: "mina@harborfinch.example" } ].each do |value|
      expect { invite!(email: value) }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity), "#{value.inspect}: #{response.status}"
      expect(response.parsed_body.dig("field_errors", "email")).to eq("Enter an email address like name@example.com."), value.inspect
    end
    expect { invite!(email: nil) }.not_to change(User, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig("field_errors", "email")).to eq("Enter their email address.")
  end

  describe "an email that isn't text on the staff user actions" do
    let(:portal_user) do
      create(:user, :with_client_assignment, role: :client, organization: organization, company: company,
        email: "rafa@harborfinch.example", name: "Rafa Cruz")
    end

    def staff_create!(email)
      body = { user: { name: "Mina Cruz", email: email, role: "client", client_access_level: "manager", company_ids: [ company.id ] } }
      post "/api/v1/admin/users", params: body.to_json, headers: headers_for(admin)
    end

    it "answers a number, a list or an object with the address message, and a missing one as missing" do
      [ 12_345, [ "mina@harborfinch.example" ], { address: "mina@harborfinch.example" } ].each do |value|
        expect { staff_create!(value) }.not_to change(User, :count)
        expect(response).to have_http_status(:unprocessable_entity), "#{value.inspect}: #{response.body}"
        expect(response.parsed_body.to_s).to match(/email/i)
      end
      [ [ "mina@harborfinch.example" ], { address: "mina@harborfinch.example" } ].each do |value|
        staff_create!(value)
        expect(response.parsed_body).to include("code" => "invalid_email", "field_errors" => { "email" => "Enter an email address like name@example.com." })
      end
      expect { staff_create!(nil) }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Email can't be blank")
    end

    it "refuses a list or an object sent to change a login's email, and changes nothing" do
      [ [ "mina@harborfinch.example" ], { address: "mina@harborfinch.example" } ].each do |value|
        patch "/api/v1/admin/users/#{portal_user.id}", params: { user: { email: value, name: "Rafa Renamed" } }.to_json, headers: headers_for(admin)
        expect(response).to have_http_status(:unprocessable_entity), "#{value.inspect}: #{response.body}"
        expect(response.parsed_body).to include("code" => "invalid_email", "field_errors" => { "email" => "Enter an email address like name@example.com." })
        expect(portal_user.reload).to have_attributes(email: "rafa@harborfinch.example", name: "Rafa Cruz")
      end
    end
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

  describe "email clashes the database index wouldn't catch" do
    let(:neutral) { "This email can't be invited right now. Try another email or contact support." }

    def staff_invite!(email, role: "accountant", company_ids: [ company.id ])
      post "/api/v1/admin/users", params: { user: { email: email, name: "Same Person", role: role, company_ids: company_ids } }.to_json,
        headers: headers_for(admin)
    end

    it "refuses a capital-letter copy of a login in this firm through both actions, naming them" do
      existing = create(:user, :with_client_assignment, role: :client, organization: organization, company: company,
        email: "mina@harborfinch.example", name: "Mina Cruz")

      expect { staff_invite!("MINA@HarborFinch.example") }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_in_use", "existing_user" => include("id" => existing.id))

      expect { invite!(email: "Mina@HARBORFINCH.example") }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_in_use", "existing_user" => include("id" => existing.id))
    end

    it "leaves no demo approval behind when a capital-letter copy is refused" do
      demo = create_demo_company(organization: organization, name: "Harbor Finch Demo")
      create(:user, role: :admin, organization: other_firm, company: other_firm_company, email: "maren@demo-mail.example")

      expect {
        invite!(company_id: demo.id, email: "MAREN@demo-mail.example")
        staff_invite!("Maren@Demo-Mail.example", role: "client", company_ids: [ demo.id ])
      }.not_to change { [ User.count, DemoEmailApproval.count ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_unavailable", "error" => neutral)
    end

    it "checks again under the firm lock, before the demo approval and the save" do
      demo = create_demo_company(organization: organization, name: "Harbor Finch Demo")
      checks = 0
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:login_with_email).and_wrap_original do |original, email|
        checks += 1
        # The first check passes; someone else saves the address before the second.
        if checks == 2
          create(:user, role: :admin, organization: other_firm, company: other_firm_company, email: email.upcase)
        end
        original.call(email)
      end

      expect { invite!(company_id: demo.id, email: "late@demo-mail.example") }.not_to change(DemoEmailApproval, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_unavailable", "error" => neutral)
      # The competing login was made inside this request's transaction, so the
      # refusal rolled it back too; what matters is that the second check ran.
      expect(checks).to be >= 2
    end

    it "answers a unique-index race with 422 through both actions, naming a person in this firm" do
      existing = create(:user, :with_client_assignment, role: :client, organization: organization, company: company,
        email: "race@harborfinch.example", name: "Race Person")
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:login_with_email).and_wrap_original do |original, email|
        caller_locations.any? { |location| location.label.include?("render_email_taken") } ? original.call(email) : nil
      end
      allow_any_instance_of(User).to receive(:save!).and_wrap_original do |original, *args|
        raise ActiveRecord::RecordNotUnique, 'PG::UniqueViolation: duplicate key value violates unique constraint "index_users_on_email"' if original.receiver.new_record?

        original.call(*args)
      end

      expect { staff_invite!("race@harborfinch.example") }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_in_use", "existing_user" => include("id" => existing.id))

      expect { invite!(email: "race@harborfinch.example") }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_in_use")
    end

    it "falls back to the neutral 422 when the login behind a unique-index race can't be found" do
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:login_with_email).and_return(nil)
      allow_any_instance_of(User).to receive(:save!).and_raise(
        ActiveRecord::RecordNotUnique, 'PG::UniqueViolation: duplicate key value violates unique constraint "index_users_on_email"'
      )

      invite!
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq("error" => neutral, "code" => "email_unavailable", "field_errors" => { "email" => neutral })

      staff_invite!("someone@harborfinch.example")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_unavailable", "error" => neutral)
    end

    it "does not swallow a different unique violation" do
      allow_any_instance_of(User).to receive(:save!).and_raise(
        ActiveRecord::RecordNotUnique, 'PG::UniqueViolation: duplicate key value violates unique constraint "index_users_on_clerk_id"'
      )

      expect { invite! }.to raise_error(ActiveRecord::RecordNotUnique, /index_users_on_clerk_id/)
    end

    it "gives the neutral answer for a same-firm super admin or tax client" do
      create(:user, role: :super_admin, organization: organization, company: company, email: "owner@harborfinch.example", name: "Platform Owner")
      create(:user, role: :tax_client, organization: organization, company: company, email: "taxpayer@harborfinch.example", name: "Tax Person")

      %w[owner@harborfinch.example TAXPAYER@harborfinch.example].each do |email|
        expect { invite!(email: email) }.not_to change(User, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to eq("error" => neutral, "code" => "email_unavailable", "field_errors" => { "email" => neutral })
        expect(response.body).not_to include("Platform Owner", "Tax Person")
      end
    end

    it "names a deactivated client in this firm" do
      gone = create(:user, :with_client_assignment, role: :client, organization: organization, company: company,
        email: "former@harborfinch.example", name: "Former Manager", active: false)

      invite!(email: "former@harborfinch.example")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_in_use", "existing_user" => include("id" => gone.id, "name" => "Former Manager"))
    end
  end

  it "refuses a super admin on another firm's client" do
    super_admin = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_ci_super")

    expect { invite!(as: super_admin, company_id: other_firm_company.id) }.not_to change(User, :count)
    expect(response).to have_http_status(:forbidden), response.body
  end

  describe "demo and practice copies" do
    it "invites to a demo at its approved address, keeping the login on the demo" do
      demo = create_demo_company(organization: organization, name: "Harbor Finch Demo")

      invite!(company_id: demo.id, email: "maren@demo-mail.example")
      expect(response).to have_http_status(:created), response.body
      user = User.find(response.parsed_body.dig("data", "id"))
      expect(user).to have_attributes(role: "client", company_id: demo.id)
      expect(user.accessible_company_ids).to eq([ demo.id ])
      expect(DemoEmailApproval.where(company_id: demo.id).pluck(:email)).to include("maren@demo-mail.example")
    end

    it "makes a practice-only login for a sandbox copy" do
      sandbox = create(:company, organization: organization, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)

      invite!(company_id: sandbox.id, email: "practice@harborfinch.example")
      expect(response).to have_http_status(:created), response.body
      user = User.find(response.parsed_body.dig("data", "id"))
      expect(user).to have_attributes(company_id: sandbox.id, practice_company_id: sandbox.id)
    end

    it "refuses a test workspace that isn't a sandbox copy" do
      rehearsal = create(:company, organization: organization, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
      # A rehearsal copy needs a locked import to build; only its purpose matters here.
      rehearsal.update_columns(test_workspace_purpose: "training_replay")

      expect { invite!(company_id: rehearsal.id, email: "rehearsal@harborfinch.example") }.not_to change(User, :count)
      expect(response.status).to be_in([ 403, 422 ]), response.body
    end
  end
end
