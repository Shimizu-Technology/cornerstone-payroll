# frozen_string_literal: true

require "rails_helper"

# Two lines the third round of testers asked for: what a past payday cost, on
# the client's home list, and whether the person looking is emailed before
# payroll files are due. Both come with pages they can already open, so each is
# tried as another company, a view-only client and an employee. Fictional data.
RSpec.describe "Client home cost and files reminder", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Harbor Finch Kitchen") }
  let(:other_company) { create(:company, name: "Coral Kitchen") }
  let!(:manager) { client_login("user_cost_manager") }
  let!(:viewer) { client_login("user_cost_viewer", access_level: "viewer") }

  def client_login(clerk_id, access_level: "manager", at: company, email: "#{clerk_id}@example.test")
    create(:user, company: at, organization: at.organization, role: :client, clerk_id: clerk_id, client_access_level: access_level,
      email: email).tap { |user| CompanyAssignment.create!(user: user, company: at) }
  end

  def read(path, user, at: company)
    get path, headers: bearer(user.clerk_id).merge("X-Company-Id" => at.id.to_s)
    response.parsed_body
  end

  describe "GET /api/v1/client/reports/dashboard" do
    let(:period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20))
    end

    before do
      create(:payroll_item, pay_period: period, company: company, employee: create(:employee, company: company),
        gross_pay: 2000, net_pay: 1500, withholding_tax: 347, total_deductions: 500,
        social_security_tax: 124, medicare_tax: 29, employer_social_security_tax: 124, employer_medicare_tax: 29)
    end

    def recent(user) = read("/api/v1/client/reports/dashboard", user).dig("stats", "recent_payrolls")

    it "gives each past payday the total cost its own page shows, to a manager and a view-only client" do
      [ manager, viewer ].each do |user|
        row = recent(user).sole
        page = read("/api/v1/client/pay_periods/#{period.id}", user)
        expect(response).to have_http_status(:ok)
        expect(row.fetch("total_payroll_cost")).to eq("2153.00")
        expect(row.fetch("total_payroll_cost")).to eq(page.dig("pay_period", "totals", "total_payroll_cost"))
      end
    end

    it "leaves the cost out, never the payday, when a saved line can't be read" do
      allow(PayrollRunTotals).to receive(:call).and_raise(PayrollComponentMirrors::AmbiguousHistoryError.new("Staff-only repair note"))
      row = recent(manager).sole
      expect(row).to include("id" => period.id, "total_payroll_cost" => nil)
      expect(response.body).not_to include("Staff-only")
    end

    it "never shows another company's payday or cost" do
      outsider = client_login("user_cost_outsider", at: other_company)
      expect(read("/api/v1/client/reports/dashboard", outsider, at: other_company).dig("stats", "recent_payrolls")).to eq([])
      read("/api/v1/client/reports/dashboard", outsider)
      expect(response.body).not_to include("2153.00")
    end
  end

  describe "GET /api/v1/client/payroll_submission_periods" do
    let(:path) { "/api/v1/client/payroll_submission_periods" }
    let(:firm_admin) { create(:user, company: company, organization: company.organization, role: "org_admin") }
    let!(:config) { create(:payroll_reminder_config, company: company, enabled: true, days_before_due: 1, recipients: [ manager.email ]) }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
      allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@example.test")
      CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: firm_admin)
      allow(Resend::Emails).to receive(:send)
    end

    def answer(user = manager) = read(path, user).dig("meta", "files_due_email")

    it "tells a manager on the list how many days before, and sends nothing" do
      expect(answer).to eq("on" => true, "days_before_due" => 1)
      expect(Resend::Emails).not_to have_received(:send)
    end

    it "says off to a manager who isn't on the list, without naming who is" do
      config.update!(recipients: [ "office@example.test" ])
      expect(answer).to eq("on" => false, "days_before_due" => nil)
      expect(response.body).not_to include("office@example.test")
    end

    it "says off to a view-only client, listed or not: that email goes only to people who can send files" do
      config.update!(recipients: [ manager.email, viewer.email ])
      expect(answer(viewer)).to eq("on" => false, "days_before_due" => nil)
    end

    it "says off while the firm has reminders off, its tools off, or no outgoing email" do
      config.update!(enabled: false)
      expect(answer).to include("on" => false)
      config.update!(enabled: true)
      expect(answer).to include("on" => true)
      allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return(nil)
      expect(answer).to include("on" => false)
      allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
      ModuleSwitch.turn_off!(company, ModuleSwitch::FIRM_OPS_KEY, actor: firm_admin, expected_id: CompanyModuleSwitch.where(company: company).sole.id, reason: "Synthetic spec")
      expect(answer).to include("on" => false)
    end

    it "matches the email the daily job really sends" do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      ensure_verified_test_tax_years(2026)
      sent = []
      allow(Resend::Emails).to receive(:send) { |payload, **| sent << payload }
      # Files for Nov 29 - Dec 12 are due Mon Dec 14.
      travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 13, 8)) do
        config.update!(recipients: [ manager.email, viewer.email ])
        expect(answer(manager)).to eq("on" => true, "days_before_due" => 1)
        expect(answer(viewer)).to include("on" => false)
        PayrollReminderService.run_all!
      end
      mailed = sent.flat_map { |payload| Array(payload[:to]) }
      expect(mailed).to include(manager.email)
      expect(mailed).not_to include(viewer.email)
    end

    it "says off to a view-only login that shares a mailbox with a manager" do
      manager.update!(email: "kai.owner@gmail.com")
      viewer.update!(email: "kai.owner+view@gmail.com")
      config.update!(recipients: [ manager.email ])
      expect(answer(manager)).to include("on" => true)
      expect(answer(viewer)).to eq("on" => false, "days_before_due" => nil)
    end

    it "on a demo, answers from the addresses it may email, as the daily job does, and records no refusal" do
      demo = create(:company, name: "Harbor Finch Demo", demo: true)
      DemoEmailApproval.create!(company: demo, email: "kai.owner+ok@gmail.com", source: "admin_added")
      guest = client_login("user_demo_manager", at: demo, email: "kai.owner+ok@gmail.com")
      list = create(:payroll_reminder_config, company: demo, enabled: true, days_before_due: 1, recipients: [ "kai.owner@gmail.com", guest.email ])
      CompanyModuleSwitch.create!(company: demo, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: firm_admin)
      expect { expect(PayrollReminderService.files_due_email_for(demo, guest)).to eq(on: true, days_before_due: 1) }.not_to change(AuditLog, :count)
      expect(PayrollReminderService.send(:sendable_recipients, list).map(&:email)).to eq([ guest.email ])
    end

    it "never answers for a company this person isn't in" do
      outsider = client_login("user_files_outsider", at: other_company)
      read(path, outsider)
      expect(response.parsed_body.dig("meta", "files_due_email")).not_to eq("on" => true, "days_before_due" => 1)
    end
  end

  it "refuses an employee login on both" do
    worker = create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "user_cost_worker")
    EmployeeAccountLink.create!(user: worker, company: company, employee: create(:employee, company: company), status: "active")
    [ "/api/v1/client/reports/dashboard", "/api/v1/client/payroll_submission_periods" ].each do |path|
      read(path, worker)
      expect(response.status).to be_in([ 401, 403, 404 ]), "#{path} answered #{response.status}"
      expect(response.body).not_to include("files_due_email", "recent_payrolls")
    end
  end
end
