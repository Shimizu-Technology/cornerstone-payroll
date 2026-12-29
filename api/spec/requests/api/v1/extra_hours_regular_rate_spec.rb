# frozen_string_literal: true

require "rails_helper"
require "csv"

# Extra hours at the regular pay rate, for an hourly person with no saved job.
# Made-up people and companies only.
RSpec.describe "Extra hours at the regular pay rate", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:stored_objects) { {} }
  let(:storage) do
    entries = stored_objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? File.binread(data.path) : data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).byteslice(0, max_bytes) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end
  let(:company) do
    create(:company, organization: organization, name: "Synthetic Grill Co", pay_frequency: "biweekly",
      payroll_intake_source_types: [ "cornerstone_workbook" ])
  end
  let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
  let(:client_user) do
    user = create(:user, organization: organization, company: company, role: "client")
    CompanyAssignment.create!(user: user, company: company)
    user
  end
  let!(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: staff, confirmed_at: Time.current, notes: "Confirmed Sunday workweek")
  end
  let!(:pay_period) do
    create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 6, 14),
      end_date: Date.new(2026, 6, 27), pay_date: Date.new(2026, 7, 3), status: "draft")
  end
  # Ken has no saved job: payroll pays him at his own $18.00/hr.
  let!(:ken) { create(:employee, company: company, first_name: "Ken", last_name: "Sample", pay_rate: 18.00) }
  let(:ref) { "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}" }

  before do
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 6, 28))
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
    stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
  end

  def workbook(week1:, week2:)
    csv_body = CSV.generate do |csv|
      csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
      csv << [ ken.id, ken.full_name, week1, week2, "", "", "", "", "", "", "", "", "", "", "", "" ]
    end
    portal_hours_upload(csv_body, period: pay_period, name: "hours.xlsx")
  end

  def send_hours(hours: "6.50", workweek: 2, based_on: nil, rows: nil, **extra)
    rows ||= [ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: hours, workweek: workweek }.merge(extra) ]
    post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
      params: { payroll_workbook: workbook(week1: "45.00", week2: "35.00"), no_changes: rows.empty?.to_s,
        changes: with_shown_rates(rows, end_date: pay_period.end_date).to_json, based_on_revision: based_on }.compact
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("data", "submissions", 0, "id")
  end

  # A newer send replaces the package staff already imported, with a reason.
  def preview(submission_id, replaces: nil)
    params = { submission_id: submission_id }
    params.merge!(supersedes_package_id: replaces.dig("source_package", "package_id"), supersession_reason: "Client sent an update") if replaces
    post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: params, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def apply(body, hours: "6.50", workweek: 2, decision: "apply", reason: nil)
    rows = Array(body.dig("client_change_prefill", "rows"))
    token = rows.find { |row| row["change_index"] == 0 }&.fetch("preview_token", nil)
    reviewed = rows.empty? ? [] : [ { change_index: 0, hours: hours, workweek: workweek, preview_token: token, decision: decision, reason: reason }.compact ]
    post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
      params: { import_id: body.fetch("import_id"), portal_source_id: body.dig("portal_source", "selection_id"), confirm_client_changes: true,
        reviewed_changes: reviewed },
      as: :json
  end

  it "pays 6.50 extra hours in week 2 at Ken's own rate: 80.00 regular + 6.50 overtime at $18.00 = $1,615.50 (+$130.50)" do
    submission_id = send_hours
    sent = PayrollSubmission.find(submission_id).change_rows.sole
    expect(sent).to include("rate_source" => "regular", "wage_rate_label" => "Regular pay rate", "wage_rate" => "18.0", "workweek" => 2)
    expect(sent).not_to have_key("employee_wage_rate_id")

    body = first = preview(submission_id)
    expect(body["manual_review_warnings"].to_a.join).not_to include("Legacy extra hours")
    prefill = body.dig("client_change_prefill", "rows").sole
    expect(prefill).to include(
      "wage_rate_label" => "Regular pay rate", "wage_rate" => "18.0", "rate_source" => "regular",
      "extra_hours_mode" => "workweek", "workweek" => 2,
      "baseline_regular_hours" => "75.0", "baseline_overtime_hours" => "5.0",
      "delta_regular_hours" => "5.0", "delta_overtime_hours" => "1.5",
      "resulting_regular_hours" => "80.0", "resulting_overtime_hours" => "6.5",
      "gross_pay_delta" => "130.50"
    )
    expect(prefill).not_to have_key("error")

    apply(body)
    expect(response).to have_http_status(:ok), response.body
    item = pay_period.reload.payroll_items.find_by!(employee: ken)
    # Week 1: 45 -> 40 regular + 5 overtime. Week 2: 35 + 6.50 = 41.50 -> 40 regular + 1.50 overtime.
    # 80.00 x $18.00 = $1,440.00; 6.50 x $27.00 = $175.50; gross $1,615.50.
    expect(item.pay_rate).to eq(BigDecimal("18.00"))
    expect(item.hours_worked).to eq(BigDecimal("80.00"))
    expect(item.overtime_hours).to eq(BigDecimal("6.50"))
    expect(item.wage_rate_hours).to be_blank
    expect(item.gross_pay).to eq(BigDecimal("1615.50"))
    expect(item.custom_columns_data["client_change_evidence"]).to include(
      "rate_source" => "regular", "gross_pay_delta" => "130.50", "applied_regular_hours" => "80.0", "applied_overtime_hours" => "6.5"
    )

    # The same send can't be imported twice.
    post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
    expect(response.parsed_body["error"]).to include("already applied")

    # An update with the same hours (and a note) restores the worksheet first: nothing doubles.
    second = send_hours(based_on: 1, note: "Same hours, now with a note")
    body = preview(second, replaces: first)
    expect(body.dig("client_change_prefill", "rows").sole).to include("baseline_regular_hours" => "75.0", "baseline_overtime_hours" => "5.0")
    apply(body)
    expect(response).to have_http_status(:ok), response.body
    item.reload
    expect([ item.hours_worked, item.overtime_hours, item.gross_pay ]).to eq([ BigDecimal("80.00"), BigDecimal("6.50"), BigDecimal("1615.50") ])

    # An update without them takes the client's hours back off.
    third = send_hours(based_on: 2, rows: [])
    apply(preview(third, replaces: body))
    expect(response).to have_http_status(:ok), response.body
    item.reload
    expect([ item.hours_worked, item.overtime_hours, item.gross_pay ]).to eq([ BigDecimal("75.00"), BigDecimal("5.00"), BigDecimal("1485.00") ])
  end

  it "puts week 1 hours into overtime: 75.00 regular + 11.50 overtime = $1,660.50" do
    submission_id = send_hours(workweek: 1)
    apply(preview(submission_id), workweek: 1)
    expect(response).to have_http_status(:ok), response.body
    item = pay_period.reload.payroll_items.find_by!(employee: ken)
    expect([ item.hours_worked, item.overtime_hours, item.gross_pay ]).to eq([ BigDecimal("75.00"), BigDecimal("11.50"), BigDecimal("1660.50") ])
  end

  it "refuses to apply once a saved job was added after the client sent the hours; staff can decline with a reason" do
    submission_id = send_hours
    create(:employee_wage_rate, employee: ken, label: "Kitchen", rate: 18.00, is_primary: true)

    body = preview(submission_id)
    expect(body.dig("client_change_prefill", "rows").sole["error"]).to include("Ken Sample has a saved job now")
    apply(body)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.to_json).to include("has a saved job now")
    expect(pay_period.reload.payroll_items.find_by(employee: ken)&.hours_worked.to_d).not_to eq(BigDecimal("80"))

    apply(preview(submission_id), decision: "decline", reason: "Entered against the Kitchen job on the worksheet.")
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses a raise recorded after sending that starts inside the period, but not one that starts after it" do
    submission_id = send_hours
    EmployeeCompensationChangeService.new(employee: ken, actor: staff, source: "spec", effective_on: Date.new(2026, 7, 5), pay_rate: 21.00).call!
    prefill = preview(submission_id).dig("client_change_prefill", "rows").sole
    expect(prefill).not_to have_key("error")
    expect(prefill["wage_rate"]).to eq("18.0")

    EmployeeCompensationChangeService.new(employee: ken.reload, actor: staff, source: "spec", effective_on: Date.new(2026, 6, 21), pay_rate: 20.00,
      acknowledged_payroll_ids: [ pay_period.id ]).call!
    body = preview(submission_id)
    expect(body.dig("client_change_prefill", "rows").sole["error"]).to include("regular pay rate changed after the client sent these hours ($18.00 then, $20.00 now)")
    apply(body)
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "uses the raise when it was recorded before the hours were sent: payroll and the hours agree on $20.00" do
    EmployeeCompensationChangeService.new(employee: ken, actor: staff, source: "spec", effective_on: Date.new(2026, 6, 21), pay_rate: 20.00,
      acknowledged_payroll_ids: [ pay_period.id ]).call!
    submission_id = send_hours
    expect(PayrollSubmission.find(submission_id).change_rows.sole["wage_rate"]).to eq("20.0")
    apply(preview(submission_id))
    expect(response).to have_http_status(:ok), response.body
    item = pay_period.reload.payroll_items.find_by!(employee: ken)
    expect(item.pay_rate).to eq(BigDecimal("20.00"))
    expect(item.gross_pay).to eq(BigDecimal("1795.00"))
  end

  describe "the rate the form showed" do
    def post_rows(rows, based_on: nil)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
        params: { payroll_workbook: workbook(week1: "45.00", week2: "35.00"), no_changes: "false",
          changes: rows.to_json, based_on_revision: based_on }.compact
    end

    let(:row) { { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "6.50", workweek: 2 } }

    it "refuses hours at a rate the client never saw, for the regular pay rate and a saved job, and stores nothing" do
      mara = create(:employee, company: company, first_name: "Mara", last_name: "Sample", pay_rate: 16.00)
      kitchen = create(:employee_wage_rate, employee: mara, label: "Kitchen", rate: 16.00, is_primary: true)
      # A raise lands while the form is open: the form showed $18.00 and $16.00.
      EmployeeCompensationChangeService.new(employee: ken, actor: staff, source: "spec", effective_on: Date.new(2026, 6, 21), pay_rate: 20.00,
        acknowledged_payroll_ids: [ pay_period.id ]).call!
      EmployeeCompensationChangeService.new(employee: mara.reload, actor: staff, source: "spec", effective_on: Date.new(2026, 6, 21),
        wage_rates: [ { id: kitchen.id, label: "Kitchen", rate: 17.00, is_primary: true } ], acknowledged_payroll_ids: [ pay_period.id ]).call!

      post_rows([ row.merge(shown_rate: "18.0"),
        { kind: "extra_hours", employee_id: mara.id, employee_wage_rate_id: kitchen.id, hours: "2", workweek: 2, shown_rate: "16.0" } ])
      expect(response).to have_http_status(:unprocessable_entity)
      details = response.parsed_body["details"]
      expect(details["changes.1"]).to eq([ "Ken Sample's regular pay rate is now $20.00, not $18.00. Check it and send again." ])
      expect(details["changes.2"]).to eq([ "Mara Sample's Kitchen rate is now $17.00, not $16.00. Check it and send again." ])
      expect(PayrollSubmission.count).to eq(0)
    end

    it "refuses a row sent with no rate, as from an older open tab, and stores nothing" do
      post_rows([ row ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes.1")).to eq([ "Reload this page and check the rate for Ken Sample, then send again." ])
      post_rows([ row.merge(shown_rate: " ") ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(PayrollSubmission.count).to eq(0)
    end

    it "never stores the rate shown: the same row and fingerprint however it was written" do
      # Frozen time keeps the workbook bytes the same, so only the shown rate's spelling differs.
      freeze_time do
        post_rows([ row.merge(shown_rate: "18.0") ])
        expect(response).to have_http_status(:created), response.body
        stored = PayrollSubmission.sole
        expect(stored.change_rows.sole).not_to have_key("shown_rate")

        post_rows([ row.merge(shown_rate: "18.00") ], based_on: stored.revision)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["outcome"]).to eq("duplicate")
        expect(PayrollSubmission.count).to eq(1)
      end
    end
  end

  describe "who may send it" do
    it "refuses a view-only client login, another company's person, and an employee login" do
      viewer = create(:user, organization: organization, company: company, role: "client", client_access_level: "viewer")
      CompanyAssignment.create!(user: viewer, company: company)
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, viewer, company)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
        params: { payroll_workbook: workbook(week1: "40", week2: "40"), no_changes: "false",
          changes: with_shown_rates([ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "1", workweek: 1 } ], end_date: pay_period.end_date).to_json }
      expect(response).to have_http_status(:forbidden)

      outsider = create(:employee, first_name: "Other", last_name: "Place", pay_rate: 18.00)
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
        params: { payroll_workbook: workbook(week1: "40", week2: "40"), no_changes: "false",
          changes: with_shown_rates([ { kind: "extra_hours", employee_id: outsider.id, rate_source: "regular", hours: "1", workweek: 1 } ], end_date: pay_period.end_date).to_json }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes.1").join).to include("choose an employee from this company")

      worker = create(:user, organization: organization, company: company, role: "employee")
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, worker, company)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
        params: { payroll_workbook: workbook(week1: "40", week2: "40"), no_changes: "false",
          changes: with_shown_rates([ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "1", workweek: 1 } ], end_date: pay_period.end_date).to_json }
      expect(response).to have_http_status(:forbidden)
      expect(PayrollSubmission.where(company: company)).to be_empty
    end
  end
end
