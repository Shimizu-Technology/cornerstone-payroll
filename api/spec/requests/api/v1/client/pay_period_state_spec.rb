# frozen_string_literal: true

require "rails_helper"

# Every client endpoint that describes a pay period gives it the same state,
# and calls its pay date expected only while no pay period has that date.
RSpec.describe "Client pay period state", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, payroll_intake_source_types: %w[mosa_revel]) }
  let(:staff) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:manager) { create(:user, company: company, organization: company.organization, role: "client", created_at: 1.year.ago) }
  let(:dates) { { start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12) } }
  let(:pay_date) { Date.new(2026, 12, 18) }
  let(:facts) { %w[client_state pay_date_expected] }

  before do
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    create(:company_assignment, user: manager, company: company)
    company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1))
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: staff)
    on_guam_day(14)
  end

  after { travel_back }

  def on_guam_day(day) = travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, day, 9))

  def run!(**attributes) = create(:pay_period, company: company, **dates, pay_date: pay_date, **attributes)

  def record!(status, files: false, **attributes)
    record = PayrollSubmissionPeriod.create!(company: company, **dates, pay_date: pay_date, source: "schedule", status: "waiting_for_files", **attributes)
    if files
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, manager, company)
      post "/api/v1/client/payroll_submission_periods/#{record.id}/submissions",
        params: { revel_payroll: synthetic_pdf, no_changes: true, workbook_choice: "none" }
      expect(response).to have_http_status(:created), response.body
    end
    record.reload.update_columns(status: status)
    record
  end

  def publish_review!
    ensure_verified_test_tax_years(2026)
    company.update!(client_payroll_approval_required: true)
    run = run!(status: "calculated", calculated_at: Time.current)
    create(:payroll_item, pay_period: run, company: company, employee: create(:employee, company: company), gross_pay: 900, net_pay: 730)
    PayrollReview::RevisionService.new(pay_period: run, actor: nil).issue!
    run.update!(status: "approved")
    PayrollReview::RevisionService.new(pay_period: run).publish!
  end

  def fetch(path, controller)
    stub_portal_user(controller, manager, company)
    get "/api/v1/client/#{path}"
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  # What each endpoint says about this period; nil where it isn't offered.
  def answers
    list = fetch("payroll_submission_periods", Api::V1::Client::PayrollSubmissionPeriodsController).fetch("data")
    row = list.find { |candidate| candidate["end_date"] == dates[:end_date].iso8601 }
    detail = fetch("payroll_submission_periods/#{row.fetch('ref')}", Api::V1::Client::PayrollSubmissionPeriodsController).fetch("data")
    open_period = fetch("pay_periods", Api::V1::Client::PayPeriodsController).fetch("open_period")
    action = fetch("dashboard_summary", Api::V1::Client::DashboardSummariesController).dig("data", "next_action")
    about = ->(period) { period if period && period["end_date"] == dates[:end_date].iso8601 }
    { list: row, detail: detail, open_period: about.(open_period), next_action: about.(action) }
  end

  without_portal_files = ->(spec) { spec.company.update!(payroll_intake_source_types: []) }
  everywhere = %i[list detail open_period next_action]
  files_pages = %i[list detail]
  {
    "not open yet" => [ ->(s) { s.on_guam_day(7) }, "not_open", true, everywhere ],
    "not open yet, with a real pay period" => [ ->(s) { s.on_guam_day(7); s.run! }, "not_open", false, everywhere ],
    "open and waiting" => [ ->(_s) { }, "waiting_for_files", true, everywhere ],
    "open and waiting, with a real pay period" => [ ->(s) { s.run! }, "waiting_for_files", false, everywhere ],
    "files requested" => [ lambda { |s|
      PortalFileRequest.create!(company: s.company, payroll_submission_period: s.record!("received", files: true), title: "Signed timesheet",
        category: "payroll_source", requested_by: s.staff, client_portal_thread: s.create(:client_portal_thread, company: s.company), status: "requested")
    }, "files_requested", true, everywhere ],
    "files sent" => [ ->(s) { s.record!("submitted", files: true) }, "files_sent", true, everywhere ],
    "files received" => [ ->(s) { s.record!("received", files: true) }, "files_received", true, everywhere ],
    "files in review" => [ ->(s) { s.record!("in_review", files: true) }, "files_in_review", true, everywhere ],
    "files in review, with a real pay period" => [ ->(s) { s.record!("in_review", files: true); s.run! }, "files_in_review", false, everywhere ],
    "a draft shared before a pay period exists" => [ ->(s) { s.record!("draft_ready", files: true) }, "draft_shared", true, everywhere ],
    # The approval card is about the pay run itself, so it carries no period state.
    "a payroll preview shared" => [ ->(s) { s.publish_review! }, "pending", false, files_pages + [ :open_period ] ],
    "nothing started, no portal files" => [ without_portal_files, "not_started", true, everywhere ],
    "a real pay period with no files" => [ ->(s) { without_portal_files.(s); s.run! }, "preparing", false, everywhere ],
    "two pay periods with the same dates" => [ ->(s) { without_portal_files.(s); 2.times { s.run! } }, "preparing", false, everywhere ],
    "committed" => [ ->(s) { s.run!(status: "committed", committed_at: Time.current) }, "committed", false, files_pages ],
    "voided" => [ lambda { |s|
      run = s.run!(status: "committed", committed_at: Time.current)
      s.record!("in_review", files: false, pay_period: run)
      run.update_column(:correction_status, "voided")
    }, "voided", false, files_pages ]
  }.each do |name, (setup, state, expected, offered_by)|
    it "says the same everywhere for #{name}" do
      setup.call(self)
      said = answers
      expect(said.compact.keys).to include(*offered_by)
      offered_by.each { |place| expect(said.fetch(place).slice(*facts)).to eq("client_state" => state, "pay_date_expected" => expected), place.to_s }
      expect(said[:open_period]).to be_nil if offered_by == files_pages
      # Home says "Sent <time>" from the same field the payday page uses.
      expect(said[:open_period]["last_submitted_at"]).to eq(said[:detail]["last_submitted_at"]) if said[:open_period]
    end
  end

  it "shows a voided run's own pay date, never one from the schedule" do
    run = run!(status: "committed", committed_at: Time.current, pay_date: Date.new(2026, 12, 17))
    record!("submitted", pay_period: run)
    run.update_column(:correction_status, "voided")
    said = answers
    %i[list detail].each do |place|
      expect(said.fetch(place)).to include("pay_date" => "2026-12-17", "pay_date_expected" => false), place.to_s
      expect(said.fetch(place).dig("firm_schedule", "pay_date")).to eq("2026-12-17"), place.to_s
    end

    # Staff keep the date they had: the one the replacement run would use.
    catalog = PayrollSubmissions::Catalog.new(company: company)
    row = PayrollSubmissions::Serializer.new(current_user: staff, catalog: catalog).summaries(catalog.entries).find { |candidate| candidate[:end_date] == dates[:end_date] }
    expect(row[:pay_date]).to eq(pay_date)
    expect(row.as_json.dig("firm_schedule", "pay_date")).to eq(pay_date.iso8601)
  end

  it "keeps the state out of staff answers" do
    catalog = PayrollSubmissions::Catalog.new(company: company)
    rows = PayrollSubmissions::Serializer.new(current_user: staff, catalog: catalog).summaries(catalog.entries)
    expect(rows).to be_present
    rows.each { |row| expect(row.keys).not_to include(:client_state, :pay_date_expected) }
  end
end
