# frozen_string_literal: true

require "rails_helper"

# Lane 4: making the payroll from the client's files. Synthetic people only.
RSpec.describe "Payroll from the client's files", type: :request do
  HOURLY_NAMES = %w[
    Abbott Baker Carter Dalton Ellis Fischer Garner Holden Irwin Jarvis Keller Lawson Mercer
    Nolan Oakley Porter Quincy Ramsey Sutton Turner Underwood Vance Walsh
  ].freeze

  let(:objects) { {} }
  let(:storage) do
    entries = objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data }
      store.define_singleton_method(:download_with_limit) { |key, **| entries.fetch(key) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    allow(R2StorageService).to receive(:new).and_return(storage)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2024)
    single = create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    # IRS Publication 15-T (2026), annual standard table, single, Worksheet 1A.
    [ [ 0, 7500, 0 ], [ 7500, 19900, 0.10 ], [ 19900, 57900, 0.12 ], [ 57900, 113200, 0.22 ],
      [ 113200, 209275, 0.24 ], [ 209275, 263725, 0.32 ], [ 263725, 648100, 0.35 ], [ 648100, nil, 0.37 ] ].each_with_index do |(min, max, rate), index|
      create(:tax_bracket, filing_status_config: single, bracket_order: index + 1, min_income: min, max_income: max, rate: rate)
    end
    ensure_verified_test_tax_years(2023)
  end

  # One client: 23 hourly people in the hours file, two people on a fixed
  # salary who are never in it. Grace was paid in earlier runs (last year);
  # Noel is new and has never been paid.
  def build_world
    company = create(:company, payroll_intake_source_types: [ "mosa_revel" ],
      payroll_intake_settings: { "mosa_revel" => { "required_sources" => [ "revel_hours" ] } })
    staff = create(:user, company: company, role: "admin")
    hourly = HOURLY_NAMES.each_with_index.map do |last, index|
      create(:employee, company: company, first_name: "Casey", last_name: last, pay_rate: 11 + (index * 0.5))
    end
    grace = create(:employee, :salary, company: company, first_name: "Grace", last_name: "Steady", salary_type: "annual", pay_rate: 52_000)
    noel = create(:employee, :salary, company: company, first_name: "Noel", last_name: "Newhire", salary_type: "annual", pay_rate: 41_600,
      hire_date: Date.new(2023, 12, 18))
    3.times do |index|
      past = create(:pay_period, company: company, start_date: Date.new(2023, 10, 2) + (index * 14),
        end_date: Date.new(2023, 10, 15) + (index * 14), pay_date: Date.new(2023, 10, 20) + (index * 14))
      create(:payroll_item, :salary, pay_period: past, employee: grace, gross_pay: 2000)
      past.update!(status: "committed", committed_at: Time.current)
    end
    start = Date.new(2024, 1, 1)
    CompanyWorkweek.create!(company: company, starts_on_weekday: start.wday, starts_at_minutes: 0,
      timezone: "Pacific/Guam", effective_on: start, source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: staff, confirmed_at: Time.current, notes: "Synthetic confirmed workweek")
    period = PayrollSubmissionPeriod.create!(company: company, source: "pay_period", start_date: start, end_date: Date.new(2024, 1, 14),
      pay_date: Date.new(2024, 1, 19))
    rows = hourly.each_with_index.map do |person, index|
      hours = 30 + index
      { name: "#{person.last_name}, #{person.first_name}", regular_hours: hours, overtime_hours: index % 3, regular_pay: (hours * person.pay_rate).round(2) }
    end
    send_files(period, staff, File.binread(build_revel_pdf(rows, period_start: period.start_date, period_end: period.end_date)))
    { company: company, staff: staff, hourly: hourly, grace: grace, noel: noel, period: period }
  end

  def send_files(period, actor, bytes)
    submission = period.submissions.create!(company: period.company, revision: period.submissions.count + 1, submitted_by: actor,
      submitted_at: Time.current, content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32),
      no_changes: true, change_rows: [])
    key = "synthetic-portal/#{SecureRandom.uuid}/revel.pdf"
    objects[key] = bytes
    document = ClientDocument.create!(company: period.company, uploaded_by: actor, title: "revel.pdf", file_name: "revel.pdf", file_key: key,
      content_type: "application/pdf", file_size: bytes.bytesize, category: "payroll_source",
      visible_to_client: true, scan_status: ClientDocumentScanner.adapter.initial_status)
    submission.submission_documents.create!(company: period.company, client_document: document, role: "revel_payroll", position: 0,
      sha256: Digest::SHA256.hexdigest(bytes), file_name_snapshot: "revel.pdf", file_size_snapshot: bytes.bytesize)
    submission
  end

  def act_as(world, user = world[:staff], company = world[:company])
    [ Api::V1::Admin::PayrollSubmissionPeriodsController, Api::V1::Admin::PayPeriodsController,
      Api::V1::Admin::PayrollImportsController ].each { |controller| stub_portal_user(controller, user, company) }
  end

  def start_payroll(world, **params)
    post "/api/v1/admin/payroll_submission_periods/#{world[:period].id}/start_payroll", params: params, as: :json
  end

  # Start this payroll, then use the client's files: no picking them again.
  def import_client_files!(world)
    act_as(world)
    start_payroll(world)
    expect(response).to have_http_status(:created), response.body
    run = PayPeriod.find(response.parsed_body.fetch("pay_period_id"))
    post "/api/v1/admin/pay_periods/#{run.id}/preview_import", params: { submission_id: world[:period].current_submission.id }, as: :json
    expect(response).to have_http_status(:ok), response.body
    data = response.parsed_body
    post "/api/v1/admin/pay_periods/#{run.id}/apply_import",
      params: { import_id: data["import_id"], portal_source_id: data.dig("portal_source", "selection_id") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    run.reload
  end

  def money(run)
    run.payroll_items.reload.includes(:employee).to_h do |item|
      [ item.employee.full_name, item.slice(:gross_pay, :withholding_tax, :social_security_tax, :medicare_tax,
        :employer_social_security_tax, :employer_medicare_tax, :total_deductions, :net_pay).transform_values(&:to_d) ]
    end
  end

  def totals(run)
    run.payroll_items.reload.pluck(Arel.sql("SUM(gross_pay)"), Arel.sql("SUM(withholding_tax + social_security_tax + medicare_tax)"),
      Arel.sql("SUM(net_pay)")).sole.map(&:to_d)
  end

  it "ends with the same gross, taxes and net as adding the two salaried people by hand" do
    usual = build_world
    usual_run = import_client_files!(usual)
    expect(usual_run).to have_attributes(status: "calculated", includes_base_salary: true)
    expect(usual_run.payroll_items.count).to eq(23)

    entries = PayrollExpectedEntries.new(usual_run).payload
    expect(entries[:people]).to eq(in_run: 23, expected: 25)
    expect(entries[:missing_regulars]).to contain_exactly(
      include(employee_id: usual[:grace].id, salaried: true, usual_pay: true, resolved: false),
      include(employee_id: usual[:noel].id, salaried: true, usual_pay: true, resolved: false))
    expect { PayPeriodLifecycleService.new(pay_period: usual_run, actor: usual[:staff]).approve! }
      .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Grace Steady.*Noel Newhire|Noel Newhire.*Grace Steady/)

    post "/api/v1/admin/pay_periods/#{usual_run.id}/add_usual_pay", params: { employee_ids: [ usual[:grace].id, usual[:noel].id ] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors")).to be_empty
    expect(response.parsed_body.dig("pay_period", "expected_entries", "people")).to eq("in_run" => 25, "expected" => 25)
    expect(response.parsed_body.dig("pay_period", "expected_entries", "outstanding")).to be_empty
    expect(usual_run.reload).to have_attributes(status: "calculated")
    expect(usual_run.payroll_items.count).to eq(25)
    audit = AuditLog.where(action: "pay_periods#add_usual_pay", record_id: usual_run.id).sole
    expect(audit.metadata["usual_pay_employee_ids"]).to contain_exactly(usual[:grace].id, usual[:noel].id)

    by_hand = build_world
    hand_run = import_client_files!(by_hand)
    # What the worksheet sends after "Enter pay" for both, then Calculate.
    items = hand_run.payroll_items.to_a
    hours = items.to_h { |item| [ item.employee_id.to_s, { regular: item.hours_worked.to_f, overtime: item.overtime_hours.to_f } ] }
    [ by_hand[:grace], by_hand[:noel] ].each { |person| hours[person.id.to_s] = { regular: 0, overtime: 0 } }
    post "/api/v1/admin/pay_periods/#{hand_run.id}/run_payroll",
      params: { employee_ids: items.map(&:employee_id) + [ by_hand[:grace].id, by_hand[:noel].id ], hours: hours }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors")).to be_empty

    expect(money(usual_run)).to eq(money(hand_run))
    expect(totals(usual_run)).to eq(totals(hand_run))
    salaried = money(usual_run).slice("Grace Steady", "Noel Newhire")
    expect(salaried.values.map { |row| row[:gross_pay] }).to eq([ 2000.to_d, 1600.to_d ])
    expect(salaried.values).to all(include(net_pay: be_positive))
    expect(totals(usual_run).first).to eq(money(usual_run).values.sum { |row| row[:gross_pay] })
  end

  describe "Add their usual pay" do
    let!(:world) { build_world }
    let!(:run) { import_client_files!(world) }

    def add(ids)
      post "/api/v1/admin/pay_periods/#{run.id}/add_usual_pay", params: { employee_ids: ids }, as: :json
    end

    it "is refused for variable-salary, terminated, blocked and already-paid people, and changes nothing" do
      variable = create(:employee, :salary, company: world[:company], salary_type: "variable", pay_rate: 0)
      gone = create(:employee, :salary, company: world[:company], salary_type: "annual", pay_rate: 40_000,
        status: "terminated", termination_date: Date.new(2023, 12, 1))
      paid = world[:hourly].first
      before = money(run)
      [ variable, gone, paid ].each do |person|
        add([ person.id ])
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body).to include("code" => "usual_pay_unavailable", "employee_ids" => [ person.id ])
      end
      allow(PayrollReadinessPolicy).to receive(:company_has_gated_employees?).and_return(true)
      allow(PayrollReadinessPolicy).to receive(:blocked_employee_ids_for).and_return([ world[:noel].id ])
      world[:noel].update_column(:readiness_gate_enforced, true)
      add([ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Noel Newhire", "Enter pay")
      expect(money(run)).to eq(before)
      expect(run.reload.status).to eq("calculated")
    end

    it "is refused once they're answered, and twice adds them once" do
      add([ world[:grace].id ])
      expect(response).to have_http_status(:ok), response.body
      add([ world[:grace].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: world[:grace]).count).to eq(1)
      PayrollEntryResolution.create!(pay_period: run, employee: world[:noel], note: "Unpaid leave")
      add([ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: world[:noel])).to be_empty
    end

    it "is refused on an approved run" do
      PayrollEntryResolution.create!(pay_period: run, employee: world[:grace], note: "Paid separately")
      PayrollEntryResolution.create!(pay_period: run, employee: world[:noel], note: "Starts next payday")
      PayPeriodLifecycleService.new(pay_period: run, actor: world[:staff]).approve!
      add([ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.reload.payroll_items.count).to eq(23)
    end

    it "isn't open to another company, a client login, or an employee login" do
      other = create(:company)
      act_as(world, create(:user, company: other, role: "admin"), world[:company])
      add([ world[:noel].id ])
      expect(response).to have_http_status(:forbidden)
      sibling = create(:company, organization: world[:company].organization)
      act_as(world, create(:user, company: world[:company], role: "org_admin"), sibling)
      add([ world[:noel].id ])
      expect(response).to have_http_status(:not_found)
      act_as(world, create(:user, company: world[:company], role: "client"))
      add([ world[:noel].id ])
      expect(response).to have_http_status(:forbidden)
      act_as(world, create(:user, company: world[:company], role: "employee"))
      add([ world[:noel].id ])
      expect(response).to have_http_status(:forbidden)
      expect(run.payroll_items.where(employee: world[:noel])).to be_empty
    end
  end

  describe "a run that doesn't pay base salary" do
    it "doesn't list or offer anyone new" do
      world = build_world
      run = import_client_files!(world)
      run.update_columns(includes_base_salary: false)
      payload = PayrollExpectedEntries.new(run).payload
      expect(payload[:missing_regulars]).to contain_exactly(include(employee_id: world[:grace].id, usual_pay: false))
      expect(payload[:missing_regulars].pluck(:employee_id)).not_to include(world[:noel].id)
      post "/api/v1/admin/pay_periods/#{run.id}/add_usual_pay", params: { employee_ids: [ world[:grace].id ] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "Start this payroll" do
    let!(:world) { build_world }

    before { act_as(world) }

    it "makes one run when started twice, and links it to the client's files" do
      start_payroll(world)
      expect(response).to have_http_status(:created), response.body
      run = PayPeriod.find(response.parsed_body["pay_period_id"])
      expect(run).to have_attributes(status: "draft", cycle: "regular", run_purpose: "regular", includes_base_salary: true,
        start_date: world[:period].start_date, end_date: world[:period].end_date, pay_date: Date.new(2024, 1, 19), created_by_id: world[:staff].id)
      expect(world[:period].reload.pay_period_id).to eq(run.id)
      expect(response.parsed_body.dig("data", "pay_period_id")).to eq(run.id)
      start_payroll(world)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("pay_period_id" => run.id, "created" => false)
      expect(PayPeriod.where(company: world[:company], start_date: world[:period].start_date).count).to eq(1)
      expect(AuditLog.where(action: "payroll_submission_periods#start_payroll", record_id: world[:period].id).count).to eq(1)
    end

    it "uses the one matching run that already exists" do
      existing = create(:pay_period, company: world[:company], start_date: world[:period].start_date, end_date: world[:period].end_date,
        pay_date: Date.new(2024, 1, 19))
      start_payroll(world)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("pay_period_id" => existing.id, "created" => false)
    end

    it "refuses when more than one run matches" do
      dates = { start_date: Date.new(2024, 1, 15), end_date: Date.new(2024, 1, 28) }
      2.times { create(:pay_period, company: world[:company], pay_date: Date.new(2024, 2, 2), **dates) }
      ambiguous = PayrollSubmissionPeriod.create!(company: world[:company], source: "pay_period", pay_date: Date.new(2024, 2, 2), **dates)
      expect(ambiguous.reload.pay_period_id).to be_nil
      send_files(ambiguous, world[:staff], "%PDF-1.4\n% synthetic\n%%EOF\n")
      post "/api/v1/admin/payroll_submission_periods/#{ambiguous.id}/start_payroll", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("More than one payroll has these dates")
      expect(ambiguous.reload.pay_period_id).to be_nil
      expect(PayPeriod.where(company: world[:company], **dates).count).to eq(2)
    end

    it "keeps the payday check: a pay date that needs confirming is asked about, then saved once confirmed" do
      decision = double(as_json: { "reason" => "Holiday" })
      allow(PaydayRule::PayPeriodGuard).to receive(:prepare!).and_wrap_original do |original, run, confirmed:|
        raise PaydayRule::PayPeriodGuard::ConfirmationRequired.new("Confirm this pay date. Holiday", decision) unless confirmed

        original.call(run, confirmed: confirmed)
      end
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "pay_date_confirmation_required", "payday_decision" => { "reason" => "Holiday" })
      expect(PayPeriod.where(company: world[:company]).where(start_date: world[:period].start_date)).to be_empty
      start_payroll(world, confirm_pay_date: true)
      expect(response).to have_http_status(:created), response.body
    end

    it "needs files from the client" do
      empty = PayrollSubmissionPeriod.create!(company: world[:company], source: "pay_period", start_date: Date.new(2024, 1, 15),
        end_date: Date.new(2024, 1, 28), pay_date: Date.new(2024, 2, 2))
      post "/api/v1/admin/payroll_submission_periods/#{empty.id}/start_payroll", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("No files from the client yet.")
    end

    it "isn't open to another company, a client login, or an employee login" do
      other = create(:company)
      act_as(world, create(:user, company: other, role: "admin"), world[:company])
      start_payroll(world)
      expect(response).to have_http_status(:forbidden)
      sibling = create(:company, organization: world[:company].organization)
      act_as(world, create(:user, company: world[:company], role: "org_admin"), sibling)
      start_payroll(world)
      expect(response).to have_http_status(:not_found)
      act_as(world, create(:user, company: world[:company], role: "client"))
      start_payroll(world)
      expect(response).to have_http_status(:forbidden)
      act_as(world, create(:user, company: world[:company], role: "employee"))
      start_payroll(world)
      expect(response).to have_http_status(:forbidden)
      expect(PayPeriod.where(company: world[:company]).where(start_date: world[:period].start_date)).to be_empty
    end
  end
end
