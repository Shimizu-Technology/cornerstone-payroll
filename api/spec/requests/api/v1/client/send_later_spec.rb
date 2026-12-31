# frozen_string_literal: true

require "rails_helper"

# "I'll send this later": the files go now, payroll waits for the entry, and
# the client adds it without sending the files again.
RSpec.describe "An every-payday entry sent later", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, organization: org, role: "client", created_at: 1.year.ago) }
  let(:staff) { create(:user, company: company, organization: org, role: "accountant", created_at: 1.year.ago) }
  let(:worker) { create(:employee, company: company, first_name: "Avery", last_name: "Sample", pay_rate: 15) }
  let(:rate) { create(:employee_wage_rate, employee: worker, rate: 15) }
  let(:owner) { create(:employee, :salary, company: company, first_name: "Jordan", last_name: "Owner", salary_type: "variable", pay_rate: 0) }
  let!(:hours_entry) { PayrollStandingChange.create!(company: company, employee: worker, employee_wage_rate: rate, kind: "extra_hours", required: false, position: 1) }
  let!(:owner_entry) { PayrollStandingChange.create!(company: company, employee: owner, kind: "owner_pay", required: true, position: 2) }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let(:url) { "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15" }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    [ staff, client ].each { |user| create(:company_assignment, user: user, company: company) }
    as_client
  end
  after { travel_back }

  def as_client(user = client, target = company)
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, user, target)
  end

  def data = response.parsed_body.fetch("data")

  def hours_later = { kind: "extra_hours", standing_change_id: hours_entry.id, employee_id: worker.id, employee_wage_rate_id: rate.id, later: true }
  def owner_later = { kind: "owner_pay", standing_change_id: owner_entry.id, employee_id: owner.id, later: true }
  def owner_paid = owner_later.except(:later).merge(amount: "900")

  def send_files(*rows, **params)
    post "#{url}/submissions", params: { revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: true, notes: "Thanks", changes: rows.to_json }.merge(params)
  end

  def answer(revision: 1, idempotency_key: nil, **fields)
    post "#{url}/answer_later", params: { answer: { standing_change_id: hours_entry.id, regular_hours: "8", overtime_hours: "0", shown_rate: "15.0" }.merge(fields),
      based_on_revision: revision, idempotency_key: idempotency_key }, as: :json
  end

  def expected = PayrollExpectedEntries.new(run.reload).payload

  it "says 40 hours a week is the client's only overtime rule just when it is" do
    only_forty = -> { get(url) && data.dig("extra_hours_config", "overtime_past_40_only") }
    expect(only_forty.call).to be(true)
    workweek = CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "legacy_system_default", confirmation_status: "needs_confirmation", effective_on: Date.new(2026, 1, 1))
    expect(only_forty.call).to be(true)
    workweek.update!(daily_overtime_threshold_hours: 8)
    expect(only_forty.call).to be(false)
    workweek.update!(daily_overtime_threshold_hours: nil, weekly_overtime_threshold_hours: 35)
    expect(only_forty.call).to be(false)
    # Back to 40, then a daily limit that starts partway through this payday.
    workweek.update!(weekly_overtime_threshold_hours: 40, ends_on: Date.new(2026, 11, 8))
    later = CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", daily_overtime_threshold_hours: 8,
      source: "legacy_system_default", confirmation_status: "needs_confirmation", effective_on: Date.new(2026, 11, 9))
    expect(only_forty.call).to be(false)
    later.update!(effective_on: Date.new(2026, 11, 16))
    expect(only_forty.call).to be(true)
  end

  it "sends the files, tells both sides what is still coming, and holds the payroll" do
    send_files(hours_later, owner_later)
    expect(response).to have_http_status(:created), response.body
    expect(data["still_needed"].pluck("text")).to eq([ "hours for Avery Sample", "pay for Jordan Owner" ])
    expect(PayrollSubmission.sole.change_rows).to all(include("later" => true))
    # Avery's entry isn't required every payday, and still holds this one.
    expect(expected[:outstanding]).to eq([ "Waiting for Avery Sample's hours", "Waiting for Jordan Owner's pay" ])
    expect(expected[:people][:owed]).to eq(expected[:outstanding])
    submission = PayrollSubmission.sole
    submission.period.transition!("resolve_source", actor: staff, submission: submission, note: "Entered by hand")
    run.reload.update!(status: "calculated", calculated_at: Time.current)
    expect { PayPeriodLifecycleService.new(pay_period: run, actor: nil).approve! }
      .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Waiting for Avery Sample's hours/)
  end

  it "says on Home what is still needed, and who can add it" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: staff)
    send_files(hours_later, owner_paid)
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    create(:company_assignment, user: viewer, company: company)
    { client => true, viewer => false }.each do |user, can_act|
      stub_portal_user(Api::V1::Client::DashboardSummariesController, user, company)
      get "/api/v1/client/dashboard_summary"
      expect(data["next_action"]).to include("kind" => "waiting_on_cornerstone", "can_act" => can_act, "still_needed" => [ a_hash_including("text" => "hours for Avery Sample") ])
    end
  end

  it "adds the hours later in a new version with the same files and every other answer" do
    send_files(hours_later, owner_paid)
    first = PayrollSubmission.sole
    expect { answer(idempotency_key: "later-1") }.to change(PayrollSubmission, :count).by(1).and change(ClientDocument, :count).by(0)
    expect(response).to have_http_status(:created), response.body
    second = PayrollSubmission.order(:revision).last
    expect(second.submission_documents.map { |link| [ link.role, link.sha256, link.client_document_id ] })
      .to eq(first.submission_documents.map { |link| [ link.role, link.sha256, link.client_document_id ] })
    expect(second).to have_attributes(notes: "Thanks", workbook_choice: "none", no_changes: true)
    expect(second.change_rows.second).to eq(first.change_rows.second)
    expect(second.change_rows.first).to include("hours" => "8", "regular_hours" => "8", "wage_rate" => "15.0").and(satisfy { |row| !row.key?("later") })
    expect(data["still_needed"]).to eq([])
    # Pressing twice sends once.
    expect { answer(idempotency_key: "later-1") }.not_to change(PayrollSubmission, :count)
    expect(response.parsed_body["outcome"]).to eq("replayed")
  end

  it "keeps an earlier answer as it was, even one that couldn't be sent again now" do
    send_files(hours_later, owner_paid, { kind: "wage_change", employee_id: worker.id, new_wage: "17", wage_unit: "hourly" }, no_changes: false)
    expect(response).to have_http_status(:created), response.body
    worker.update_columns(pay_rate: 17)
    rate.update_columns(rate: 17)
    EmployeeWageRateVersion.where(employee_wage_rate_id: rate.id).update_all(rate: 17)
    answer(shown_rate: "17.0")
    expect(response).to have_http_status(:created), response.body
    expect(PayrollSubmission.order(:revision).last.change_rows.last).to include("kind" => "wage_change", "new_wage" => "17.00")
  end

  it "refuses an out-of-date page, an entry nobody is waiting for, and hours that aren't hours" do
    send_files(hours_later, owner_paid)
    answer(revision: 7)
    expect(response).to have_http_status(:conflict)
    answer(standing_change_id: owner_entry.id, amount: "100")
    expect(response).to have_http_status(:conflict)
    answer(regular_hours: "0")
    expect(response).to have_http_status(:unprocessable_entity)
    answer(shown_rate: "99")
    expect(response.parsed_body["error"]).to include("is now $15.00")
    expect(PayrollSubmission.count).to eq(1)
  end

  it "lets the client say none this payday only where that's allowed" do
    send_files(hours_later, owner_later)
    owner_entry.update!(allow_none: false)
    answer(standing_change_id: owner_entry.id, skipped: true)
    expect(response).to have_http_status(:unprocessable_entity)
    answer(skipped: true)
    expect(response).to have_http_status(:created), response.body
    expect(data["still_needed"].pluck("text")).to eq([ "pay for Jordan Owner" ])
  end

  it "accepts later only for an every-payday entry, and not as the only change under Yes" do
    send_files(owner_paid, { kind: "paid_leave", employee_id: worker.id, hours: "8", later: true }, no_changes: false)
    expect(response.parsed_body["error"]).to include("Only an every-payday entry can be sent later")
    send_files(hours_later, owner_later, no_changes: false)
    expect(response.parsed_body["error"]).to include("Anything else changed?")
  end

  it "lets staff settle it with a reason, and not without one" do
    send_files(hours_later, owner_paid)
    stub_portal_user(Api::V1::Admin::PayrollEntryResolutionsController, staff, company)
    resolve = ->(note) { post "/api/v1/admin/pay_periods/#{run.id}/entry_resolutions", params: { payroll_standing_change_id: hours_entry.id, note: note }, as: :json }
    resolve.call("")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Write why")
    resolve.call("Client called: no hours after all")
    expect(response).to have_http_status(:ok), response.body
    expect(expected[:fields].first).to include(status: "none", note: "Client called: no hours after all")
    get url
    expect(data["still_needed"]).to eq([])
  end

  it "stops waiting once staff enter the hours" do
    send_files(hours_later, owner_paid)
    create(:payroll_item, pay_period: run, employee: worker, hours_worked: 8, wage_rate_hours: [ { employee_wage_rate_id: rate.id, rate: 15, regular_hours: 8 } ])
    expect(expected[:fields].first).to include(status: "filled", waiting_label: "Waiting for Avery Sample's hours")
    expect(expected[:outstanding]).to eq([ "Jordan Owner · Pay this period" ])
  end

  it "is closed to view-only clients, employees and other companies" do
    send_files(hours_later, owner_paid)
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    create(:company_assignment, user: viewer, company: company)
    as_client(viewer)
    answer
    expect(response).to have_http_status(:forbidden)
    other = create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ])
    outsider = create(:user, company: other, organization: org, role: "client")
    create(:company_assignment, user: outsider, company: other)
    as_client(outsider, other)
    post "/api/v1/client/payroll_submission_periods/#{PayrollSubmissionPeriod.sole.id}/answer_later", params: { answer: { standing_change_id: hours_entry.id }, based_on_revision: 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    employee_login = create(:user, company: company, organization: org, role: "employee")
    as_client(employee_login)
    answer
    expect(response).to have_http_status(:forbidden)
    expect(PayrollSubmission.count).to eq(1)
  end
end
