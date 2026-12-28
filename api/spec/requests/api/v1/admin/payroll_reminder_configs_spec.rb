# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayrollReminderConfigs", type: :request do
  let(:company) { create(:company) }
  let(:accountant) do
    create(:user, company: company, organization: company.organization, role: "accountant")
  end

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController)
      .to receive(:current_user).and_return(accountant)
    allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController)
      .to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController)
      .to receive(:current_company).and_return(company)
  end

  it "lets accountants inspect but not change reminder configuration" do
    get "/api/v1/admin/payroll_reminder_config"
    expect(response).to have_http_status(:ok)

    put "/api/v1/admin/payroll_reminder_config", params: {
      payroll_reminder_config: {
        enabled: true,
        days_before_due: 2,
        recipients: [ "payroll@example.test" ]
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(company.reload.payroll_reminder_config).to be_nil
  end

  context "who each address is" do
    let(:org) { company.organization }

    def client_login!(email, company: self.company, **attributes)
      create(:user, :with_client_assignment, company: company, organization: org, role: "client", email: email, **attributes)
    end

    it "says next to each address why it gets less than the full reminder, or nothing" do
      CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: accountant)
      client_login!("off@client.test", active: false)
      client_login!("viewer@client.test", client_access_level: "viewer")
      client_login!("elsewhere@client.test", company: create(:company, organization: org))
      client_login!("kai.owner@gmail.com")
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ accountant.email, "off@client.test",
        "viewer@client.test", "elsewhere@client.test", "bookkeeper@outside.test", "kaiowner@gmail.com", "Kai.Owner+pay@gmail.com" ])

      get "/api/v1/admin/payroll_reminder_config"
      notes = response.parsed_body.dig("payroll_reminder_config", "recipient_notes").to_h { |row| row.values_at("email", "note") }
      expect(notes).to eq(
        "off@client.test" => "This login is turned off, so it gets no reminders.",
        "viewer@client.test" => "View-only login, so it gets no Files due or Approve by emails: it can't send files or approve payroll.",
        "elsewhere@client.test" => "This login can't open this company, so it gets no reminders.",
        "bookkeeper@outside.test" => "No login uses this address, so its reminders leave out company names and details.",
        "Kai.Owner+pay@gmail.com" => "Same mailbox as kaiowner@gmail.com, so only one email goes there."
      )
    end

    it "notes an expired login, and leaves out the firm-tools notes for a client without them" do
      expired = create(:user, company: company, organization: org, role: "client", email: "expired@client.test")
      CompanyAssignment.create!(user: expired, company: company).update_column(:expires_at, 1.day.ago)
      client_login!("viewer@client.test", client_access_level: "viewer")
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "expired@client.test", "viewer@client.test" ])

      get "/api/v1/admin/payroll_reminder_config"
      expect(response.parsed_body.dig("payroll_reminder_config", "recipient_notes"))
        .to eq([ { "email" => "expired@client.test", "note" => "This login's access has ended, so it gets no reminders.", "gets_nothing" => true } ])
    end

    it "says at the top when nobody on the list gets reminders, and nothing when someone does" do
      client_login!("off@client.test", active: false)
      config = create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "off@client.test" ])
      get "/api/v1/admin/payroll_reminder_config"
      expect(response.parsed_body.dig("payroll_reminder_config", "reach_warning"))
        .to eq("Nobody on this list can get reminders, so none are sent. Add the address of someone who can open this company.")

      config.update!(recipients: [ "off@client.test", accountant.email ])
      get "/api/v1/admin/payroll_reminder_config"
      expect(response.parsed_body.dig("payroll_reminder_config", "reach_warning")).to be_nil
    end

    it "notes a second address for the same mailbox for a client without firm tools too" do
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "kaiowner@gmail.com", "Kai.Owner+pay@gmail.com" ])
      get "/api/v1/admin/payroll_reminder_config"
      expect(response.parsed_body.dig("payroll_reminder_config", "recipient_notes")).to include(
        { "email" => "Kai.Owner+pay@gmail.com", "note" => "Same mailbox as kaiowner@gmail.com, so only one email goes there.", "gets_nothing" => true }
      )
    end

    it "sends an address with no login a test without the company name" do
      accountant.update!(role: "admin")
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ accountant.email, "bookkeeper@outside.test" ])
      allow(StagingMailTransport).to receive(:available?).and_return(true)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
      sent = []
      allow(Resend::Emails).to receive(:send) do |payload, **|
        sent << payload
        { "id" => "x" }
      end

      post "/api/v1/admin/payroll_reminder_config/test"
      expect(response).to have_http_status(:ok)
      plain = sent.find { |mail| mail[:to] == "bookkeeper@outside.test" }
      expect(plain[:subject]).to eq("Test: Payroll Reminder")
      expect(plain[:html]).to include("payroll reminders reach this address")
      expect(plain[:html]).not_to include(company.name)
      expect(sent.find { |mail| mail[:to] == accountant.email }[:subject]).to eq("Test: Payroll Reminder for #{company.name}")
    end

    it "sends no test email to a login that may not see this company" do
      client_login!("off@client.test", active: false)
      accountant.update!(role: "admin")
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ accountant.email, "off@client.test" ])
      allow(StagingMailTransport).to receive(:available?).and_return(true)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
      expect(Resend::Emails).to receive(:send).once.with(hash_including(to: accountant.email)).and_return({ "id" => "x" })

      post "/api/v1/admin/payroll_reminder_config/test"
      expect(response.parsed_body["message"]).to eq("Test email sent to 1 of 2 recipient(s). 1 failed.")
    end

    it "sends one test to an address listed twice, and none to a login turned off while earlier tests go out" do
      owner = client_login!("owner@gmail.com")
      accountant.update!(role: "admin")
      create(:payroll_reminder_config, company: company, enabled: true,
        recipients: [ accountant.email, accountant.email, accountant.email.upcase, "owner@gmail.com" ])
      allow(StagingMailTransport).to receive(:available?).and_return(true)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
      sent = []
      allow(Resend::Emails).to receive(:send) do |payload, **|
        # As another request would: this request's query cache isn't cleared.
        User.connection.raw_connection.exec("UPDATE users SET active = false WHERE id = #{owner.id}")
        sent << payload[:to]
        { "id" => "x" }
      end

      post "/api/v1/admin/payroll_reminder_config/test"
      expect(sent).to eq([ accountant.email ])
      expect(response.parsed_body["message"]).to eq("Test email sent to 1 of 2 recipient(s). 1 failed.")
    end
  end

  it "keeps the address notes from a view-only client and an employee" do
    create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "bookkeeper@outside.test" ])
    viewer = create(:user, :with_client_assignment, company: company, organization: company.organization, role: "client",
      client_access_level: "viewer")
    employee = create(:user, company: company, organization: company.organization, role: "employee")
    [ viewer, employee ].each do |user|
      allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController).to receive(:current_user).and_return(user)
      get "/api/v1/admin/payroll_reminder_config"
      expect(response).to have_http_status(:forbidden)
      expect(response.body).not_to include("bookkeeper@outside.test")
    end
  end

  context "sent log" do
    it "shows the pay run an approval reminder was for, only from this company" do
      run = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 18))
      other_run = create(:pay_period, company: create(:company), start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18))
      [ run, other_run ].each_with_index do |period, index|
        PayrollReminderLog.create!(company: company, reminder_type: PayrollReminderLog::RUN_APPROVAL_TYPE, sent_at: index.days.ago,
          cycle_start_date: period.start_date, cycle_end_date: period.end_date, scheduled_pay_date: period.pay_date,
          recipients_snapshot: { "pay_period_id" => period.id, "due_on" => "2026-12-16", "attempted" => [ "a@client.test" ],
                                 "delivered" => [ "a@client.test" ] })
      end

      get "/api/v1/admin/payroll_reminder_config/logs"
      logs = response.parsed_body["logs"]
      expect(logs.first).to include("reminder_type" => "client_approval_due", "recipients_snapshot" => [ "a@client.test" ])
      expect(logs.first.dig("pay_period", "id")).to eq(run.id)
      expect(logs.second["pay_period"]).to be_nil
    end

    it "always serializes every skipped recipient list for standard Array-snapshot logs" do
      PayrollReminderLog.create!(company: company, reminder_type: "upcoming", sent_at: 2.days.ago,
                                 expected_pay_date: Date.current + 5, recipients_snapshot: [ "payroll@example.test" ])
      PayrollReminderLog.create!(company: company, reminder_type: "overdue", sent_at: 1.day.ago,
                                 expected_pay_date: Date.current - 1, recipients_snapshot: [ "payroll@example.test" ])

      get "/api/v1/admin/payroll_reminder_config/logs"

      expect(response).to have_http_status(:ok)
      logs = response.parsed_body["logs"]
      expect(logs.map { |l| l["reminder_type"] }).to contain_exactly("upcoming", "overdue")
      expect(logs.map { |l| l["skipped_recipients"] }).to all(eq("not_needed" => [], "removed" => [], "no_access" => []))
      expect(logs.map { |l| l["recipients_snapshot"] }).to all(eq([ "payroll@example.test" ]))
    end
  end

  context "staging test delivery" do
    around do |example|
      old_env = ENV.to_h
      ENV["DEPLOYMENT_ENV"] = "staging"
      ENV["STAGING_TESTER_BINDINGS"] = '[{"user_id":1,"email":"leon@example.test","clerk_subject":"user_leon"}]'
      ENV["RESEND_FROM_EMAIL"] = "sender@example.test"
      ENV.delete("RESEND_API_KEY")
      ENV.delete("STAGING_MAIL_ALLOWLIST")
      example.run
    ensure
      ENV.replace(old_env)
    end

    before do
      accountant.update!(role: "admin")
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "leon@example.test", "employee@example.test" ])
    end

    it "allows keyless capture and never reports captured messages as sent" do
      expect(Resend::Emails).not_to receive(:send)
      post "/api/v1/admin/payroll_reminder_config/test"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("sent" => 0, "captured" => 2, "failed" => 0)
      expect(response.parsed_body["message"]).to include("captured", "no email was sent")
    end

    it "reports mixed allowlisted delivery and capture counts accurately" do
      ENV["STAGING_MAIL_ALLOWLIST"] = "leon@example.test"
      expect(Resend::Emails).to receive(:send).once.and_return({ "id" => "synthetic" })
      post "/api/v1/admin/payroll_reminder_config/test"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("sent" => 1, "captured" => 1, "failed" => 0)
    end

    it "redacts provider errors in the response and retains error-class evidence" do
      ENV["STAGING_MAIL_ALLOWLIST"] = "leon@example.test"
      allow(Resend::Emails).to receive(:send).and_raise(RuntimeError, "PRIVATE_PROVIDER_MESSAGE")
      post "/api/v1/admin/payroll_reminder_config/test"
      expect(response.parsed_body).to include("sent" => 0, "captured" => 1, "failed" => 1)
      expect(response.body).not_to include("PRIVATE_PROVIDER_MESSAGE")
    end
  end
end
