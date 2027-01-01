# frozen_string_literal: true

require "rails_helper"

# p3.07 (#880): a worker emails one of their own pay stubs to their own
# verified address; a kiosk-only worker asks for one at the time clock; staff,
# or a time supervisor for their own review groups, send a link to the
# worker's address on file or dismiss the request with a reason. Senders see
# names, pay dates and delivery counts only: never pay, a rate, a PDF, the
# link or the address. Demo-only, behind the phone clock switch.
RSpec.describe "Worker statements and supervisor delivery", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Stub Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "stub-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "stub-demo" })
  end

  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_stub_admin") }
  let(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_stub_accountant") }
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.stub@demo-stub.example", clerk_id: "user_stub_supervisor")
  end

  let(:employee_a) do
    create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", email: "ana.stub@demo-stub.example",
      email_verified_at: 1.day.ago)
  end
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", email: "ben.stub@demo-stub.example") }
  # Kiosk-only: no employee app login. Staff keep the address on file.
  let(:employee_k) { create(:employee, company: company, department: nil, first_name: "Kai", last_name: "Reyes", email: "kai.stub@demo-stub.example") }
  let(:employee_s) { create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor", email: "sam.stub@demo-stub.example") }

  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.stub@demo-stub.example", clerk_id: "user_stub_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.stub@demo-stub.example", clerk_id: "user_stub_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }
  let!(:link_s) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: employee_s, status: "active") }

  let(:start_time) { Time.find_zone("Pacific/Guam").local(2026, 12, 8, 9, 0, 0) }
  let(:stored) { {} }
  let(:storage) { instance_double(R2StorageService) }
  let(:allow_listed) { %w[ana ben kai sam].map { |name| "#{name}.stub@demo-stub.example" } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = allow_listed.join(",")
    travel_to(start_time)
    with_portal_email { example.run }
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_stubs_app!(company)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:download) { |key| stored[key] }

    auth = ->(_locked) { admin }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: admin)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Harbor Yard", code: "HY" }, authorize: auth)[:id]
      @north = assignments.create_review_group!(company: company, params: { name: "North", code: "N" }, authorize: auth)[:id]
      @south = assignments.create_review_group!(company: company, params: { name: "South", code: "S" }, authorize: auth)[:id]
      { employee_a => @north, employee_k => @north, employee_s => @north, employee_b => @south }.each do |employee, group|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site ], primary_site_id: @site, review_group_id: group }, authorize: auth)
      end
      assignments.assign_reviewer!(company: company, review_group_id: @north, user_id: supervisor.id, authorize: auth)

      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
      kiosk = Timekeeping::Kiosk.new
      { employee_a => [ "1101", "2468" ], employee_b => [ "1102", "1357" ], employee_k => [ "1103", "8642" ] }.each do |employee, (code, pin)|
        kiosk.configure_worker_credential!(company: company, employee_id: employee.id, worker_code: code, pin: pin, authorize: auth)
      end
    end
  end

  def enable_stubs_app!(target)
    target.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true,
      options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "stubs" => true } } }
    )
    activate_employee_app!(target)
  end

  def post_stub!(employee, pay_date, net: BigDecimal("1234.56"))
    period = create(:pay_period, :committed, company: employee.company, start_date: pay_date - 13, end_date: pay_date - 6,
      pay_date: pay_date, committed_at: pay_date.to_time - 2.days)
    item = create(:payroll_item, pay_period: period, employee: employee, gross_pay: net + 400, net_pay: net, hours_worked: 80,
      pay_rate: BigDecimal("23.45"), payment_delivery_method: "direct_deposit")
    bytes = "%PDF-1.4 stub #{item.id}"
    key = "employee_documents/test/#{item.id}-1.pdf"
    stored[key] = bytes.b
    EmployeeDocument.create!(company_id: employee.company_id, payroll_item: item, revision: 1, status: "posted",
      storage_key: key, sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current, payment_line: "Direct deposit")
  end

  def staff_headers(user = admin, **token)
    bearer(user.clerk_id, **token).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def supervisor_headers(**token)
    bearer(supervisor.clerk_id, **token).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def worker_headers(user, link, **token)
    bearer(user.clerk_id, **token).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def email_own(statement_id, user: worker_a, link: link_a, **token)
    post "/api/v1/employee/statement_email", params: { statement_id: statement_id }.to_json, headers: worker_headers(user, link, **token)
    response
  end

  def deliver(base, employee, headers:, **body)
    post "#{base}/workers/#{employee.id}/deliver", params: body.to_json, headers: headers
    response
  end

  def pair_kiosk!
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site, name: "Front tablet" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("device_token")
  end

  def kiosk_session!(device_token, code, pin)
    post "/api/v1/kiosk/sessions", params: { worker_code: code, pin: pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("session_token")
  end

  def kiosk_request(device_token, session_token, body = {})
    post "/api/v1/kiosk/statement_requests", params: body.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token, "X-Kiosk-Session-Token" => session_token }
    response
  end

  def link_post(action, token)
    post "/api/v1/public/statement_links/#{action}", params: { token: token }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "HTTP_USER_AGENT" => "RSpec/3.0 (link-spec)" }
    response
  end

  def emailed_token(email = captured_portal_emails.last)
    email.fetch(:text)[%r{/pay-stub#link=([A-Za-z0-9_-]{43})}, 1]
  end

  def links
    TenantScope.with_company(company.id) { WorkerStatementLink.where(company_id: company.id).order(:id).to_a }
  end

  def audits(prefix)
    TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id).where("action LIKE ?", "#{prefix}%").order(:id).to_a }
  end

  # Nothing a supervisor could learn pay or reach the stub with.
  def expect_blind!(text, *secrets)
    expect(text).not_to match(/net_pay|gross_pay|pay_rate|hourly|deduction|withholding|tax|amount|\bpdf\b|token|url|https?:|email"\s*:/i)
    expect(text).not_to include("1234.56", "1,234.56", "1634.56", "23.45", "%PDF")
    expect(text).not_to match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[a-z]{2,}/)
    secrets.compact.each { |secret| expect(text).not_to include(secret) }
  end

  describe "a worker emailing their own pay stub" do
    let!(:stub_a) { post_stub!(employee_a, Date.new(2026, 11, 27)) }
    let!(:stub_b) { post_stub!(employee_b, Date.new(2026, 11, 27)) }

    it "offers email-to-self in the app context and sends a working, limited link only to the verified address" do
      get "/api/v1/employee/context", headers: worker_headers(worker_a, link_a)
      expect(response.parsed_body.dig("features", "statement_email")).to be(true)

      expect(email_own(stub_a.id.to_s)).to have_http_status(:created), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body.fetch("link")).to include("statement_id" => stub_a.id.to_s, "pay_date" => "2026-11-27",
        "origin" => "self", "email_status" => "captured", "state" => "active", "max_uses" => 3, "uses_left" => 3)
      expect(response.body).not_to include("ana.stub@", "1234.56")

      email = captured_portal_emails.last
      expect(email.fetch(:to)).to eq([ "ana.stub@demo-stub.example" ])
      expect(email.fetch(:subject)).to start_with("[Demo] Your pay stub for November 27, 2026")
      expect("#{email[:text]}#{email[:html]}").not_to include("1234.56", "1,234.56")
      token = emailed_token(email)
      expect(email.fetch(:text)).to include("https://stub-demo.")

      link = links.last
      expect(link.token_digest).to eq(Digest::SHA256.hexdigest(token))
      expect(link.attributes.values.map(&:to_s)).not_to include(token, "ana.stub@demo-stub.example")
      audit_text = audits("worker_statement#").map { |row| row.metadata.to_json }.join
      expect(audit_text).not_to include(token, "ana.stub@demo-stub.example")
      expect(audits("worker_statement#").map(&:action)).to eq(%w[worker_statement#link_created worker_statement#link_sent])

      expect(link_post("lookup", token)).to have_http_status(:ok)
      expect(response.parsed_body).to include("state" => "active", "employer" => "Stub Demo Co", "first_name" => "Ana",
        "pay_date" => "2026-11-27", "uses_left" => 3)
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")

      3.times do
        expect(link_post("download", token)).to have_http_status(:ok)
        expect(response.body).to eq("%PDF-1.4 stub #{stub_a.payroll_item_id}")
        expect(response.headers["Content-Disposition"]).to include("pay-stub-2026-11-27.pdf")
      end
      expect(link_post("download", token)).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("link_used_up")
      used_up_body = link_post("lookup", token).parsed_body
      expect(used_up_body).to include("state" => "used_up", "uses_left" => 0)
      expect(used_up_body.keys).not_to include("employer", "first_name", "pay_date", "period_start", "period_end", "expires_at")
      expect(audits("worker_statement#link_downloaded").size).to eq(3)
      denied = audits("worker_statement#link_denied")
      expect(denied.map { |row| row.metadata["reason"] }).to eq(%w[used_up used_up])
      expect(denied.map(&:ip_address)).to all(be_present)
      expect(denied.map(&:user_agent)).to all(be_present)
    end

    it "gives a download use back when anything after reserving it fails, the audit write included" do
      email_own(stub_a.id.to_s)
      link = links.last
      access = WorkerStatements::LinkAccess.new(link_id: link.id)
      uses = -> { TenantScope.with_company(company.id) { WorkerStatementLink.find(link.id).use_count } }
      expect(uses.call).to eq(0)

      allow(AuditLog).to receive(:record!).and_wrap_original do |original, **args|
        raise ActiveRecord::StatementInvalid, "audit store down" if args[:action] == WorkerStatements::LinkAccess::DOWNLOAD_ACTION

        original.call(**args)
      end
      2.times do
        expect { TenantScope.with_company(company.id) { access.download! } }.to raise_error(ActiveRecord::StatementInvalid, /audit store down/)
      end
      expect(uses.call).to eq(0)

      allow(AuditLog).to receive(:record!).and_call_original
      expect(TenantScope.with_company(company.id) { access.download! }.fetch(:body)).to start_with("%PDF")
      expect(uses.call).to eq(1)
    end

    it "never sends a coworker's stub, an unknown one, or to an unverified address" do
      expect(email_own(stub_b.id.to_s)).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("statement_not_found")
      expect(email_own("qb-999")).to have_http_status(:not_found)
      expect(email_own("../#{stub_a.id}")).to have_http_status(:unprocessable_entity)

      post "/api/v1/employee/statement_email", params: { statement_id: stub_a.id.to_s, employee_id: employee_b.id }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
      expect(captured_portal_emails.last.fetch(:to)).to eq([ "ana.stub@demo-stub.example" ])

      TenantScope.with_company(company.id) { employee_b.update_columns(email_verified_at: nil) }
      expect(email_own(stub_b.id.to_s, user: worker_b, link: link_b)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("statement_email_unconfirmed")
      TenantScope.with_company(company.id) { employee_b.update_columns(email: nil) }
      expect(email_own(stub_b.id.to_s, user: worker_b, link: link_b)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("no_email_on_file")
      expect(links.map(&:employee_id)).to eq([ employee_a.id ])
    end

    it "caps sends per stub and per day, counted from saved links" do
      3.times { expect(email_own(stub_a.id.to_s)).to have_http_status(:created) }
      expect(email_own(stub_a.id.to_s)).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("statement_send_limited")
      expect(response.headers["Retry-After"].to_i).to be_between(1, 86_400)

      others = [ Date.new(2026, 11, 13), Date.new(2026, 10, 30) ].map { |date| post_stub!(employee_a, date) }
      expect(email_own(others.first.id.to_s)).to have_http_status(:created)
      expect(email_own(others.last.id.to_s)).to have_http_status(:created)
      expect(email_own(post_stub!(employee_a, Date.new(2026, 10, 16)).id.to_s)).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("error")).to include("5 pay stubs in the last 24 hours")

      travel 1.day + 1.minute
      expect(email_own(stub_a.id.to_s)).to have_http_status(:created)
    end

    it "lets a link expire and stops it for a worker who has left" do
      email_own(stub_a.id.to_s)
      token = emailed_token
      travel WorkerStatements::LINK_TTL + 1.minute
      expect(link_post("lookup", token).parsed_body).to include("state" => "expired", "uses_left" => 0)
      expect(link_post("download", token)).to have_http_status(:gone)

      travel_back
      travel_to(start_time)
      email_own(stub_a.id.to_s)
      fresh = emailed_token
      TenantScope.with_company(company.id) { employee_a.update_columns(termination_date: Date.new(2026, 12, 1)) }
      inactive_body = link_post("lookup", fresh).parsed_body
      expect(inactive_body).to include("state" => "inactive", "uses_left" => 0)
      expect(inactive_body.keys).not_to include("employer", "first_name", "pay_date", "expires_at")
      expect(link_post("download", fresh)).to have_http_status(:gone)
      expect(link_post("lookup", "x" * 43)).to have_http_status(:not_found)
      expect(link_post("lookup", nil)).to have_http_status(:not_found)
    end

    it "shows a link whose pay stub is withdrawn, or isn't the worker's, as inactive on its page and on download, naming nothing" do
      inactive_keys = %w[state message uses_left]
      email_own(stub_a.id.to_s)
      withdrawn = emailed_token
      TenantScope.with_company(company.id) { stub_a.payroll_item.pay_period.update_columns(correction_status: "voided") }
      body = link_post("lookup", withdrawn).parsed_body
      expect(body).to include("state" => "inactive", "uses_left" => 0)
      expect(body.keys).to match_array(inactive_keys)
      expect(link_post("download", withdrawn)).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("link_statement_unavailable")
      expect(audits("worker_statement#link_denied").map { |audit| audit.metadata["reason"] }).to include("statement_unavailable")
      TenantScope.with_company(company.id) { stub_a.payroll_item.pay_period.update_columns(correction_status: nil) }

      email_own(stub_a.id.to_s)
      wrong_worker = emailed_token
      TenantScope.with_company(company.id) { links.last.update_columns(employee_id: employee_k.id) }
      body = link_post("lookup", wrong_worker).parsed_body
      expect(body).to include("state" => "inactive", "uses_left" => 0)
      expect(body.keys).to match_array(inactive_keys)
      expect(link_post("download", wrong_worker)).to have_http_status(:gone)
      expect(TenantScope.with_company(company.id) { links.last.reload.use_count }).to eq(0)
    end

    it "refuses a Clerk sign-in-as session and an address outside the demo allow-list" do
      expect(email_own(stub_a.id.to_s, act: { sub: admin.clerk_id })).to have_http_status(:not_found)

      # The login stays allow-listed; the address on file isn't.
      TenantScope.with_company(company.id) { employee_a.update_columns(email: "ana.home@elsewhere.example") }
      expect(email_own(stub_a.id.to_s)).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("recipient_not_allowed")
      expect(captured_portal_emails).to be_empty
      expect(links).to be_empty
    end

    it "cancels the link when the email fails, so it never works" do
      allow(PortalNotifications::Transport).to receive(:deliver).and_raise(Timeout::Error)
      expect(email_own(stub_a.id.to_s)).to have_http_status(:bad_gateway)
      expect(links.map(&:email_status)).to eq([ "failed" ])
      expect(audits("worker_statement#link_failed").first.metadata).to include("error_class" => "Timeout::Error")
    end

    it "serves the current PDF revision even when the stub was reissued after the link was sent" do
      # Send a link pointing to rev-1, then post a replacement PDF (rev-2).
      email_own(stub_a.id.to_s)
      emitted_token = emailed_token

      # Simulate reissue: mark rev-1 as replaced and create rev-2 for the same payroll_item.
      new_bytes = "%PDF-1.4 reissued #{stub_a.payroll_item_id}"
      new_key = "employee_documents/test/#{stub_a.payroll_item_id}-2.pdf"
      stored[new_key] = new_bytes.b
      TenantScope.with_company(company.id) do
        stub_a.update_columns(status: "replaced")
        EmployeeDocument.create!(
          company_id: company.id, payroll_item_id: stub_a.payroll_item_id,
          replaces_document_id: stub_a.id, corrected: true, revision: 2, status: "posted",
          storage_key: new_key, sha256: Digest::SHA256.hexdigest(new_bytes),
          posted_at: Time.current, payment_line: "Direct deposit"
        )
      end

      expect(link_post("download", emitted_token)).to have_http_status(:ok)
      expect(response.body).to eq(new_bytes)
    end
  end

  describe "a kiosk-only worker asking at the time clock" do
    let!(:stub_k) { post_stub!(employee_k, Date.new(2026, 11, 27)) }

    it "records one request with nothing about pay on the shared screen, and protects against repeats" do
      device = pair_kiosk!
      session = kiosk_session!(device, "1103", "8642")
      expect(response.parsed_body.dig("worker", "pay_stub_requests")).to be(true)

      expect(kiosk_request(device, session)).to have_http_status(:created)
      expect(response.parsed_body).to eq("status" => "requested", "message" => "Your request was sent to the office.")
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(kiosk_request(device, session)).to have_http_status(:ok)
      expect(response.parsed_body.fetch("status")).to eq("already_requested")
      expect(response.body).not_to match(/1234|2026-11|kai\.stub|@/)

      expect(kiosk_request(device, session, employee_id: employee_b.id)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("forbidden_kiosk_identifiers")

      requests = TenantScope.with_company(company.id) { WorkerStatementRequest.where(company_id: company.id).to_a }
      expect(requests.map { |row| [ row.employee_id, row.status, row.source ] }).to eq([ [ employee_k.id, "open", "kiosk" ] ])
      audit = audits("timekeeping_kiosk#statement_requested").sole
      expect(audit).to have_attributes(actor_type: "kiosk", ip_address: "127.0.0.1")
      expect(audit.metadata).to include("employee_id" => employee_k.id, "request_id" => requests.first.id)
    end

    it "limits requests per day and needs a live worker session" do
      device = pair_kiosk!
      expect(kiosk_request(device, "not-a-session")).to have_http_status(:unauthorized)

      3.times do |index|
        session = kiosk_session!(device, "1103", "8642")
        expect(kiosk_request(device, session)).to have_http_status(:created)
        post "/api/v1/admin/timekeeping_statements/requests/#{WorkerStatementRequest.unscoped.order(:id).last.id}/dismiss",
          params: { reason: "Handed a paper copy #{index}" }.to_json, headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
      end
      session = kiosk_session!(device, "1103", "8642")
      expect(kiosk_request(device, session)).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("statement_send_limited")
    end
  end

  describe "staff" do
    let!(:stub_k) { post_stub!(employee_k, Date.new(2026, 11, 27)) }

    def open_kiosk_request!
      device = pair_kiosk!
      kiosk_request(device, kiosk_session!(device, "1103", "8642"))
      TenantScope.with_company(company.id) { WorkerStatementRequest.open.find_by!(employee_id: employee_k.id) }
    end

    it "see the alert, fulfil the request to the address on file, and see only blind facts" do
      request_row = open_kiosk_request!
      get "/api/v1/admin/timekeeping_statements", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body).to include("scope" => "company", "open_request_count" => 1)
      expect(body.fetch("requests").sole).to include("id" => request_row.id.to_s, "full_name" => "Kai Reyes", "source" => "kiosk", "asked_for" => "latest")
      kai = body.fetch("workers").find { |row| row["employee_id"] == employee_k.id.to_s }
      expect(kai).to include("email_on_file" => true, "open_request_id" => request_row.id.to_s)
      expect_blind!(response.body)

      get "/api/v1/admin/timekeeping_statements/workers/#{employee_k.id}", headers: staff_headers
      expect(response.parsed_body.fetch("statements").sole).to include("id" => stub_k.id.to_s, "pay_date" => "2026-11-27",
        "sent_today" => 0, "can_send" => true)
      expect_blind!(response.body)

      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: staff_headers,
        request_id: request_row.id.to_s, email: "attacker@evil.example")).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("request", "status")).to eq("fulfilled")
      expect(response.parsed_body.dig("link", "origin")).to eq("staff")
      expect_blind!(response.body, emailed_token)
      expect(captured_portal_emails.map { |email| email.fetch(:to) }).to eq([ [ "kai.stub@demo-stub.example" ] ])

      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: staff_headers,
        request_id: request_row.id.to_s)).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("request_closed")
    end

    it "dismiss a request only with a reason, audited with who and why" do
      request_row = open_kiosk_request!
      path = "/api/v1/admin/timekeeping_statements/requests/#{request_row.id}/dismiss"
      post path, params: { reason: "   " }.to_json, headers: staff_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("reason_required")

      post path, params: { reason: "Gave Kai a printed copy" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("request", "status")).to eq("dismissed")
      audit = audits("worker_statement#request_dismissed").sole
      expect(audit.user_id).to eq(admin.id)
      expect(audit.metadata).to include("reason" => "Gave Kai a printed copy", "actor_scope" => "staff", "employee_id" => employee_k.id)
      row = TenantScope.with_company(company.id) { request_row.reload }
      expect([ row.resolved_by_user_id, row.resolution_reason, row.resolved_at ]).to eq([ admin.id, "Gave Kai a printed copy", Time.current ])

      post path, params: { reason: "Again" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:conflict)
    end

    it "lists every current worker whether or not they are assigned, but never the viewer's own record" do
      unassigned = create(:employee, company: company, department: nil, first_name: "Una", last_name: "Wells", email: "una.stub@demo-stub.example")
      own = create(:employee, company: company, department: nil, first_name: "Rosa", last_name: "Admin", email: "rosa.stub@demo-stub.example")
      EmployeeAccountLink.create!(user: admin, company: company, employee: own, status: "active")

      get "/api/v1/admin/timekeeping_statements", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      names = response.parsed_body.fetch("workers").map { |row| row["full_name"] }
      expect(names).to include("Una Wells", "Ana Cruz", "Ben Santos", "Kai Reyes", "Sam Supervisor")
      expect(names).not_to include("Rosa Admin")

      # The direct endpoint agrees, and a supervisor's list still needs an assignment in their groups.
      get "/api/v1/admin/timekeeping_statements/workers/#{unassigned.id}", headers: staff_headers
      expect(response).to have_http_status(:ok)
      get "/api/v1/supervisor/statements", headers: supervisor_headers
      expect(response.parsed_body.fetch("workers").map { |row| row["full_name"] }).not_to include("Una Wells")
    end

    it "shows only emails that went out, while failed attempts still count toward the daily limit" do
      attributes = lambda do |status, ref_suffix|
        {
          company_id: company.id, employee_id: employee_k.id, origin: "staff", sent_by_user_id: admin.id, statement_ref: stub_k.id.to_s,
          pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: ref_suffix * 64, expires_at: 1.day.from_now,
          max_uses: 3, email_status: status, emailed_at: (Time.current if %w[sent captured].include?(status))
        }
      end
      TenantScope.with_company(company.id) do
        WorkerStatementLink.create!(attributes.call("captured", "a"))
        2.times { |index| WorkerStatementLink.create!(attributes.call("failed", (index + 1).to_s)) }
      end

      get "/api/v1/admin/timekeeping_statements/workers/#{employee_k.id}", headers: staff_headers
      shown = response.parsed_body.fetch("statements").sole
      expect(shown).to include("sent_today" => 1, "sent_total" => 1, "can_send" => false)
    end

    it "recovers a stale pending reservation so a send or a dismissal can go ahead, and leaves a fresh one alone" do
      request_row = open_kiosk_request!
      reservation = TenantScope.with_company(company.id) do
        WorkerStatementLink.create!(
          company_id: company.id, employee_id: employee_k.id, request_id: request_row.id, origin: "staff", sent_by_user_id: admin.id,
          statement_ref: stub_k.id.to_s, pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: "d" * 64,
          expires_at: 1.day.from_now, max_uses: 3, email_status: "pending"
        )
      end
      status = -> { TenantScope.with_company(company.id) { WorkerStatementLink.find(reservation.id).email_status } }

      travel WorkerStatements::PENDING_RESERVATION_TTL - 1.minute
      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: staff_headers, request_id: request_row.id.to_s))
        .to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("request_in_progress")
      expect(status.call).to eq("pending")

      travel 2.minutes
      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: staff_headers, request_id: request_row.id.to_s))
        .to have_http_status(:created), response.body
      expect(status.call).to eq("failed")
      expect(response.parsed_body.dig("request", "status")).to eq("fulfilled")
      expect(audits("worker_statement#link_failed").map { |row| row.metadata["error_class"] }).to include("StaleReservation")
    end

    it "lets a stale pending reservation be dismissed past its lease" do
      request_row = open_kiosk_request!
      reservation = TenantScope.with_company(company.id) do
        WorkerStatementLink.create!(
          company_id: company.id, employee_id: employee_k.id, request_id: request_row.id, origin: "staff", sent_by_user_id: admin.id,
          statement_ref: stub_k.id.to_s, pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: "d" * 64,
          expires_at: 1.day.from_now, max_uses: 3, email_status: "pending"
        )
      end
      travel WorkerStatements::PENDING_RESERVATION_TTL + 1.minute
      post "/api/v1/admin/timekeeping_statements/requests/#{request_row.id}/dismiss", params: { reason: "Handed a paper copy" }.to_json,
        headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(TenantScope.with_company(company.id) { WorkerStatementLink.find(reservation.id).email_status }).to eq("failed")
    end

    it "refuses to bring an abandoned reservation to life when a slow send finishes after it was recovered" do
      request_row = open_kiosk_request!
      allow(PortalNotifications::Transport).to receive(:deliver).and_wrap_original do |original, *args, **options|
        # While this email is on the wire, the reservation is recovered as failed.
        TenantScope.with_company(company.id) { WorkerStatementLink.where(request_id: request_row.id).update_all(email_status: "failed") }
        original.call(*args, **options)
      end

      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: staff_headers, request_id: request_row.id.to_s).status)
        .to be >= 500
      TenantScope.with_company(company.id) do
        expect(WorkerStatementLink.where(request_id: request_row.id).pluck(:email_status, :emailed_at)).to eq([ [ "failed", nil ] ])
        expect(request_row.reload.status).to eq("open")
      end
    end

    it "refuses to dismiss a request while its pay stub email is in flight" do
      request_row = open_kiosk_request!
      in_flight = TenantScope.with_company(company.id) do
        WorkerStatementLink.create!(
          company_id: company.id, employee_id: employee_k.id, request_id: request_row.id, origin: "staff", sent_by_user_id: admin.id,
          statement_ref: stub_k.id.to_s, pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: "d" * 64,
          expires_at: 1.day.from_now, max_uses: 3, email_status: "pending"
        )
      end

      post "/api/v1/admin/timekeeping_statements/requests/#{request_row.id}/dismiss", params: { reason: "Gave a printed copy" }.to_json,
        headers: staff_headers
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("request_in_progress")
      expect(TenantScope.with_company(company.id) { request_row.reload.status }).to eq("open")
      expect(audits("worker_statement#request_dismissed")).to be_empty

      # Once the email failed, nothing is on its way and the request can be closed.
      TenantScope.with_company(company.id) { in_flight.update_columns(email_status: "failed") }
      post "/api/v1/admin/timekeeping_statements/requests/#{request_row.id}/dismiss", params: { reason: "Gave a printed copy" }.to_json,
        headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
    end

    it "refuse roles without client configuration access and Clerk sign-in-as writes" do
      request_row = open_kiosk_request!
      get "/api/v1/admin/timekeeping_statements", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)

      impersonated = staff_headers(act: { sub: "user_support" })
      # Sign in as can neither read the lists nor send.
      get "/api/v1/admin/timekeeping_statements", headers: impersonated
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("code" => "impersonated", "error" => "Exit Sign in as before using pay stub requests.")
      get "/api/v1/admin/timekeeping_statements/workers/#{employee_k.id}", headers: impersonated
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("impersonated")
      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: impersonated)).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("impersonated")
      post "/api/v1/admin/timekeeping_statements/requests/#{request_row.id}/dismiss", params: { reason: "x" }.to_json, headers: impersonated
      expect(response).to have_http_status(:forbidden)
      # Support view-as fails closed, for a read and a send alike.
      viewing = staff_headers.merge(ViewAsGrant::HEADER => "grant-token")
      get "/api/v1/admin/timekeeping_statements", headers: viewing
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.parsed_body).not_to have_key("workers")
      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: viewing).status).to be_in([ 403, 404 ])
      expect(links).to be_empty
    end
  end

  describe "a company-scoped time supervisor" do
    let!(:stub_a) { post_stub!(employee_a, Date.new(2026, 11, 27)) }
    let!(:stub_b) { post_stub!(employee_b, Date.new(2026, 11, 27)) }
    let!(:stub_k) { post_stub!(employee_k, Date.new(2026, 11, 27)) }
    let!(:stub_s) { post_stub!(employee_s, Date.new(2026, 11, 27)) }
    let(:base) { "/api/v1/supervisor/statements" }

    it "reaches only current workers in their review groups, never themselves, and sees no pay or destination" do
      get base, headers: supervisor_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("scope")).to eq("review_groups")
      expect(response.parsed_body.fetch("workers").map { |row| row["full_name"] }).to eq([ "Ana Cruz", "Kai Reyes" ])
      expect_blind!(response.body)

      get "#{base}/workers/#{employee_a.id}", headers: supervisor_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("statements").map { |row| row["id"] }).to eq([ stub_a.id.to_s ])
      expect_blind!(response.body)
      [ employee_b, employee_s ].each do |outside|
        get "#{base}/workers/#{outside.id}", headers: supervisor_headers
        expect(response).to have_http_status(:not_found)
        expect(deliver(base, outside, headers: supervisor_headers)).to have_http_status(:not_found)
        expect(response.parsed_body.fetch("code")).to eq("worker_not_found")
      end

      expect(deliver(base, employee_a, headers: supervisor_headers, statement_id: stub_a.id.to_s,
        email: "sam.stub@demo-stub.example")).to have_http_status(:created)
      token = emailed_token
      expect_blind!(response.body, token)
      expect(response.parsed_body.fetch("link")).to include("origin" => "supervisor", "email_status" => "captured",
        "pay_date" => "2026-11-27", "uses_left" => 3)
      expect(captured_portal_emails.map { |email| email.fetch(:to) }).to eq([ [ "ana.stub@demo-stub.example" ] ])
      expect(audits("worker_statement#link_sent").sole.metadata).to include("actor_scope" => "supervisor", "origin" => "supervisor")
      expect(audits("worker_statement#").map { |row| row.metadata.to_json }.join).not_to include(token, "ana.stub@")

      # A coworker's statement id never resolves through another worker.
      expect(deliver(base, employee_a, headers: supervisor_headers, statement_id: stub_b.id.to_s)).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("statement_not_found")
    end

    it "stops at a worker who has left, a reviewer removal, and the per-worker daily cap" do
      TenantScope.with_company(company.id) { employee_k.update_columns(termination_date: Date.new(2026, 12, 1)) }
      expect(deliver(base, employee_k, headers: supervisor_headers)).to have_http_status(:not_found)

      stubs = Array.new(4) { |index| post_stub!(employee_a, Date.new(2026, 10, 2) + (index * 14)) } + [ stub_a ]
      sends = stubs.flat_map { |stub| [ stub, stub ] }
      sends.each { |stub| expect(deliver(base, employee_a, headers: supervisor_headers, statement_id: stub.id.to_s)).to have_http_status(:created) }
      expect(deliver(base, employee_a, headers: supervisor_headers, statement_id: stub_a.id.to_s)).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("error")).to include("10 pay stub links")
      get "#{base}/workers/#{employee_a.id}", headers: supervisor_headers
      expect(response.parsed_body.fetch("sends_left_today")).to eq(0)

      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.revoke_reviewer!(company: company, review_group_id: @north, user_id: supervisor.id,
          authorize: ->(_locked) { admin })
      end
      expect(deliver(base, employee_a, headers: supervisor_headers)).to have_http_status(:not_found)
    end

    it "fulfils and dismisses only their groups' kiosk requests, and refuses support view and sign-in-as" do
      device = pair_kiosk!
      kiosk_request(device, kiosk_session!(device, "1103", "8642"))
      kiosk_request(device, kiosk_session!(device, "1102", "1357"))
      open_rows = TenantScope.with_company(company.id) { WorkerStatementRequest.open.order(:id).to_a }
      kai_request, ben_request = open_rows

      get base, headers: supervisor_headers
      expect(response.parsed_body.fetch("requests").map { |row| row["id"] }).to eq([ kai_request.id.to_s ])
      post "#{base}/requests/#{ben_request.id}/dismiss", params: { reason: "Not mine" }.to_json, headers: supervisor_headers
      expect(response).to have_http_status(:not_found)

      post "#{base}/requests/#{kai_request.id}/dismiss", params: { reason: "Gave a paper copy" }.to_json,
        headers: supervisor_headers(act: { sub: "user_support" })
      expect(response).to have_http_status(:forbidden)
      # Sign in as is refused on reads too (the supervisor base or this concern answers first).
      get base, headers: supervisor_headers(act: { sub: "user_support" })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to be_in(%w[impersonated view_as_forbidden])
      expect(response.parsed_body).not_to have_key("workers")
      get "#{base}/workers/#{employee_k.id}", headers: supervisor_headers(act: { sub: "user_support" })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to be_in(%w[impersonated view_as_forbidden])
      expect(response.parsed_body).not_to have_key("statements")
      # Support view-as fails closed (ViewAsEnforcement answers first for an unusable grant).
      get base, headers: supervisor_headers.merge(ViewAsGrant::HEADER => "grant-token")
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.parsed_body).not_to have_key("workers")

      expect(deliver(base, employee_k, headers: supervisor_headers, request_id: kai_request.id.to_s)).to have_http_status(:created)
      expect(response.parsed_body.dig("request", "status")).to eq("fulfilled")
      expect(TenantScope.with_company(company.id) { ben_request.reload.status }).to eq("open")
    end
  end

  # ap.7: a sender turns off a live link they or anyone sent, with a reason.
  # Same reach as a send; the answer and the audit stay blind.
  describe "revoking a sent link" do
    let!(:stub_a) { post_stub!(employee_a, Date.new(2026, 11, 27)) }
    let!(:stub_b) { post_stub!(employee_b, Date.new(2026, 11, 27)) }
    let!(:stub_k) { post_stub!(employee_k, Date.new(2026, 11, 27)) }
    let(:staff_base) { "/api/v1/admin/timekeeping_statements" }
    let(:supervisor_base) { "/api/v1/supervisor/statements" }

    def send_link!(base, employee, headers:, stub:)
      expect(deliver(base, employee, headers: headers, statement_id: stub.id.to_s)).to have_http_status(:created), response.body
      [ response.parsed_body.dig("link", "id"), emailed_token ]
    end

    def revoke(base, link_id, headers:, reason: "Sent to the wrong worker")
      post "#{base}/links/#{link_id}/revoke", params: { reason: reason }.to_json, headers: headers
      response
    end

    def link_row(id)
      TenantScope.with_company(company.id) { WorkerStatementLink.find(id) }
    end

    def seed_link!(employee, stub, **attributes)
      TenantScope.with_company(company.id) do
        WorkerStatementLink.create!({
          company_id: company.id, employee_id: employee.id, origin: "staff", sent_by_user_id: admin.id, statement_ref: stub.id.to_s,
          pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: SecureRandom.hex(32),
          expires_at: 1.day.from_now, max_uses: 3, email_status: "captured", emailed_at: Time.current
        }.merge(attributes))
      end
    end

    it "lets staff turn off a live link with a reason, audited blind, and the emailed link stops at once" do
      link_id, token = send_link!(staff_base, employee_k, headers: staff_headers, stub: stub_k)
      expect(link_post("download", token)).to have_http_status(:ok)

      expect(revoke(staff_base, link_id, headers: staff_headers, reason: "   ")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("reason_required")
      expect(revoke(staff_base, link_id, headers: staff_headers, reason: "x" * (WorkerStatements::REASON_MAX + 1)))
        .to have_http_status(:unprocessable_entity)
      expect(link_row(link_id).revoked_at).to be_nil

      expect(revoke(staff_base, link_id, headers: staff_headers, reason: "  Kai forwarded   the email  ")).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("link")).to include("id" => link_id, "state" => "revoked", "pay_date" => "2026-11-27")
      expect(response.parsed_body.fetch("link").keys).to match_array(WorkerStatements.serialize_link(link_row(link_id)).keys.map(&:to_s))
      expect_blind!(response.body, token)
      expect(response.headers["Cache-Control"]).to include("no-store")
      revoked_at = link_row(link_id).revoked_at
      expect(revoked_at).to eq(Time.current)

      audit = audits("worker_statement#link_revoked").sole
      expect(audit.user_id).to eq(admin.id)
      expect(audit.record_id).to eq(link_id.to_i)
      expect(audit.metadata).to include("link_id" => link_id.to_i, "employee_id" => employee_k.id, "statement_id" => stub_k.id.to_s,
        "pay_date" => "2026-11-27", "reason" => "Kai forwarded the email", "actor_scope" => "staff")
      expect(audit.metadata.to_json).not_to include(token, "kai.stub@", "1234.56")

      # The public page and download refuse it right away.
      expect(link_post("lookup", token).parsed_body).to include("state" => "revoked", "uses_left" => 0)
      expect(link_post("download", token)).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("link_revoked")
      expect(response.body).not_to include("%PDF")

      # A second revoke is refused and never moves revoked_at.
      travel 5.minutes
      expect(revoke(staff_base, link_id, headers: staff_headers)).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("link_already_revoked")
      expect(link_row(link_id).revoked_at).to eq(revoked_at)
      expect(audits("worker_statement#link_revoked").size).to eq(1)

      # The worker's list shows it revoked, still blind.
      get "#{staff_base}/workers/#{employee_k.id}", headers: staff_headers
      expect(response.parsed_body.fetch("recent_links").first).to include("id" => link_id, "state" => "revoked")
      expect_blind!(response.body, token)
    end

    it "refuses links that already stopped working, and unknown or malformed IDs" do
      expired = seed_link!(employee_k, stub_k, created_at: 2.hours.ago, emailed_at: 2.hours.ago, expires_at: 1.minute.ago)
      used_up = seed_link!(employee_k, stub_k, use_count: 3)
      failed = seed_link!(employee_k, stub_k, email_status: "failed", emailed_at: nil)
      suppressed = seed_link!(employee_k, stub_k, email_status: "suppressed", emailed_at: nil)
      pending = seed_link!(employee_k, stub_k, email_status: "pending", emailed_at: nil)

      {
        expired => "expired", used_up => "used the most times", failed => "didn't go out", suppressed => "didn't go out",
        pending => "still on its way"
      }.each do |link, words|
        expect(revoke(staff_base, link.id, headers: staff_headers)).to have_http_status(:conflict)
        expect(response.parsed_body.fetch("code")).to eq("link_not_active")
        expect(response.parsed_body.fetch("error")).to include(words)
        expect(link_row(link.id).revoked_at).to be_nil
      end

      expect(revoke(staff_base, 9_999_999, headers: staff_headers)).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("link_not_found")
      expect(revoke(staff_base, "abc", headers: staff_headers)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("invalid_link")
      expect(audits("worker_statement#link_revoked")).to be_empty
    end

    it "lets a supervisor revoke only their review groups' workers, never their own record" do
      link_a_id, token_a = send_link!(supervisor_base, employee_a, headers: supervisor_headers, stub: stub_a)
      ben_link = seed_link!(employee_b, stub_b)
      own_link = seed_link!(employee_s, post_stub!(employee_s, Date.new(2026, 11, 27)))

      # Out of their groups, their own record, and an ID that doesn't exist all get the same answer.
      expect(revoke(supervisor_base, 9_999_999, headers: supervisor_headers)).to have_http_status(:not_found)
      unknown = response.parsed_body
      expect(unknown).to eq("code" => "link_not_found", "error" => "Link not found.")
      [ ben_link, own_link ].each do |outside|
        expect(revoke(supervisor_base, outside.id, headers: supervisor_headers)).to have_http_status(:not_found)
        expect(response.parsed_body).to eq(unknown)
        expect(link_row(outside.id).revoked_at).to be_nil
      end

      expect(revoke(supervisor_base, link_a_id, headers: supervisor_headers, reason: "Ana asked")).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("link", "state")).to eq("revoked")
      expect_blind!(response.body, token_a)
      expect(audits("worker_statement#link_revoked").sole.metadata).to include("actor_scope" => "supervisor", "reason" => "Ana asked")
      expect(link_post("download", token_a)).to have_http_status(:gone)

      # Staff never reach their own record either.
      rosa = create(:employee, company: company, department: nil, first_name: "Rosa", last_name: "Admin", email: "rosa.stub@demo-stub.example")
      EmployeeAccountLink.create!(user: admin, company: company, employee: rosa, status: "active")
      rosa_link = seed_link!(rosa, post_stub!(rosa, Date.new(2026, 11, 27)))
      expect(revoke(staff_base, rosa_link.id, headers: staff_headers)).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(unknown)
      expect(link_row(rosa_link.id).revoked_at).to be_nil

      # A link in another company is the same not-found, for staff and supervisor alike.
      other = create(:company, organization: organization, name: "Other Stub Co")
      other_employee = create(:employee, company: other, department: nil, first_name: "Oli", last_name: "Mesa", email: "oli.stub@demo-stub.example")
      other_link = TenantScope.with_company(other.id) do
        WorkerStatementLink.create!(
          company_id: other.id, employee_id: other_employee.id, origin: "staff", sent_by_user_id: admin.id, statement_ref: "1",
          pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: SecureRandom.hex(32),
          expires_at: 1.day.from_now, max_uses: 3, email_status: "captured", emailed_at: Time.current
        )
      end
      [ [ staff_base, staff_headers ], [ supervisor_base, supervisor_headers ] ].each do |base, headers|
        expect(revoke(base, other_link.id, headers: headers)).to have_http_status(:not_found)
        expect(response.parsed_body).to eq(unknown)
      end
      expect(TenantScope.with_company(other.id) { WorkerStatementLink.find(other_link.id).revoked_at }).to be_nil
    end

    it "refuses Sign in as, support view-as, roles without access, and a switched-off module" do
      live = seed_link!(employee_k, stub_k)
      expect(revoke(staff_base, live.id, headers: staff_headers(act: { sub: "user_support" }))).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("impersonated")
      expect(revoke(supervisor_base, live.id, headers: supervisor_headers(act: { sub: "user_support" }))).to have_http_status(:forbidden)
      expect(revoke(staff_base, live.id, headers: staff_headers.merge(ViewAsGrant::HEADER => "grant-token")).status).to be_in([ 403, 404 ])
      expect(revoke(staff_base, live.id, headers: staff_headers(accountant))).to have_http_status(:forbidden)
      expect(link_row(live.id).revoked_at).to be_nil

      TenantScope.with_company(company.id) do
        open_id = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).id
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: open_id, reason: "Spec pause")
      end
      expect(revoke(staff_base, live.id, headers: staff_headers)).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
      expect(link_row(live.id).revoked_at).to be_nil
      expect(audits("worker_statement#link_revoked")).to be_empty
    end

    it "checks the actor under the company lock before touching the link (service)" do
      live = seed_link!(employee_k, stub_k)
      delivery = WorkerStatements::Delivery.new
      expect do
        delivery.revoke_link!(company: company, link_id: live.id, reason: "x", scope: :worker, authorize: ->(_locked) { admin })
      end.to raise_error(ArgumentError)

      refusal = Class.new(StandardError)
      expect do
        TenantScope.with_company(company.id) do
          delivery.revoke_link!(company: company, link_id: live.id, reason: "x", scope: WorkerStatements::STAFF_SCOPE,
            authorize: ->(_locked) { raise refusal })
        end
      end.to raise_error(refusal)
      expect(link_row(live.id).revoked_at).to be_nil

      result = TenantScope.with_company(company.id) do
        delivery.revoke_link!(company: company, link_id: live.id.to_s, reason: "Wrong person", scope: WorkerStatements::STAFF_SCOPE,
          authorize: ->(locked) { locked.id == company.id ? admin : raise("wrong company") })
      end
      expect(result.fetch(:link)).to include(id: live.id.to_s, state: "revoked")
      expect(result.fetch(:link).keys).to match_array(Timekeeping::Cutover::StatementContinuityVerifier::BLIND_LINK_KEYS)
    end
  end

  it "states the blind delivery rule in the supervisor's Roles & access guide" do
    get "/api/v1/supervisor/roles_access", headers: supervisor_headers
    expect(response).to have_http_status(:ok), response.body
    supervisor_role = response.parsed_body.fetch("roles").find { |role| role["key"] == "time_supervisor" }
    expect(supervisor_role.fetch("can")).to include(a_string_including("only to the email on that person's record"))
    expect(supervisor_role.fetch("cannot")).to include(a_string_including("See the pay stub, its amounts or the link they send"))
  end

  describe "per-sender 30/hr rate limit (sender advisory lock)" do
    let!(:stub_a) { post_stub!(employee_a, Date.new(2026, 11, 27)) }
    let!(:stub_k) { post_stub!(employee_k, Date.new(2026, 11, 27)) }

    it "counts the sender's own sends across workers and enforces the 30/hr cap" do
      # Build 30 prior links by the same sender (admin) in the last hour.
      TenantScope.with_company(company.id) do
        30.times do |i|
          WorkerStatementLink.create!(
            company: company, employee: employee_a, origin: "staff", sent_by_user: admin,
            statement_ref: stub_a.id.to_s, pay_date: Date.new(2026, 11, 27),
            recipient_digest: Digest::SHA256.hexdigest("addr#{i}"), token_digest: Digest::SHA256.hexdigest("tok_sender_#{i}"),
            expires_at: Time.current + 72.hours, max_uses: 3, email_status: "captured", emailed_at: Time.current
          )
        end
      end

      expect(deliver("/api/v1/admin/timekeeping_statements", employee_k, headers: staff_headers)).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("statement_send_limited")
      expect(response.parsed_body.fetch("error")).to include("30 pay stub links in the last hour")
    end
  end

  describe "feature and mail availability" do
    it "says the module is off (404) before it says mail is unavailable (503)" do
      stub_a = post_stub!(employee_a, Date.new(2026, 11, 27))
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
      expect(deliver("/api/v1/admin/timekeeping_statements", employee_a, headers: staff_headers, statement_id: stub_a.id.to_s))
        .to have_http_status(:service_unavailable)
      expect(response.parsed_body.fetch("code")).to eq("email_unavailable")

      TenantScope.with_company(company.id) do
        open_id = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).id
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: open_id, reason: "Spec pause")
      end
      expect(deliver("/api/v1/admin/timekeeping_statements", employee_a, headers: staff_headers, statement_id: stub_a.id.to_s))
        .to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
    end

    it "records a locally captured email as captured" do
      stub_a = post_stub!(employee_a, Date.new(2026, 11, 27))
      allow(PortalNotifications::Transport).to receive(:deliver).and_return("id" => "local-1", "local_captured" => true)
      expect(email_own(stub_a.id.to_s)).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("link", "email_status")).to eq("captured")
    end
  end

  describe "the dark-merge gate" do
    it "is off for a live company and once the phone clock is paused" do
      live = create(:company, organization: organization, name: "Live Co", demo: false)
      enable_stubs_app!(live)
      get "/api/v1/admin/timekeeping_statements", headers: bearer(admin.clerk_id).merge("X-Company-Id" => live.id.to_s)
      expect(response).to have_http_status(:not_found)
      expect(WorkerStatements.available?(live)).to be(false)

      stub_a = post_stub!(employee_a, Date.new(2026, 11, 27))
      TenantScope.with_company(company.id) do
        open_id = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).id
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: open_id, reason: "Spec pause")
      end
      get "/api/v1/admin/timekeeping_statements", headers: staff_headers
      expect(response).to have_http_status(:not_found)
      expect(email_own(stub_a.id.to_s)).to have_http_status(:not_found)
      get "/api/v1/employee/context", headers: worker_headers(worker_a, link_a)
      expect(response.parsed_body.fetch("features")).not_to have_key("statement_email")
    end
  end
end
