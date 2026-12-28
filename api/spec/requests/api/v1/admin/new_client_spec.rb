# frozen_string_literal: true

require "rails_helper"

# Adding a client by yourself (piece 6a): the limit before the form, and the
# paydays saved with the client or not at all.
RSpec.describe "Api::V1::Admin::Companies new client", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, name: "Lantern Payroll Co") }
  let!(:home_company) { create(:company, organization: organization, name: "Lantern Office") }
  let!(:owner) { create(:user, organization: organization, company: home_company, role: "org_admin", name: "Odile Firmowner") }
  let!(:other_organization) { create(:organization, name: "Distant Ledger Firm") }
  let!(:other_company) { create(:company, organization: other_organization, name: "Distant Client") }
  let!(:other_owner) { create(:user, organization: other_organization, company: other_company, role: "org_admin") }

  let(:viewer) { owner }
  let(:biweekly) { { frequency: "biweekly", first_pay_date: "2027-01-15", pay_date_offset_days: 6 } }

  before do
    travel_to Time.utc(2026, 12, 28, 2)
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { viewer }
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id) { viewer.id }
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id) { viewer.company_id }
  end

  after { travel_back }

  def create_client(name: "Juniper Noodle House", pay_schedule: biweekly)
    post "/api/v1/admin/companies", params: { company: { name: name, pay_frequency: "biweekly" }, pay_schedule: pay_schedule }.compact
  end

  # The real paydays: the code that dates every pay run the schedule makes.
  def real_paydays(company, count: 3)
    schedule = company.company_pay_schedules.sole
    catalog = PayrollSubmissions::Catalog.new(company: company, today: PayrollBusinessClock.today)
    cursor = schedule.effective_on
    Array.new(count) do
      entry = catalog.next_scheduled_entry(on_or_after: cursor)
      cursor = entry.end_date.next_day
      entry.pay_date.iso8601
    end
  end

  describe "who can add a client" do
    {
      "org_admin" => :ok, "admin" => :ok, "super_admin" => :ok,
      "manager" => :forbidden, "accountant" => :forbidden
    }.each do |role, status|
      it "#{role}: the limit, the payday preview and Save answer #{status}" do
        person = create(:user, organization: organization, company: home_company, role: role)
        allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { person }
        allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id) { person.id }

        get "/api/v1/admin/companies/new_client"
        expect(response).to have_http_status(status)
        post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: biweekly }
        expect(response).to have_http_status(status)
        expect { create_client(name: "#{role} client") }.to change(Company, :count).by(status == :ok ? 1 : 0)
        expect(response).to have_http_status(status == :ok ? :created : :forbidden)
      end
    end
  end

  describe "the limit before the form" do
    it "says how many clients the firm has and how many its plan allows, one under the limit" do
      organization.update!(client_limit: 2)

      get "/api/v1/admin/companies/new_client"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("client_capacity")).to include(
        "count" => 1, "limit" => 2, "remaining" => 1, "at_limit" => false, "unlimited" => false,
        "message" => "Your firm has 1 of 2 clients. You can add 1 more.", "next_step" => nil
      )
      expect { create_client }.to change(Company, :count).by(1)
      expect(response).to have_http_status(:created)
    end

    it "at the limit, says so with the number and who to ask, and Save refuses in the same words" do
      organization.update!(client_limit: 1)

      get "/api/v1/admin/companies/new_client"
      capacity = response.parsed_body.fetch("client_capacity")
      expect(capacity).to include("count" => 1, "limit" => 1, "at_limit" => true, "can_raise_limit" => false,
        "message" => "Client limit reached: your firm has 1 of 1 clients, the most its plan allows.")
      expect(capacity.fetch("next_step")).to start_with("Shimizu Technology, your platform administrator, sets your firm's client limit")

      expect { create_client }.not_to change(Company, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      body = response.parsed_body
      expect(body).to include("code" => "client_limit_reached", "client_capacity" => capacity)
      expect(body.fetch("error")).to eq("#{capacity.fetch('message')} #{capacity.fetch('next_step')}")
      expect(body.fetch("errors")).to include(Organization::CLIENT_LIMIT_REACHED_MESSAGE)
      expect(CompanyPaySchedule.count).to eq(0)
    end

    it "tells a platform administrator they can raise it themselves" do
      super_admin = create(:user, organization: organization, company: home_company, role: "super_admin")
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { super_admin }
      organization.update!(client_limit: 1)

      get "/api/v1/admin/companies/new_client"

      expect(response.parsed_body.fetch("client_capacity")).to include("can_raise_limit" => true)
      expect(response.parsed_body.dig("client_capacity", "next_step")).to start_with("You can raise the limit in Organizations")
    end

    it "doesn't count demos, practice copies or inactive clients, as the server's check doesn't" do
      organization.update!(client_limit: 2)
      create(:company, organization: organization, name: "Shuttered Bakery", active: false)

      get "/api/v1/admin/companies/new_client"

      expect(response.parsed_body.fetch("client_capacity")).to include("count" => 1, "at_limit" => false)
    end

    it "with no limit, says so" do
      organization.update!(client_limit: nil)

      get "/api/v1/admin/companies/new_client"

      expect(response.parsed_body.dig("client_capacity", "message")).to eq("Your firm has 1 client. Your plan has no client limit.")
    end

    it "counts only the viewer's own firm" do
      organization.update!(client_limit: 5)
      other_organization.update!(client_limit: 1)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { other_owner }
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id) { other_company.id }

      get "/api/v1/admin/companies/new_client"
      expect(response.parsed_body.fetch("client_capacity")).to include("count" => 1, "limit" => 1, "at_limit" => true)

      expect { create_client(name: "Distant Second") }.not_to change(Company, :count)
      expect(response.parsed_body.fetch("code")).to eq("client_limit_reached")
    end
  end

  describe "paydays in the form" do
    it "previews the first three paydays and saves the client with exactly those paydays" do
      post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: biweekly }

      expect(response).to have_http_status(:ok)
      preview = response.parsed_body.fetch("payday_preview")
      shown = preview.fetch("paydays").pluck("pay_date")
      expect(shown).to eq(%w[2027-01-15 2027-01-29 2027-02-12])
      expect(preview.fetch("first_period_start")).to eq("2026-12-27")
      expect(preview.fetch("summary")).to eq("Every two weeks, pay periods ending every other Saturday, paid 6 days after the pay period ends.")
      expect(Company.where(name: "New client")).to be_empty
      expect(CompanyPaySchedule.count).to eq(0)

      expect { create_client }.to change(Company, :count).by(1).and change(CompanyPaySchedule, :count).by(1)
        .and change(CompanyWorkweek, :count).by(1)
      expect(response).to have_http_status(:created)
      company = Company.find(response.parsed_body.dig("company", "id"))
      schedule = company.company_pay_schedules.sole
      expect(schedule).to have_attributes(frequency: "biweekly", period_rule: "biweekly", period_anchor_date: Date.new(2026, 12, 27),
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 6, confirmation_status: "confirmed", confirmed_by_id: owner.id)
      expect(company.pay_frequency).to eq("biweekly")
      expect(real_paydays(company)).to eq(shown)
      expect(PaySchedule::NextPayday.for(company, today: Date.new(2027, 1, 2)).pay_date.iso8601).to eq("2027-01-15")
    end

    it "shows a holiday move the way the real payday will make it" do
      weekly = { frequency: "weekly", first_pay_date: "2027-01-18", pay_date_offset_days: 5 }

      post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: weekly }

      paydays = response.parsed_body.dig("payday_preview", "paydays")
      expect(paydays.first).to include("scheduled_on" => "2027-01-18", "pay_date" => "2027-01-15", "moved" => true)
      expect(paydays.first.fetch("reason")).to include("Jan 18")
      create_client(name: "Holiday Kite Shop", pay_schedule: weekly)
      expect(real_paydays(Company.find_by!(name: "Holiday Kite Shop"))).to eq(paydays.pluck("pay_date"))
    end

    it "saves twice-a-month paydays for the 15th and the end of the month" do
      semimonthly = { frequency: "semimonthly", first_pay_date: "2027-01-20", pay_date_offset_days: 5 }

      post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: semimonthly }
      shown = response.parsed_body.dig("payday_preview", "paydays").pluck("pay_date")
      create_client(name: "Twice Monthly Tailor", pay_schedule: semimonthly)

      expect(response).to have_http_status(:created)
      expect(real_paydays(Company.find_by!(name: "Twice Monthly Tailor"))).to eq(shown)
    end

    it "skipped (I don't know yet): the client is saved without a schedule" do
      expect { create_client(pay_schedule: nil) }.to change(Company, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(CompanyPaySchedule.count).to eq(0)
    end

    {
      "payday more than 7 days after the period" => { frequency: "weekly", first_pay_date: "2027-01-15", pay_date_offset_days: 9 },
      "twice a month on a date no period ends before" => { frequency: "semimonthly", first_pay_date: "2027-01-22", pay_date_offset_days: 5 },
      "monthly, which has no automatic dates" => { frequency: "monthly", first_pay_date: "2027-01-29", pay_date_offset_days: 0 },
      "no first payday" => { frequency: "biweekly", first_pay_date: "", pay_date_offset_days: 3 },
      "a schedule sent as text" => "weekly",
      "a schedule sent as a list" => %w[weekly 2027-01-15]
    }.each do |label, schedule|
      it "a schedule the rules refuse (#{label}) saves nothing" do
        post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: schedule }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("code")).to eq("pay_schedule_invalid")

        expect { create_client(pay_schedule: schedule) }.not_to change { [ Company.count, CompanyPaySchedule.count, AuditLog.count ] }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("code")).to eq("pay_schedule_invalid")
      end
    end

    it "a schedule refused after the client row is written leaves no half-saved client" do
      allow(CompanyPayScheduleChangeService).to receive(:call!) do |company:, **|
        expect(company).to be_persisted
        raise CompanyPayScheduleChangeService::ChangeError, "Effective date must be after the current configuration's effective date"
      end

      expect { create_client }.not_to change { [ Company.count, CompanyPaySchedule.count, CompanyWorkweek.count, AuditLog.count ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to start_with("Effective date must be after")
    end

    it "another firm's owner gets the client in their own firm, and never this firm's count" do
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { other_owner }
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id) { other_company.id }

      create_client(name: "Distant Bistro")

      expect(response).to have_http_status(:created)
      expect(Company.find_by!(name: "Distant Bistro").organization_id).to eq(other_organization.id)
      expect(organization.companies.where(name: "Distant Bistro")).to be_empty
    end
  end

  describe "review 1" do
    before { organization.update!(client_limit: nil) }

    let(:creation_rows) { AuditLog.where(action: "companies#create") }

    it "records one client-created row for a client saved with paydays, in the same transaction" do
      expect { create_client(name: "Harbor Kite Shop") }.to change(creation_rows, :count).by(1)

      company = Company.find_by!(name: "Harbor Kite Shop")
      expect(creation_rows.sole).to have_attributes(company_id: company.id, record_id: company.id, record_type: "companies",
        user_id: owner.id, organization_id: organization.id, subject_name: "Harbor Kite Shop")
      expect(AuditLog.where(company_id: company.id).where.not(action: "companies#create")).to exist
    end

    it "records one client-created row for a client saved without paydays" do
      expect { create_client(name: "Quiet Lantern Cafe", pay_schedule: nil) }.to change(creation_rows, :count).by(1)
      expect(creation_rows.sole.company_id).to eq(Company.find_by!(name: "Quiet Lantern Cafe").id)
    end

    it "writes no client-created row when the schedule fails after the client row is written" do
      allow(CompanyPayScheduleChangeService).to receive(:call!).and_raise(CompanyPayScheduleChangeService::ChangeError, "No")

      expect { create_client }.not_to change(AuditLog, :count)
    end

    it "the payday preview saves nothing and writes no history row" do
      expect { post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: biweekly } }
        .not_to change { [ AuditLog.count, Company.count, CompanyPaySchedule.count ] }
      expect(response).to have_http_status(:ok)
    end

    it "answers Save with the schedule and first paydays the server saved" do
      create_client(name: "Saved Dates Diner")

      saved = response.parsed_body.fetch("pay_schedule")
      expect(saved).to include("frequency" => "biweekly", "first_period_start" => "2026-12-27")
      expect(saved.fetch("paydays").pluck("pay_date")).to eq(%w[2027-01-15 2027-01-29 2027-02-12])
      expect(real_paydays(Company.find_by!(name: "Saved Dates Diner"))).to eq(saved.fetch("paydays").pluck("pay_date"))

      create_client(name: "No Dates Diner", pay_schedule: nil)
      expect(response.parsed_body.fetch("pay_schedule")).to be_nil
    end

    it "a repeated Create with the same request key returns the first client" do
      key = "form-key-0001"
      post "/api/v1/admin/companies", params: { company: { name: "Twice Clicked Bakery" }, pay_schedule: biweekly, request_key: key }
      expect(response).to have_http_status(:created)
      first_id = response.parsed_body.dig("company", "id")

      expect {
        post "/api/v1/admin/companies", params: { company: { name: "Twice Clicked Bakery" }, pay_schedule: biweekly, request_key: key }
      }.not_to change { [ Company.count, CompanyPaySchedule.count, AuditLog.count ] }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("repeated" => true)
      expect(response.parsed_body.dig("company", "id")).to eq(first_id)
      expect(response.parsed_body.dig("pay_schedule", "paydays").pluck("pay_date")).to eq(%w[2027-01-15 2027-01-29 2027-02-12])
    end

    it "a repeat with changes says the client is already there and the changes weren't saved" do
      key = "form-key-edited"
      sent = { company: { name: "Dropped Answer Cafe", email: "old@harbor.test" }, pay_schedule: biweekly, request_key: key }
      post "/api/v1/admin/companies", params: sent
      expect(response).to have_http_status(:created)
      first = Company.find(response.parsed_body.dig("company", "id"))

      [
        sent.deep_merge(company: { email: "payroll@harbor.test" }),
        sent.deep_merge(company: { name: "Renamed Cafe" }),
        sent.deep_merge(pay_schedule: { first_pay_date: "2027-01-22" }),
        sent.except(:pay_schedule)
      ].each do |changed|
        expect { post "/api/v1/admin/companies", params: changed }
          .not_to change { [ Company.count, CompanyPaySchedule.count, AuditLog.count ] }
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "client_already_added", "company_id" => first.id)
        expect(response.parsed_body.fetch("error")).to include("“Dropped Answer Cafe” was already added", "wasn't saved")
      end
      expect(first.reload).to have_attributes(name: "Dropped Answer Cafe", email: "old@harbor.test")

      post "/api/v1/admin/companies", params: sent
      expect(response).to have_http_status(:ok)

      history = AuditLog.find_by!(action: "companies#create", record_id: first.id)
      expect(history.metadata.fetch("form_digest")).to match(/\A\h{64}\z/)
    end

    it "the repeat answers with the first client even when that client filled the firm's last spot" do
      organization.update!(client_limit: Company.where(organization: organization).count + 1)
      key = "form-key-limit"
      post "/api/v1/admin/companies", params: { company: { name: "Last Spot Grill" }, request_key: key }
      expect(response).to have_http_status(:created)

      post "/api/v1/admin/companies", params: { company: { name: "Last Spot Grill" }, request_key: key }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("company", "name")).to eq("Last Spot Grill")
    end

    it "a different key, or another person's key, makes a new client" do
      post "/api/v1/admin/companies", params: { company: { name: "Key One Noodles" }, request_key: "form-key-aaaa" }
      expect { post "/api/v1/admin/companies", params: { company: { name: "Key Two Noodles" }, request_key: "form-key-bbbb" } }
        .to change(Company, :count).by(1)

      second_owner = create(:user, organization: organization, company: home_company, role: "admin")
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { second_owner }
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id) { second_owner.id }
      expect { post "/api/v1/admin/companies", params: { company: { name: "Key Three Noodles" }, request_key: "form-key-aaaa" } }
        .to change(Company, :count).by(1)
      expect(response).to have_http_status(:created)
    end

    it "shows the server's reason for a year the holiday calendar doesn't cover" do
      post "/api/v1/admin/companies/payday_preview",
        params: { pay_schedule: { frequency: "weekly", first_pay_date: "2046-01-05", pay_date_offset_days: 5 } }

      expect(response).to have_http_status(:ok)
      first = response.parsed_body.dig("payday_preview", "paydays", 0)
      expect(first).to include("calendar_unavailable" => true, "pay_date" => "2046-01-05")
      expect(first.fetch("reason")).to include("2046 isn't supported")
    end
  end

  it "sends no email, invite or outside call when a client is added" do
    %i[new start].each { |opener| allow(Net::HTTP).to receive(opener) { raise "outside call from adding a client" } }
    ActionMailer::Base.deliveries.clear
    enqueued = []
    record = ->(*, payload) { enqueued << payload[:job]&.class&.name }

    ActiveSupport::Notifications.subscribed(record, /\Aenqueue(_all|_at)?\.active_job\z/) do
      create_client
      expect(response).to have_http_status(:created)
      create_client(name: "Second Quiet Client", pay_schedule: nil)
    end

    expect(response).to have_http_status(:created)
    expect(ActionMailer::Base.deliveries).to be_empty
    expect(enqueued).to be_empty
    expect(User.where(organization: organization).count).to eq(1)
  end
end
