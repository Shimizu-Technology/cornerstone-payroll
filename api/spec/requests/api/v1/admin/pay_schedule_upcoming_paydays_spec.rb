# frozen_string_literal: true

require "rails_helper"

# Coming paydays and the Files due / Approve by preview on Pay schedule
# (piece 4b). Read only: nothing here saves a schedule.
RSpec.describe "GET /api/v1/admin/pay_schedule_settings/upcoming_paydays", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:path) { "/api/v1/admin/pay_schedule_settings/upcoming_paydays" }
  let(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen", pay_frequency: "biweekly") }
  let!(:admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_up_admin") }
  let(:other_firm) { create(:organization, name: "Other Firm") }
  let!(:other_company) { create(:company, organization: other_firm, name: "Other Firm Client") }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  def headers_for(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company_id.to_s, "X-Organization-Id" => user.organization_id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def firm_ops_on!(target = company)
    CompanyModuleSwitch.create!(company: target, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  # Every two weeks from Sun Nov 1, 2026, paid six days after the period ends (Fridays).
  def biweekly!(files: nil, approval: nil, target: company)
    target.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1),
      client_files_due_days_before_payday: files, client_approval_due_days_before_payday: approval)
  end

  def upcoming(params = {}, as: admin, company_id: company.id)
    get path, params: params, headers: headers_for(as, company_id: company_id)
  end

  def rows(params = {})
    upcoming(params)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("upcoming_paydays")
  end

  def expected_dates(row, schedule)
    dates = PayrollOperationalDeadlines.call(end_date: Date.iso8601(row["end_date"]), pay_date: Date.iso8601(row["pay_date"]), schedule: schedule)
    [ dates.files_due_on.iso8601, dates.approval_due_on.iso8601 ]
  end

  it "lists the next paydays with Files due and Approve by, matching the saved schedule's own dates" do
    firm_ops_on!
    schedule = biweekly!(files: 3, approval: 1)

    list = rows
    expect(list.size).to eq(6)
    expect(list.first).to include("start_date" => "2026-11-29", "end_date" => "2026-12-12", "pay_date" => "2026-12-18")
    expect(list.map { |row| row["start_date"] }).to eq(%w[2026-11-29 2026-12-13 2026-12-27 2027-01-10 2027-01-24 2027-02-07])
    list.each { |row| expect([ row["files_due_on"], row["approval_due_on"] ]).to eq(expected_dates(row, schedule)) }
    expect(list.first).to include("files_due_on" => "2026-12-15", "approval_due_on" => "2026-12-17")

    get "/api/v1/admin/pay_schedule_settings", headers: headers_for(admin)
    next_cycle = response.parsed_body.dig("pay_schedule_settings", "next_firm_schedule")
    expect(next_cycle.slice("files_due_on", "approval_due_on", "pay_date")).to eq(list.first.slice("files_due_on", "approval_due_on", "pay_date"))
  end

  describe "a period that has ended but isn't paid yet" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }

    # These examples set their own Guam time in place of the file's Dec 7.
    def at_guam(*args)
      travel_back
      travel_to(guam.local(*args))
    end

    it "lists its payday first, with its Files due and Approve by, here and in the schedule's next firm dates" do
      firm_ops_on!
      biweekly!(files: 3, approval: 1)
      at_guam(2026, 12, 14, 9)
      list = rows
      expect(list.size).to eq(6)
      expect(list.first).to include("start_date" => "2026-11-29", "end_date" => "2026-12-12", "pay_date" => "2026-12-18",
        "files_due_on" => "2026-12-15", "approval_due_on" => "2026-12-17")
      expect(list.second).to include("start_date" => "2026-12-13", "end_date" => "2026-12-26")

      get "/api/v1/admin/pay_schedule_settings", headers: headers_for(admin)
      expect(response.parsed_body.dig("pay_schedule_settings", "next_firm_schedule"))
        .to include("start_date" => "2026-11-29", "files_due_on" => "2026-12-15", "approval_due_on" => "2026-12-17", "pay_date" => "2026-12-18")
    end

    it "keeps the payday through its own date and drops it the next day, in Guam time" do
      firm_ops_on!
      biweekly!(files: 3, approval: 1)
      # 11:30 pm on payday in Guam is still Dec 18 there (1:30 pm UTC).
      at_guam(2026, 12, 18, 23, 30)
      expect(rows.first).to include("start_date" => "2026-11-29", "pay_date" => "2026-12-18")
      # 12:30 am on Dec 19 in Guam is still Dec 18 in UTC.
      at_guam(2026, 12, 19, 0, 30)
      expect(Time.now.utc.to_date).to eq(Date.new(2026, 12, 18))
      list = rows
      expect(list.first).to include("start_date" => "2026-12-13", "end_date" => "2026-12-26")
      expect(list.size).to eq(6)
    end
  end

  it "previews unsaved days only from the date the change would take effect, and saves nothing" do
    firm_ops_on!
    schedule = biweekly!(files: 3, approval: 1)

    list = rows(files_due_days: 5, approval_due_days: 2, effective_on: "2026-12-13")
    expect(list.first).to include("start_date" => "2026-11-29", "files_due_on" => "2026-12-15", "approval_due_on" => "2026-12-17")
    changed = list.drop(1)
    expect(changed.first["start_date"]).to eq("2026-12-13")
    preview = Struct.new(:client_files_due_days_before_payday, :client_approval_due_days_before_payday).new(5, 2)
    changed.each { |row| expect([ row["files_due_on"], row["approval_due_on"] ]).to eq(expected_dates(row, preview)) }
    expect(changed.map { |row| row["files_due_on"] }).not_to eq(rows.drop(1).map { |row| row["files_due_on"] })
    expect(schedule.reload).to have_attributes(client_files_due_days_before_payday: 3, client_approval_due_days_before_payday: 1)

    # Blank means the default, for every period when no effective date is given.
    defaults = rows(files_due_days: "", approval_due_days: "")
    defaults.each { |row| expect([ row["files_due_on"], row["approval_due_on"] ]).to eq(expected_dates(row, nil)) }
  end

  it "keeps a per-period date set by hand" do
    firm_ops_on!
    biweekly!(files: 3, approval: 1)
    PayrollSubmissionPeriod.create!(source: "schedule", company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
      pay_date: Date.new(2026, 12, 18), files_due_on: Date.new(2026, 12, 14))

    first = rows(files_due_days: 6).first
    expect(first).to include("files_due_on" => "2026-12-14", "files_due_overridden" => true)
  end

  it "says what the schedule gives for a period whose payday someone set to another date, and only for that period" do
    biweekly!
    PayrollSubmissionPeriod.create!(source: "schedule", company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
      pay_date: Date.new(2026, 12, 16))

    list = rows
    expect(list.first).to include("pay_date" => "2026-12-16", "schedule_pay_date" => "2026-12-18")
    expect(list.drop(1)).to all(satisfy { |row| !row.key?("schedule_pay_date") })
  end

  it "lists paydays without deadlines while the firm payroll tools are off" do
    biweekly!(files: 3, approval: 1)
    upcoming({ count: 2 })
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body["firm_ops_enabled"]).to be(false)
    expect(body["upcoming_paydays"].size).to eq(2)
    expect(body["upcoming_paydays"].first).to eq("start_date" => "2026-11-29", "end_date" => "2026-12-12", "pay_date" => "2026-12-18")
    expect(body["upcoming_paydays"].last.keys).to eq(%w[start_date end_date pay_date])
  end

  it "says why there are none when paydays are set by hand" do
    company.company_pay_schedules.create!(frequency: "monthly", period_rule: "manual", pay_date_rule: "manual", timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 11, 1))
    upcoming
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("upcoming_paydays" => [], "reason" => a_string_including("No automatic pay schedule"))
  end

  it "says why there are none when the periods are automatic but the pay date is set by hand" do
    firm_ops_on!
    company.company_pay_schedules.create!(frequency: "weekly", period_rule: "weekly", period_start_weekday: 0, pay_date_rule: "manual",
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1))
    upcoming
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("upcoming_paydays" => [], "reason" => a_string_including("pay date is set by hand"))
  end

  it "refuses days outside 0 to 31 and dates that aren't dates" do
    firm_ops_on!
    biweekly!
    [ { files_due_days: 32 }, { approval_due_days: -1 }, { files_due_days: "three" }, { effective_on: "next week" }, { count: "many" } ].each do |params|
      upcoming(params)
      expect(response).to have_http_status(:unprocessable_entity), params.inspect
    end
  end

  # The same days produce the same dates on every pay frequency, so a client
  # who changes nothing keeps every date worked out from the saved value.
  {
    "weekly" => { frequency: "weekly", period_rule: "weekly", period_start_weekday: 0, pay_date_rule: "days_after_period_end", pay_date_offset_days: 5 },
    "every two weeks" => { frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0, period_anchor_date: Date.new(2026, 11, 1),
      pay_date_rule: "days_after_period_end", pay_date_offset_days: 6 },
    "twice a month" => { frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "days_after_period_end", pay_date_offset_days: 5 },
    "twice a month on set weekdays" => { frequency: "semimonthly", period_rule: "semimonthly_nth_weekdays", semimonthly_weekday: 3,
      semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4, pay_date_rule: "days_after_period_end", pay_date_offset_days: 0 }
  }.each do |label, attributes|
    it "gives the same dates with and without the saved days sent back (#{label})" do
      firm_ops_on!
      [ [ 3, 1 ], [ nil, nil ], [ 9, 4 ] ].each do |files, approval|
        CompanyPaySchedule.where(company_id: company.id).delete_all
        schedule = company.company_pay_schedules.create!(attributes.merge(timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1),
          client_files_due_days_before_payday: files, client_approval_due_days_before_payday: approval))

        saved = rows
        expect(saved).not_to be_empty
        expect(rows(files_due_days: files.to_s, approval_due_days: approval.to_s, effective_on: "2026-11-01")).to eq(saved)
        saved.each { |row| expect([ row["files_due_on"], row["approval_due_on"] ]).to eq(expected_dates(row, schedule)) }
        expect(schedule.reload).to have_attributes(client_files_due_days_before_payday: files, client_approval_due_days_before_payday: approval)
      end
    end
  end

  describe "who can read it" do
    before do
      firm_ops_on!
      biweekly!(files: 3, approval: 1)
      firm_ops_on!(other_company)
      biweekly!(files: 3, approval: 1, target: other_company)
    end

    it "lets firm staff who can open the client read it, including accountants" do
      accountant = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_up_accountant")
      create(:company_assignment, user: accountant, company: company)
      upcoming(as: accountant)
      expect(response).to have_http_status(:ok), response.body
    end

    it "never answers for another firm's client" do
      upcoming(company_id: other_company.id)
      expect(response.status).to be_in([ 403, 404 ]), response.body
      expect(response.body).not_to include("upcoming_paydays")
    end

    it "never answers for a client of this firm the staff member isn't assigned to" do
      second = create(:company, organization: organization, name: "Harbor Finch Market")
      accountant = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_up_assigned")
      create(:company_assignment, user: accountant, company: company)
      upcoming(as: accountant, company_id: second.id)
      expect(response.status).to be_in([ 403, 404 ]), response.body
    end

    it "refuses a view-only client, a client manager and an employee" do
      viewer = create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", organization: organization,
        company: company, clerk_id: "user_up_viewer")
      manager = create(:user, :with_client_assignment, role: :client, client_access_level: "manager", organization: organization,
        company: company, clerk_id: "user_up_manager")
      employee = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_up_employee")
      [ viewer, manager, employee ].each do |caller|
        upcoming(as: caller)
        expect(response).to have_http_status(:forbidden), "#{caller.role}/#{caller.client_access_level}: #{response.status} #{response.body}"
        expect(response.body).not_to include("upcoming_paydays")
      end
    end
  end
end
