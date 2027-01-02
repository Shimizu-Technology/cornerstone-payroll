# frozen_string_literal: true

require "rails_helper"

# "Practice as" (docs/runbooks/PRACTICE_AS.md): who can start one, for whom and
# where, and everything that ends one on the next request.
RSpec.describe "Practice as sessions", type: :request do
  include PracticeSessionHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:session) { PracticeSession.order(:id).last }

  def refused_to_start(status: :forbidden)
    expect { yield }.not_to change(PracticeSession, :count)
    expect(response).to have_http_status(status), response.body
  end

  def client_home(pass, **options)
    get "/api/v1/client/dashboard_summary", headers: as_manager(pass, **options)
  end

  describe "starting" do
    it "hands over a pass once, keeps only its digest, and never the super admin's sign-in" do
      pass = practice_pass
      expect(pass).to match(PracticeSession::PASS_PATTERN)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to include("name" => "Marisol Example", "company_id" => demo.id, "company_name" => "Harbor Finch Kitchen",
        "employee_url" => nil)
      expect(session).to have_attributes(staff_user_id: root.id, target_user_id: manager.id, company_id: demo.id,
        token_digest: Digest::SHA256.hexdigest(pass))
      expect(session.expires_at - session.created_at).to eq(8.hours)
      expect(PracticeSession.connection.select_all("SELECT * FROM practice_sessions").to_json).not_to include(pass)
    end

    it "opens the employee app at the company's own address" do
      practice_pass(employee)
      expect(response.parsed_body).to include("name" => "Tomas Example", "employee_url" => employee_site)
      expect(session).to have_attributes(target_employee_id: employee.id, target_user_id: nil)
    end

    it "refuses a real company, a practice copy, an inactive demo and a closed firm" do
      refused_to_start { start_practice(headers: staff_headers(company: real_company)) }
      expect(response.parsed_body["code"]).to eq("practice_company_required")

      copy = create(:company, organization: organization, name: "Example Practice Copy", payroll_environment: "migration_rehearsal",
        migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox", migration_source_company: real_company)
      expect(copy).to be_practice_copy
      refused_to_start { start_practice(headers: staff_headers(company: copy)) }

      demo.update_columns(active: false)
      refused_to_start { start_practice }
      demo.update_columns(active: true)
      organization.update_columns(status: "inactive")
      start_practice
      expect(response).not_to have_http_status(:created)
      expect(PracticeSession.count).to eq(0)
    end

    it "refuses everyone but an active super admin with a second sign-in step" do
      %i[org_admin admin manager accountant].each do |role|
        staff = create(:user, role: role, organization: organization, company: demo, clerk_id: "user_practice_staff_#{role}")
        CompanyAssignment.create!(user: staff, company: demo)
        refused_to_start { start_practice(headers: staff_headers(staff)) }
      end
      refused_to_start { start_practice(headers: staff_headers(manager)) }
      refused_to_start { start_practice(headers: staff_headers(worker, azp: employee_site).merge("Origin" => employee_site)) }

      ENV["REQUIRE_MFA"] = "false"
      refused_to_start { start_practice(headers: staff_headers(fva: [ 0, -1 ], two_factor_enabled: false)) }
      refused_to_start { start_practice(headers: staff_headers(fva: [ 0, -1 ])) }

      root.update_columns(active: false)
      start_practice
      expect(response).not_to have_http_status(:created)
      expect(PracticeSession.count).to eq(0)
    end

    it "refuses from Clerk's Sign in as, from View as, and from another practice session" do
      refused_to_start { start_practice(headers: staff_headers(act: { "sub" => "user_support" })) }

      root.update!(view_as_allowed: true)
      post "/api/v1/auth/view_as", params: { target_type: "client", target_id: manager.id, reason: "Look" }, as: :json,
        headers: staff_headers(fva: [ 0, 0 ])
      viewing = response.parsed_body.fetch("token")
      refused_to_start { start_practice(headers: staff_headers.merge(ViewAsGrant::HEADER => viewing)) }

      pass = practice_pass
      refused_to_start(status: :unauthorized) { start_practice(headers: as_manager(pass)) }
      get "/api/v1/auth/practice_session/targets", headers: as_manager(pass)
      expect_practice_over
    end

    it "is unavailable in production unless the company guard raises and the sign-in origins are set" do
      allow(Rails.env).to receive(:production?).and_return(true)
      allow(RlsContextGuard).to receive(:mode).and_return("log")
      expect(PracticeSession.ready?).to be(false)
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      stub_const("ENV", ENV.to_h.merge("CLERK_AUTHORIZED_PARTIES" => ""))
      expect(PracticeSession.ready?).to be(false)
      stub_const("ENV", ENV.to_h.merge("CLERK_AUTHORIZED_PARTIES" => PracticeSessionHelpers::STAFF_ORIGIN))
      expect(PracticeSession.ready?).to be(true)
      allow(Rails.env).to receive(:production?).and_call_original
    end
  end

  describe "who can be practiced as" do
    def person(name)
      get "/api/v1/auth/practice_session/targets", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.values_at("managers", "employees", "contractors").flatten.find { |row| row["name"] == name }
    end

    def expect_held_back(target, name)
      expect(person(name)).to include("available" => false, "reason" => PracticePeople::REACHES_MORE)
      refused_to_start(status: :unprocessable_content) { start_practice(target) }
    end

    it "groups managers, employees and contractors, and says who has no login yet" do
      cook = create(:employee, company: demo, department: nil, first_name: "Ines", last_name: "Nologin")
      create(:employee, company: real_company, first_name: "Real", last_name: "Worker")
      get "/api/v1/auth/practice_session/targets", headers: staff_headers
      body = response.parsed_body
      expect(body["company"]).to eq("id" => demo.id, "name" => "Harbor Finch Kitchen")
      expect(body["managers"]).to eq([ { "id" => manager.id.to_s, "type" => "client", "name" => "Marisol Example", "detail" => "Manager",
        "available" => true, "reason" => nil } ])
      expect(body["employees"]).to eq([ { "id" => cook.id.to_s, "type" => "employee", "name" => "Ines Nologin", "detail" => nil,
        "available" => false, "reason" => "No login yet" } ])
      expect(body["contractors"].map { |row| row.slice("name", "available") }).to eq([ { "name" => "Tomas Example", "available" => true } ])
      expect(response.body).not_to include("Real Worker", "example.test")

      refused_to_start(status: :unprocessable_content) { start_practice(cook) }
    end

    it "never offers staff, supervisors, or anyone from another company" do
      supervisor = create(:user, role: :time_supervisor, organization: organization, company: demo, clerk_id: "user_practice_super",
        email: "sam@example.test")
      stranger = create(:user, :with_client_assignment, role: :client, organization: organization, company: real_company)
      other_worker = create(:employee, company: real_company)
      [ supervisor, root, stranger, other_worker ].each do |target|
        refused_to_start(status: :unprocessable_content) { start_practice(target) }
      end
    end

    it "holds back a manager who can also reach a real company" do
      CompanyAssignment.new(user: manager, company: real_company).tap { |row| row.save!(validate: false) }
      expect_held_back(manager, "Marisol Example")
    end

    it "holds back a worker with a second job at a real company, even an unclaimed invitation" do
      other = create(:employee, company: real_company, first_name: "Tomas", last_name: "Elsewhere", email: "tomas@example.test")
      invitation = EmployeeAccountLink.create!(company: real_company, employee: other, status: "invited")
      expect_held_back(employee, "Tomas Example")
      invitation.update_columns(status: "revoked")
      expect(person("Tomas Example")).to include("available" => true)
    end

    it "holds back anyone linked to a Tax client, live or only invited" do
      expect(LoginReach).to receive(:tax_link_user_ids).at_least(:twice).and_return({ organization.id => [ manager.id ] })
      expect_held_back(manager, "Marisol Example")
    end
  end

  describe "while it runs" do
    let!(:pass) { practice_pass }

    it "signs in as the person, with their role and company, and no sign-in of theirs is recorded" do
      client_home(pass)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      get "/api/v1/auth/me", headers: as_manager(pass)
      expect(response.parsed_body["user"]).to include("id" => manager.id, "role" => "client")
      expect(response.parsed_body).to include("mfa_verified" => true)
      expect(manager.reload).to have_attributes(last_active_at: nil)
      get "/api/v1/auth/practice_session", headers: as_manager(pass)
      expect(response.parsed_body).to include("name" => "Marisol Example", "company_name" => "Harbor Finch Kitchen")
    end

    it "stops on the next request once any one rule no longer holds" do
      undo = lambda do |record, change|
        before = record.attributes.slice(*change.keys.map(&:to_s))
        client_home(pass)
        expect(response).to have_http_status(:ok), "before #{change}: #{response.body}"
        record.update_columns(change)
        client_home(pass)
        expect_practice_over
        record.update_columns(before)
      end
      undo.call(root, active: false)
      undo.call(root, role: "org_admin")
      undo.call(demo, active: false)
      undo.call(organization, status: "inactive")
      undo.call(manager, active: false)
      undo.call(manager, role: "manager")
      undo.call(manager, company_id: real_company.id)
      undo.call(manager, clerk_id: "pending_abc")
      undo.call(session, ended_at: Time.current)
      client_home(pass)
      expect(response).to have_http_status(:ok)
    end

    it "stops once the person gains access to a real company, which the login rules already refuse" do
      expect(CompanyAssignment.new(user: manager, company: real_company)).not_to be_valid
      assignment = CompanyAssignment.new(user: manager, company: real_company).tap { |row| row.save!(validate: false) }
      client_home(pass)
      expect_practice_over
      assignment.destroy!
      client_home(pass)
      expect(response).to have_http_status(:ok)
    end

    it "stops if the company were ever not a demo, which the database itself forbids" do
      expect { ActiveRecord::Base.transaction(requires_new: true) { demo.update_columns(demo: false) } }
        .to raise_error(ActiveRecord::StatementInvalid, /demo/)

      ActiveRecord::Base.connection.execute("ALTER TABLE companies DISABLE TRIGGER USER")
      demo.update_columns(demo: false)
      client_home(pass)
      expect_practice_over
    end

    it "runs out after 8 hours, and the database won't hold a longer one" do
      travel(8.hours - 1.minute) { client_home(pass); expect(response).to have_http_status(:ok), response.body }
      travel(8.hours + 1.second) { client_home(pass); expect_practice_over }
      expect { ActiveRecord::Base.transaction(requires_new: true) { session.update_columns(expires_at: session.created_at + 9.hours) } }
        .to raise_error(ActiveRecord::StatementInvalid, /practice_sessions_max_lifetime/)
    end

    it "ends when stopped, once, and can't be used again" do
      expect { 2.times { delete "/api/v1/auth/practice_session", headers: as_manager(pass) } }
        .to change { AuditLog.where(action: "practice_session#ended").count }.by(1)
      expect_practice_over
      client_home(pass)
      expect_practice_over
    end

    it "works only from the staff site's own address" do
      [ nil, "https://evil.example.test", employee_site, "#{PracticeSessionHelpers::STAFF_ORIGIN}.evil.test" ].each do |origin|
        client_home(pass, origin: origin)
        expect_practice_over
      end
    end

    it "never answers for another company" do
      client_home(pass, company: real_company)
      expect(response.status).to be_in([ 403, 404 ]), response.body
      expect(response.body).not_to include(real_company.name)
      get "/api/v1/companies", headers: as_manager(pass, company: real_company)
      expect(response.body).not_to include(real_company.name)
    end

    it "is refused for a malformed or unknown pass, and never falls back to anyone" do
      [ "practice_", "practice_#{'a' * 43}", "#{pass}x", pass.sub("practice_", "practice_ "), pass.upcase ].each do |wrong|
        client_home(wrong)
        expect(response).to have_http_status(:unauthorized), wrong
      end
    end

    it "is refused when a View as header rides along" do
      get "/api/v1/client/dashboard_summary", headers: as_manager(pass).merge(ViewAsGrant::HEADER => "a" * 43)
      expect(response.status).to be_in([ 401, 403, 404 ])
      expect(response.body).not_to include("Harbor Finch")
    end

    it "is refused on organization-wide and admin work, whoever the person is" do
      [ [ :get, "/api/v1/admin/users" ], [ :get, "/api/v1/admin/companies" ], [ :get, "/api/v1/admin/pay_periods" ],
        [ :get, "/api/v1/admin/demo_access" ], [ :post, "/api/v1/auth/view_as" ], [ :post, "/api/v1/cable_ticket" ] ].each do |verb, path|
        public_send(verb, path, headers: as_manager(pass))
        expect(response).to have_http_status(:unauthorized), "#{path} #{response.status}"
      end
    end

    it "keeps a view-only client view only" do
      manager.update!(client_access_level: "viewer")
      post "/api/v1/client/departments", params: { department: { name: "Bakery" } }, headers: as_manager(pass), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("client_view_only")
    end
  end

  describe "in the employee app" do
    let!(:pass) { practice_pass(employee) }

    it "opens the worker's own app, only from the company's own address, and only their own link" do
      get "/api/v1/employee/context", headers: as_worker(pass)
      expect(response).to have_http_status(:ok), response.body
      expect(response.body).to include("Tomas")
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      get "/api/v1/employee/context", headers: as_worker(pass, origin: PracticeSessionHelpers::STAFF_ORIGIN)
      expect_practice_over

      other = create(:employee, company: real_company)
      other_link = EmployeeAccountLink.create!(company: real_company, employee: other, status: "active",
        user: create(:user, role: :portal_employee, company: real_company, organization: organization))
      get "/api/v1/employee/context", headers: as_worker(pass, link_id: other_link.id)
      expect(response).to have_http_status(:not_found)
    end

    it "can't be used on the client site, nor a client's in the employee app" do
      client_home(pass)
      expect_practice_over
      client_home(pass, origin: employee_site)
      expect_practice_over
      get "/api/v1/employee/context", headers: as_worker(practice_pass(manager))
      expect_practice_over
    end

    it "stops when the worker's link closes" do
      link.update_columns(status: "revoked")
      get "/api/v1/employee/context", headers: as_worker(pass)
      expect_practice_over
    end

    it "won't change the person's email, phone or sign-in, and never writes to Clerk" do
      [ [ :post, "/api/v1/employee/profile/email", { email: "new@example.test" } ],
        [ :patch, "/api/v1/employee/profile/phone", { phone: "6715550100" } ] ].each do |verb, path, body|
        public_send(verb, path, params: body, headers: as_worker(pass), as: :json)
        expect(response).to have_http_status(:forbidden), response.body
        expect(response.parsed_body).to eq("error" => PracticeSession::SIGN_IN_MESSAGE, "code" => "practice_sign_in_change")
      end
      expect(employee.reload.email).to eq("tomas@example.test")

      allow(ClerkInvitationService).to receive(:new).and_call_original
      expect(Net::HTTP).not_to receive(:start)
      expect(Net::HTTP).not_to receive(:new)
      Current.set(practice_session: session) do
        service = ClerkInvitationService.new
        allow(service).to receive(:configured?).and_return(true)
        expect { service.send(:request_json, "/users/user_practice_worker", Net::HTTP::Patch, {}) }
          .to raise_error(PracticeSession::SignInChangeRefused)
      end
    end
  end

  it "refuses the in-person W-4 handoff, which would end a real sign-in" do
    pass = practice_pass
    path = Rails.application.routes.routes.find { |route|
      route.defaults.values_at(:controller, :action) == [ "api/v1/client/employee_w4_assisted_sessions", "create" ]
    }.path.spec.to_s.delete_suffix("(.:format)").gsub(/:\w+/, employee.id.to_s)
    post path, headers: as_manager(pass), as: :json
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body["error"]).to eq(PracticePassSignIn::ASSISTED_W4_MESSAGE)
  end
end
