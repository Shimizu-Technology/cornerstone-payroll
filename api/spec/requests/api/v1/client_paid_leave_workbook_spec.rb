# frozen_string_literal: true

require "rails_helper"
require "csv"

# The same paid time off for a client who sends the Cornerstone hours workbook,
# from the client's Send page. That file can carry PTO hours of its own and
# rewrites the whole paycheck, so nobody's hours may be doubled or erased.
RSpec.describe "A client's paid time off with the Cornerstone hours workbook", type: :request do
  let(:company) { create(:company, pay_frequency: "biweekly", payroll_intake_source_types: [ "cornerstone_workbook" ]) }
  let(:staff) { create(:user, organization: company.organization, company: company, role: "admin") }
  let(:client_user) { create(:user, organization: company.organization, company: company, role: "client").tap { |user| CompanyAssignment.create!(user: user, company: company) } }
  let!(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1),
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: staff, confirmed_at: Time.current, notes: "Confirmed workweek")
  end
  let!(:run) do
    create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 6, 14), end_date: Date.new(2026, 6, 27),
      pay_date: Date.new(2026, 7, 3), status: "draft")
  end
  # In the workbook with 40 hours a week at $20, and nobody else.
  let!(:alex) { create(:employee, company: company, first_name: "Alex", last_name: "Sample", pay_rate: 20) }
  let!(:billie) { create(:employee, company: company, first_name: "Billie", last_name: "Sample", pay_rate: 10) }
  let(:objects) { {} }
  let(:storage) do
    entries = objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? File.binread(data.path) : data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).byteslice(0, max_bytes) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
    [ Api::V1::Admin::PayrollImportsController, Api::V1::Admin::PayrollIntakeImportsController, Api::V1::Admin::PayrollItemsController ].each do |controller|
      stub_portal_user(controller, staff, company)
    end
  end

  def hours_csv(pto: nil, week1: 40)
    CSV.generate do |csv|
      csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
      csv << [ alex.id, alex.full_name, week1, 40, nil, nil, pto, *Array.new(9) ]
    end
  end

  def leave(person, hours)
    { kind: "paid_leave", employee_id: person.id, hours: hours.to_s }
  end

  # The client's Send page, then the staff review of what it sent.
  def client_sends(*changes, **file)
    path = "/api/v1/client/payroll_submission_periods/#{run.start_date}_#{run.end_date}/submissions"
    sent = PayrollSubmission.where(company: company).maximum(:revision)
    post path, params: { payroll_workbook: portal_hours_upload(hours_csv(**file), period: run, name: "hours#{sent}.xlsx"),
      no_changes: changes.empty?.to_s, changes: changes.to_json, based_on_revision: sent }.compact
    expect(response).to have_http_status(:created), response.body
    last = PayrollIntakeSession.where(pay_period: run).order(:id).last
    replaces = last ? { supersedes_package_id: last.package_id, supersession_reason: "Client sent a correction" } : {}
    post "/api/v1/admin/pay_periods/#{run.id}/preview_import",
      params: { submission_id: response.parsed_body.dig("data", "submissions", 0, "id"), **replaces }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def apply_review(data, overrides: {}, remove: [], **options)
    changes = data.dig("client_change_prefill", "rows").map do |row|
      { change_index: row["change_index"], hours: row["hours"], preview_token: row["preview_token"] }.merge(overrides.fetch(row["change_index"], {}))
    end
    post "/api/v1/admin/pay_periods/#{run.id}/apply_import", params: { import_id: data["import_id"], rates_shown: data["rates_shown"], portal_source_id: data.dig("portal_source", "selection_id"),
      confirm_client_changes: true, reviewed_changes: changes, confirmed_paid_leave_removal_employee_ids: remove.map(&:id), **options }, as: :json
  end

  def import!(data, **options)
    apply_review(data, **options)
    expect(response).to have_http_status(:ok), response.body
  end

  def pay(person)
    item = run.payroll_items.reload.find_by!(employee: person)
    [ item.hours_worked, item.overtime_hours, item.pto_hours, item.gross_pay ].map(&:to_f)
  end

  def type_pto!(person, hours)
    patch "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{run.payroll_items.find_by!(employee: person).id}",
      params: { payroll_item: { pto_hours: hours }, auto_calculate: true }, as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  it "pays somebody in the workbook and somebody who isn't" do
    import!(client_sends(leave(alex, 16), leave(billie, 8)))
    expect(pay(alex)).to eq([ 80, 0, 16, 1920 ])
    expect(pay(billie)).to eq([ 0, 0, 8, 80 ])
  end

  it "replaces, then removes, the hours as the client's answers change" do
    import!(client_sends(leave(alex, 16), leave(billie, 8)))
    import!(client_sends(leave(alex, 8), leave(billie, 8), week1: 38))
    expect(pay(alex)).to eq([ 78, 0, 8, 1720 ])
    expect(pay(billie)).to eq([ 0, 0, 8, 80 ])
    data = client_sends
    apply_review(data)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("remove earlier paid time off for", alex.full_name, billie.full_name)
    import!(data, remove: [ alex, billie ])
    expect(pay(alex)).to eq([ 80, 0, 0, 1600 ])
    expect(pay(billie)).to eq([ 0, 0, 0, 0 ])
  end

  it "refuses to add hours to PTO the workbook already has" do
    data = client_sends(leave(alex, 16), pto: 16)
    expect(data.dig("client_change_prefill", "rows").sole["error"]).to include("already has 16 hours of paid time off for #{alex.full_name}")
    import!(data, overrides: { 0 => { decision: "decline", reason: "Same hours as the workbook" } })
    expect(pay(alex)).to eq([ 80, 0, 16, 1920 ])
  end

  it "adds the hours once an earlier workbook's own PTO is taken out of it" do
    import!(client_sends(pto: 4))
    import!(client_sends(leave(alex, 16)))
    expect(pay(alex)).to eq([ 80, 0, 16, 1920 ])
  end

  it "keeps hours staff typed when the client's are declined" do
    import!(client_sends)
    type_pto!(alex, 4)
    data = client_sends(leave(alex, 16), week1: 38)
    expect(data.dig("client_change_prefill", "rows").sole["error"]).to include("already has 4 hours of paid time off")
    import!(data, overrides: { 0 => { decision: "decline", reason: "Typed by hand" } })
    expect(pay(alex)).to eq([ 78, 0, 4, 1640 ])
    # Still staff's after that import, and never the client's to take off.
    data = client_sends(leave(alex, 16), pto: 6)
    expect(data.dig("client_change_prefill", "earlier_paid_leave")).to eq([])
    expect(data.dig("preview", "matched").sole).to include("employee_id" => alex.id, "overwrite_required" => true)
    decline = { overrides: { 0 => { decision: "decline", reason: "Typed by hand" } } }
    apply_review(data, **decline)
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.body).to include("Staff entered 4 hours of paid time off", "the file has 6")
    expect(pay(alex)).to eq([ 78, 0, 4, 1640 ])
    # Once staff agree the file owns its hours, and the next file replaces them.
    import!(data, **decline, force_overwrite: true, overwrite_employee_ids: [ alex.id ])
    expect(pay(alex)).to eq([ 80, 0, 6, 1720 ])
    import!(client_sends(week1: 38))
    expect(pay(alex)).to eq([ 78, 0, 0, 1560 ])
  end

  it "keeps staff's hours through every later import once they confirmed the client's answer" do
    import!(client_sends(leave(alex, 8)))
    type_pto!(alex, 10)
    import!(client_sends, confirmed_changed_paid_leave_employee_ids: [ alex.id ])
    expect(pay(alex)).to eq([ 80, 0, 10, 1800 ])
    data = client_sends(week1: 38)
    expect(data.dig("client_change_prefill", "changed_paid_leave")).to eq([])
    import!(data)
    expect(pay(alex)).to eq([ 78, 0, 10, 1760 ])
  end

  it "keeps staff's hours staff's after a workbook with the same total" do
    import!(client_sends)
    type_pto!(alex, 8)
    import!(client_sends(pto: 8))
    data = client_sends(leave(alex, 16))
    expect(data.dig("client_change_prefill", "rows").sole["error"]).to include("already has 8 hours of paid time off")
    apply_review(data)
    expect(response).to have_http_status(:unprocessable_entity), response.body
    import!(data, overrides: { 0 => { decision: "decline", reason: "Typed by hand" } })
    expect(pay(alex)).to eq([ 80, 0, 8, 1760 ])
  end

  # Paychecks saved before this app recorded who owns paid time off.
  it "replaces a workbook's own unrecorded hours without asking, and keeps any other unrecorded hours as staff's" do
    import!(client_sends(pto: 8))
    forget = -> { run.payroll_items.find_by!(employee: alex).tap { |item| item.update_columns(custom_columns_data: item.custom_columns_data.except("paid_time_off")) } }
    forget.call
    import!(client_sends(pto: 4))
    expect(pay(alex)).to eq([ 80, 0, 4, 1680 ])
    forget.call.update_columns(import_source: nil, hours_source_key: "cornerstone_workbook")
    import!(client_sends, force_overwrite: true, overwrite_employee_ids: [ alex.id ])
    expect(pay(alex)).to eq([ 80, 0, 4, 1680 ])
  end

  it "keeps approved hours when staff upload a workbook of their own, and refuses one with its own PTO" do
    import!(client_sends(leave(alex, 16)))
    [ [ nil, :ok, [ 76, 0, 16, 1840 ] ], [ 8, :unprocessable_entity, [ 76, 0, 16, 1840 ] ] ].each do |pto, status, expected|
      last = PayrollIntakeSession.where(pay_period: run).order(:id).last
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_intake_imports/preview", params: { source_type: "cornerstone_workbook",
        files: [ portal_upload("staff.csv", hours_csv(week1: 36, pto: pto), "text/csv") ], supersedes_package_id: last.package_id, supersession_reason: "Corrected hours" }
      expect(response).to have_http_status(:ok), response.body
      session = response.parsed_body.fetch("import")
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_intake_imports/#{session['id']}/apply",
        params: { rows: [ { id: session.fetch("rows").sole["id"], disposition: "included" } ] }, as: :json
      expect(response).to have_http_status(status), response.body
      expect(pay(alex)).to eq(expected)
    end
    expect(response.body).to include("already has 8 hours of paid time off")
  end

  it "keeps the worked hours staff chose to keep, and still takes the paid time off away or replaces it" do
    create(:employee_wage_rate, employee: alex, label: "Floor", rate: 20, is_primary: true)
    cook = create(:employee_wage_rate, employee: alex, label: "Cook", rate: 25)
    keep = lambda do |data, **options|
      run.payroll_items.find_by!(employee: alex).update_columns(hours_source_key: "timecard_ocr")
      apply_review(data, **options)
      expect(response).to have_http_status(:conflict), response.body
      token = response.parsed_body.dig("hours_source_conflict", "token")
      apply_review(data, **options, hours_source_choices: { alex.id.to_s => { token: token, choice: "keep" } })
      expect(response).to have_http_status(:ok), response.body
    end
    floor = { 0 => { employee_wage_rate_id: alex.employee_wage_rates.find_by!(label: "Floor").id } }
    import!(client_sends(leave(alex, 8)), overrides: floor)
    expect(pay(alex)).to eq([ 80, 0, 8, 1760 ])
    keep.call(client_sends(leave(alex, 8), week1: 30), overrides: { 0 => { employee_wage_rate_id: cook.id } })
    expect(pay(alex)).to eq([ 80, 0, 8, 1800 ])
    keep.call(client_sends(week1: 30), remove: [ alex ])
    expect(pay(alex)).to eq([ 80, 0, 0, 1600 ])
  end

  it "never takes hours staff typed for the workbook's own because the totals match" do
    import!(client_sends(pto: 8))
    [ 0, 8 ].each { |hours| type_pto!(alex, hours) }
    data = client_sends(leave(alex, 16))
    expect(data.dig("client_change_prefill", "rows").sole["error"]).to include("already has 8 hours of paid time off")
    import!(data, overrides: { 0 => { decision: "decline", reason: "Typed by hand" } })
    expect(pay(alex)).to eq([ 80, 0, 8, 1760 ])
  end

  it "keeps typed hours staff's own when the workbook has the same total and the client's are declined" do
    import!(client_sends(pto: 8))
    [ 0, 8 ].each { |hours| type_pto!(alex, hours) }
    decline = { 0 => { decision: "decline", reason: "Typed by hand" } }
    import!(client_sends(leave(alex, 16), pto: 8), overrides: decline)
    expect(pay(alex)).to eq([ 80, 0, 8, 1760 ])
    # A workbook without PTO must not erase them.
    import!(client_sends(leave(alex, 16)), overrides: decline)
    expect(pay(alex)).to eq([ 80, 0, 8, 1760 ])
  end

  it "keeps hours staff changed when the client takes theirs back, and says so" do
    import!(client_sends(leave(alex, 8)))
    type_pto!(alex, 10)
    data = client_sends
    expect(data.dig("client_change_prefill", "changed_paid_leave").sole).to include("had_sent" => "8", "sends_now" => "0", "on_paycheck" => "10")
    import!(data, confirmed_changed_paid_leave_employee_ids: [ alex.id ])
    expect(pay(alex)).to eq([ 80, 0, 10, 1800 ])
  end
end
