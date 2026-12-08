# frozen_string_literal: true

require "rails_helper"

# Settings → Demo access and the User Management invite that approves a demo
# address. Only staff admins who manage users approve; live companies are
# unchanged.
RSpec.describe "Demo access", type: :request do
  let(:server_email) { "reviewer+manager@demo-mail.example" }
  let(:organization) { create(:organization) }
  let!(:live) { create(:company, organization: organization, name: "Live Client") }
  let!(:demo) { create_demo_company(organization: organization) }
  let!(:admin) { create(:user, company: live, organization: organization, role: "admin", name: "Avery Admin") }
  let!(:accountant) { create(:user, company: live, organization: organization, role: "accountant") }
  let(:other_org_demo) { create_demo_company(organization: create(:organization), name: "Elsewhere Demo", fixture_key: "elsewhere-demo") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = server_email
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow_any_instance_of(ClerkInvitationService).to receive(:configured?).and_return(false)
  end

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user) { User.find(user.id) }
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def invite_client(email, companies: [ demo ])
    post "/api/v1/admin/users", params: { user: { email: email, name: "Test Login", role: "client", company_ids: companies.map(&:id) } }, as: :json
  end

  def data
    response.parsed_body.fetch("data")
  end

  describe "User Management invite to a demo client" do
    before { sign_in(admin) }

    it "approves the typed address while the switch is off and records it" do
      invite_client("Fresh+Login@Example.org")

      expect(response).to have_http_status(:created), response.body
      login = User.find_by!(email: "Fresh+Login@Example.org")
      expect(login).to have_attributes(company_id: demo.id, role: "client")
      expect(DemoEmailApproval.find_by!(company_id: demo.id)).to have_attributes(email: "fresh+login@example.org", created_by_id: admin.id)
      expect(AuditLog.where(action: "demo_access#email_approved", company_id: demo.id, user_id: admin.id).count).to eq(1)
      expect(User.find(login.id).accessible_company_ids).to eq([ demo.id ])
    end

    it "keeps a pasted mailto link to the address alone" do
      invite_client("mailto:shimizutechnology+hf-emp10@gmail.com")

      expect(response).to have_http_status(:created), response.body
      expect(User.last.email).to eq("shimizutechnology+hf-emp10@gmail.com")
      expect(DemoEmailApproval.last.email).to eq("shimizutechnology+hf-emp10@gmail.com")
    end

    it "gives one error for an address that isn't valid, and approves nothing" do
      invite_client("not-an-email")

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq([ "Email is invalid" ])
      expect(DemoEmailApproval.count).to eq(0)
    end

    it "rejects an empty mailto link as a missing address instead of failing" do
      invite_client("mailto:")

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Email can't be blank")
      expect(DemoEmailApproval.count).to eq(0)
    end

    it "refuses an unlisted address with what to do while the switch is on" do
      DemoAccess.set_only_listed!(company: demo, value: true, actor: admin)
      invite_client("fresh@example.org")

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq([ "Email #{DemoAccess::NOT_APPROVED_MESSAGE}" ])
      expect(User.where(email: "fresh@example.org")).to be_empty
      expect(DemoEmailApproval.count).to eq(0)

      invite_client(server_email)
      expect(response).to have_http_status(:created), response.body
    end

    it "approves each demo a client is added to later" do
      catering = create_demo_company(organization: organization, name: "Harbor Finch Catering", fixture_key: "harbor-finch-catering")
      invite_client("fresh@example.org")
      login = User.find_by!(email: "fresh@example.org")

      patch "/api/v1/admin/users/#{login.id}", params: { user: { company_ids: [ demo.id, catering.id ] } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(DemoEmailApproval.where(email: "fresh@example.org").pluck(:company_id)).to contain_exactly(demo.id, catering.id)
      expect(User.find(login.id).accessible_company_ids).to contain_exactly(demo.id, catering.id)
    end

    it "changes nothing for a live client invite" do
      invite_client("owner@client.example", companies: [ live ])

      expect(response).to have_http_status(:created), response.body
      expect(DemoEmailApproval.count).to eq(0)
      expect(User.find_by!(email: "owner@client.example").accessible_company_ids).to eq([ live.id ])
    end

    it "never lets a demo login reach a live company" do
      invite_client("fresh@example.org", companies: [ demo, live ])

      expect(response).to have_http_status(:unprocessable_content)
      expect(User.where(email: "fresh@example.org")).to be_empty
      expect(DemoEmailApproval.count).to eq(0)
    end
  end

  # #874 time supervisors on a demo follow the client rules: a staff admin's
  # invite approves the address under the same switch, the login reaches only
  # demos that list it, the outbound guardrail applies, and the page counts it.
  describe "Roles & access invite of a demo time supervisor" do
    # Harbor Finch's shape: live companies with the kitchen flag.
    let!(:kitchen) { create_live_demo_company(organization: organization, name: "Harbor Finch Kitchen", fixture_key: "hf-kitchen-sup") }
    let!(:catering) { create_live_demo_company(organization: organization, name: "Harbor Finch Catering", fixture_key: "hf-catering-sup") }

    before do
      [ kitchen, catering ].each do |company|
        TenantScope.with_company(company.id) do
          ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
        end
      end
      sign_in(admin)
    end

    def invite_supervisor(email, companies: [ kitchen ])
      post "/api/v1/admin/users", params: { user: { email: email, name: "Sam Supervisor", role: "time_supervisor", company_ids: companies.map(&:id) } }, as: :json
    end

    it "approves the typed address for the kitchen and limits the login to demos that list it" do
      invite_supervisor("Sam+Demo@Example.org")

      expect(response).to have_http_status(:created), response.body
      supervisor = User.find_by!(email: "Sam+Demo@Example.org")
      expect(supervisor).to have_attributes(role: "time_supervisor", company_id: kitchen.id)
      expect(DemoEmailApproval.find_by!(company_id: kitchen.id)).to have_attributes(email: "sam+demo@example.org", source: "supervisor_invite", created_by_id: admin.id)
      expect(AuditLog.where(action: "demo_access#email_approved", company_id: kitchen.id).last.metadata).to include("source" => "supervisor_invite")
      expect(User.find(supervisor.id).payroll_access_allowed?).to be(true)

      # A second kitchen assignment that doesn't list the address stays closed.
      CompanyAssignment.create!(user: supervisor, company: catering, granted_by: admin)
      expect(User.find(supervisor.id).supervisor_company_ids).to eq([ kitchen.id ])
      expect(DemoAccess.summary(kitchen, viewer: admin)[:app_entries].sole).to include(email: "sam+demo@example.org", has_login: true)

      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_enabled?).and_return(true)
      expect(DemoOutbound.permit?(company: kitchen, email: supervisor.email, channel: "portal_notification")).to be(true)
      expect(DemoOutbound.permit?(company: catering, email: supervisor.email, channel: "portal_notification")).to be(false)

      DemoAccess.remove!(company: kitchen, approval_id: DemoEmailApproval.find_by!(company_id: kitchen.id).id, actor: admin)
      expect(User.find(supervisor.id).payroll_access_allowed?).to be(false)
      expect(DemoOutbound.permit?(company: kitchen, email: supervisor.email, channel: "portal_notification", user: supervisor)).to be(false)
    end

    it "refuses an unlisted address with what to do while the switch is on" do
      DemoAccess.set_only_listed!(company: kitchen, value: true, actor: admin)
      invite_supervisor("sam@example.org")

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq([ "Email #{DemoAccess::NOT_APPROVED_MESSAGE}" ])
      expect(User.where(email: "sam@example.org")).to be_empty
      expect(DemoEmailApproval.count).to eq(0)
    end

    it "never lets anyone but a staff admin approve a supervisor address" do
      expect { DemoAccess.authorize_invite!(company: kitchen, email: "sam@example.org", actor: accountant, source: "supervisor_invite") }
        .to raise_error(DemoAccess::NotApproved)
      expect(DemoEmailApproval.count).to eq(0)
    end
  end

  describe "the settings endpoints" do
    it "lists only demo companies the admin can open and the server list" do
      other_org_demo
      sign_in(admin)

      get "/api/v1/admin/demo_access"
      expect(response).to have_http_status(:ok), response.body
      expect(data["companies"].pluck("id")).to eq([ demo.id ])

      get "/api/v1/admin/demo_access/#{demo.id}"
      expect(response).to have_http_status(:ok)
      # The server list is private configuration: an organization admin sees only its size.
      expect(data).to include("only_listed_addresses" => false, "app_entries" => [], "server_entry_count" => 1, "server_entries" => [])

      [ live.id, other_org_demo.id ].each do |id|
        get "/api/v1/admin/demo_access/#{id}"
        expect(response).to have_http_status(:not_found)
      end
    end

    it "shows the server list's addresses to a platform admin" do
      sign_in(create(:user, role: "super_admin", organization: organization, company: live))
      get "/api/v1/admin/demo_access/#{demo.id}"
      expect(response).to have_http_status(:ok), response.body
      expect(data["server_entries"]).to eq([ { "email" => server_email, "has_login" => false } ])
    end

    it "adds, switches and removes, each audited" do
      sign_in(admin)

      post "/api/v1/admin/demo_access/#{demo.id}/emails", params: { email: " <Tester@Example.org> " }, as: :json
      expect(response).to have_http_status(:created), response.body
      entry = data["app_entries"].sole
      expect(entry).to include("email" => "tester@example.org", "source" => "admin_added", "added_by_name" => "Avery Admin")

      post "/api/v1/admin/demo_access/#{demo.id}/emails", params: { email: "not an email" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["errors"]).to eq([ "Email is invalid" ])

      patch "/api/v1/admin/demo_access/#{demo.id}", params: { only_listed_addresses: true }, as: :json
      expect(response).to have_http_status(:ok)
      expect(data["only_listed_addresses"]).to be(true)

      patch "/api/v1/admin/demo_access/#{demo.id}", params: { only_listed_addresses: "yes" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      delete "/api/v1/admin/demo_access/#{demo.id}/emails/#{entry['id']}"
      expect(response).to have_http_status(:ok)
      expect(data["app_entries"]).to be_empty

      delete "/api/v1/admin/demo_access/#{demo.id}/emails/#{entry['id']}"
      expect(response).to have_http_status(:not_found)
      delete "/api/v1/admin/demo_access/#{demo.id}/emails/99999999999999999999"
      expect(response).to have_http_status(:not_found)
      get "/api/v1/admin/demo_access/9999999999999999999"
      expect(response).to have_http_status(:not_found)

      expect(AuditLog.where(company_id: demo.id, user_id: admin.id).order(:id).pluck(:action))
        .to eq(%w[demo_access#email_approved demo_access#only_listed_changed demo_access#email_removed])
    end

    it "is closed to staff who can't manage users and to clients" do
      demo_manager = create(:user, company: demo, organization: organization, role: "client", email: server_email)
      CompanyAssignment.create!(user: demo_manager, company: demo)

      [ accountant, demo_manager ].each do |actor|
        sign_in(actor)
        get "/api/v1/admin/demo_access"
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/demo_access/#{demo.id}/emails", params: { email: "x@example.org" }, as: :json
        expect(response).to have_http_status(:forbidden)
      end
      expect(DemoEmailApproval.count).to eq(0)
    end
  end

  describe "policy" do
    it "maps the page to user management" do
      expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/demo_access", action_name: "create_email"))
        .to eq(:manage_organization)
    end

    it "lets only staff admins with access to the demo approve" do
      org_admin = create(:user, company: live, organization: organization, role: "org_admin")
      super_admin = create(:user, role: "super_admin")
      manager = create(:user, company: live, organization: organization, role: "manager")
      demo_client = create(:user, company: demo, organization: organization, role: "client", email: server_email)
      CompanyAssignment.create!(user: demo_client, company: demo)
      inactive = create(:user, company: live, organization: organization, role: "admin", active: false)

      expect(DemoAccess.approver?(admin, demo)).to be(true)
      expect(DemoAccess.approver?(org_admin, demo)).to be(true)
      expect(DemoAccess.approver?(super_admin, demo)).to be(true)
      [ accountant, manager, demo_client, inactive ].each { |actor| expect(DemoAccess.approver?(actor, demo)).to be(false) }
      expect(DemoAccess.approver?(admin, other_org_demo)).to be(false)
      expect(DemoAccess.approver?(admin, live)).to be(false)
    end
  end
end
