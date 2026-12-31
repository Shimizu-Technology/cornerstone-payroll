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

  # Roles and sessions that may look but never start or pay: each is refused
  # and nothing changes.
  def expect_refused_for_lookers(world, &request)
    tax_only = create(:user, company: world[:company], organization: world[:company].organization, role: "tax_only")
    supervisor = create(:user, company: world[:company], organization: world[:company].organization, role: "time_supervisor")
    [ tax_only, supervisor ].each do |user|
      act_as(world, user)
      request.call({})
      expect(response).to have_http_status(:forbidden), "#{user.role}: #{response.body}"
    end
    act_as(world)
    request.call({ ViewAsGrant::HEADER => "support-session" })
    expect(response).to have_http_status(:forbidden), "View As: #{response.body}"
    expect(response.parsed_body["code"]).to eq("view_as_read_only")
    source = create(:company, organization: world[:company].organization)
    world[:company].update_columns(payroll_environment: "migration_rehearsal", test_workspace_purpose: "training_replay",
      migration_source_company_id: source.id, migration_rehearsal_status: "ready", test_workspace_sealed_at: Time.current)
    request.call({})
    expect(response).to have_http_status(:forbidden), "read-only practice copy: #{response.body}"
  end

  def start_payroll(world, headers: {}, **params)
    post "/api/v1/admin/payroll_submission_periods/#{world[:period].id}/start_payroll", params: params, headers: headers, as: :json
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
      params: { import_id: data["import_id"], rates_shown: data["rates_shown"], portal_source_id: data.dig("portal_source", "selection_id") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    run.reload
  end

  def expected_rows(run)
    PayrollExpectedEntries.new(run.reload).payload[:missing_regulars].index_by { |row| row[:employee_id] }
  end

  def already_in(other)
    "Already in payroll ##{other.id} for these dates. Check it before paying them here."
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
    expect(entries[:people]).to include(in_run: 23, expected: 25, owed: [], no_hours_or_pay: [])
    expect(entries[:missing_regulars]).to contain_exactly(
      include(employee_id: usual[:grace].id, salaried: true, usual_pay: true, resolved: false),
      include(employee_id: usual[:noel].id, salaried: true, usual_pay: true, resolved: false))
    expect { PayPeriodLifecycleService.new(pay_period: usual_run, actor: usual[:staff]).approve! }
      .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Grace Steady.*Noel Newhire|Noel Newhire.*Grace Steady/)

    post "/api/v1/admin/pay_periods/#{usual_run.id}/add_usual_pay", params: { employee_ids: [ usual[:grace].id, usual[:noel].id ] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors")).to be_empty
    expect(response.parsed_body.dig("pay_period", "expected_entries", "people")).to include("in_run" => 25, "expected" => 25)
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

    def add(ids, headers: {})
      post "/api/v1/admin/pay_periods/#{run.id}/add_usual_pay", params: { employee_ids: ids }, headers: headers, as: :json
    end

    it "is refused for variable-salary, terminated, blocked and already-paid people, and changes nothing" do
      variable = create(:employee, :salary, company: world[:company], salary_type: "variable", pay_rate: 0)
      gone = create(:employee, :salary, company: world[:company], salary_type: "annual", pay_rate: 40_000,
        status: "terminated", termination_date: Date.new(2023, 12, 1))
      paid = world[:hourly].first
      before = money(run)
      [ variable, gone ].each do |person|
        add([ person.id ])
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body).to include("code" => "usual_pay_unavailable", "employee_ids" => [ person.id ])
      end
      add([ paid.id ])
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body).to include("code" => "usual_pay_already_added", "employee_ids" => [ paid.id ])
      allow(PayrollReadinessPolicy).to receive(:company_has_gated_employees?).and_return(true)
      allow(PayrollReadinessPolicy).to receive(:blocked_employee_ids_for).and_return([ world[:grace].id, world[:noel].id ])
      [ world[:grace], world[:noel] ].each { |person| person.update_column(:readiness_gate_enforced, true) }
      rows = expected_rows(run)
      # Grace is expected from her past payrolls, as on main, and the row says why she can't be added.
      expect(rows.fetch(world[:grace].id)).to include(usual_pay: false,
        pay_note: "Their setup isn't finished, so payroll can't pay them yet. Finish it on their employee page, then add their pay.")
      # Noel is expected only by the fixed-salary rule: the pay run lists him under incomplete setup instead.
      expect(rows).not_to have_key(world[:noel].id)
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
      # A second tab or a double click: say they're in, not "Use Enter pay".
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "usual_pay_already_added", "employee_ids" => [ world[:grace].id ],
        "error" => "Grace Steady is already in this payroll. Reload to see their pay.")
      expect(run.payroll_items.where(employee: world[:grace]).count).to eq(1)
      PayrollEntryResolution.create!(pay_period: run, employee: world[:noel], note: "Unpaid leave")
      add([ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: world[:noel])).to be_empty
    end

    # The calculation reads these as of the period's last day, so a kept
    # row priced on anything else would be repriced.
    it "is refused while anyone's pay basis differs from what their row was worked out with, until it's recalculated" do
      item = run.payroll_items.find_by!(employee: world[:hourly].first)
      original = item.calculation_context_snapshot
      saved = original.fetch("employee")
      expect(saved.keys).to include(*EmployeeCompensationChangeService::BASIS_ATTRIBUTES)
      current = item.employee.payroll_compensation_on(run.end_date)
      before = money(run)
      refused = lambda do |label, code = "usual_pay_not_calculated", reason = "pay hasn't been worked out yet"|
        add([ world[:grace].id ])
        expect(response).to have_http_status(:unprocessable_entity), "#{label}: #{response.body}"
        expect(response.parsed_body).to include("code" => code,
          "error" => "Casey Abbott's #{reason}. Recalculate this payroll first, then add usual pay."), label
      end
      EmployeeCompensationChangeService::BASIS_ATTRIBUTES.each do |field|
        item.update_columns(calculation_context_snapshot: original.merge("employee" => saved.merge(field => "was-#{current.public_send(field)}")))
        refused.call(field, "usual_pay_pay_type_changed", "pay type changed")
        item.update_columns(calculation_context_snapshot: original.merge("employee" => saved.except(field)))
        refused.call("#{field} not saved")
      end
      # A row with nothing saved can't be shown unchanged.
      item.update_columns(calculation_context_snapshot: original.except("employee"))
      refused.call("no snapshot")
      # As a timecard import or a row added without calculating leaves it.
      item.update_columns(calculation_context_snapshot: {})
      refused.call("never calculated")
      expect(money(run)).to eq(before)
      expect(run.payroll_items.where(employee: world[:grace])).to be_empty

      # Unchanged, it isn't refused.
      item.update_columns(calculation_context_snapshot: original)
      add([ world[:grace].id ])
      expect(response).to have_http_status(:ok), response.body
      expect(money(run).except("Grace Steady")).to eq(before)
    end

    it "is refused after a real salary type change on a kept row, which would reprice it" do
      add([ world[:grace].id ])
      expect(response).to have_http_status(:ok), response.body
      # $2,000 a payday either way, but the kept row was worked out from $52,000 a year.
      change_compensation!(world[:grace], effective_on: run.start_date, salary_type: "per_period", pay_rate: 2000)
      before = money(run)
      add([ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body).to include("code" => "usual_pay_pay_type_changed",
        "error" => "Grace Steady's pay type changed. Recalculate this payroll first, then add usual pay.")
      expect(money(run)).to eq(before)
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

    it "isn't open to tax-only staff, a time supervisor, a View As session or a read-only practice copy" do
      expect_refused_for_lookers(world) { |headers| add([ world[:noel].id ], headers: headers) }
      expect(run.payroll_items.where(employee: world[:noel])).to be_empty
    end
  end

  # Each of these pays the wrong amount, or pays twice, without its guard.
  describe "money guards" do
    let!(:world) { build_world }

    def add(run, ids)
      post "/api/v1/admin/pay_periods/#{run.id}/add_usual_pay", params: { employee_ids: ids }, as: :json
    end

    it "doesn't offer a full salary to someone hired or leaving mid-period, and says why" do
      # $52,000 a year is $2,000.00 a payday: a full salary for someone who
      # started on Jan 8 or left on Jan 10 would overpay them.
      hana = create(:employee, :salary, company: world[:company], first_name: "Hana", last_name: "Midway", salary_type: "annual",
        pay_rate: 52_000, hire_date: Date.new(2024, 1, 8))
      lee = create(:employee, :salary, company: world[:company], first_name: "Lee", last_name: "Leaving", salary_type: "annual",
        pay_rate: 52_000, hire_date: Date.new(2022, 1, 3))
      run = import_client_files!(world)
      lee.update_columns(termination_date: Date.new(2024, 1, 10))
      rows = PayrollExpectedEntries.new(run).payload[:missing_regulars].index_by { |row| row[:employee_id] }
      expect(rows.fetch(hana.id)).to include(usual_pay: false, resolved: false, pay_note: "Started Jan 8. Enter the amount for the days worked.")
      expect(rows.fetch(lee.id)).to include(usual_pay: false, resolved: false, pay_note: "Last day Jan 10. Enter the amount for the days worked.")
      expect(rows.fetch(world[:grace].id)).to include(usual_pay: true, pay_note: nil)

      add(run, [ hana.id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "usual_pay_unavailable")
      add(run, [ lee.id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: [ hana, lee ])).to be_empty

      # Enter pay: staff enter the amount for the days worked, and that's what's paid.
      items = run.payroll_items.to_a
      hours = items.to_h { |item| [ item.employee_id.to_s, { regular: item.hours_worked.to_f, overtime: item.overtime_hours.to_f } ] }
      hours[hana.id.to_s] = { regular: 0, overtime: 0 }
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll",
        params: { employee_ids: items.map(&:employee_id) + [ hana.id ], hours: hours, salary_overrides: { hana.id.to_s => "1000.00" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(money(run).fetch("Hana Midway")[:gross_pay]).to eq(1000.to_d)
    end

    it "never offers usual pay to someone already in another payroll for these dates" do
      run = import_client_files!(world)
      # A second regular run on the same dates (allowed for drafts) already pays Grace $2,000.00 and Noel $1,600.00.
      other = create(:pay_period, company: world[:company], start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date)
      create(:payroll_item, :salary, pay_period: other, employee: world[:grace], gross_pay: 2000)
      create(:payroll_item, :salary, pay_period: other, employee: world[:noel], gross_pay: 1600)
      expect(world[:period].reload.pay_period_id).to eq(run.id)

      payload = PayrollExpectedEntries.new(run).payload
      # Grace has been paid on every recent payday, so she stays listed, with a note naming the other run.
      expect(payload[:missing_regulars]).to contain_exactly(include(employee_id: world[:grace].id, usual_pay: false,
        pay_note: "Already in payroll ##{other.id} for these dates. Check it before paying them here."))
      # Noel is listed only by the fixed-salary rule, so he isn't missing here at all.
      expect(payload[:missing_regulars].pluck(:employee_id)).not_to include(world[:noel].id)
      add(run, [ world[:grace].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      add(run, [ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: [ world[:grace], world[:noel] ])).to be_empty
      expect(PayrollItem.where(employee: world[:grace], pay_period: [ run, other ]).sum(:gross_pay)).to eq(2000.to_d)

      # A voided run pays nobody, so it doesn't count.
      other.update_columns(correction_status: "voided")
      rows = PayrollExpectedEntries.new(run).payload[:missing_regulars].index_by { |row| row[:employee_id] }
      expect(rows.fetch(world[:grace].id)).to include(usual_pay: true, pay_note: nil)
      expect(rows.fetch(world[:noel].id)).to include(usual_pay: true, pay_note: nil)
    end

    it "doesn't offer a full salary to someone brought back or whose pay changed mid-period, and says why" do
      back = create(:employee, :salary, company: world[:company], first_name: "Rae", last_name: "Returning", salary_type: "annual",
        pay_rate: 52_000, hire_date: Date.new(2020, 3, 2))
      # Brought back on Jan 8: hire_date stays the old one.
      EmployeeStatusEvent.create!(company: world[:company], employee: back, event_type: "reactivated", previous_status: "inactive",
        resulting_status: "active", source: "operator", effective_date: Date.new(2024, 1, 8))
      raised = create(:employee, :salary, company: world[:company], first_name: "Ray", last_name: "Raised", salary_type: "annual",
        pay_rate: 52_000, hire_date: Date.new(2020, 3, 2))
      change_compensation!(raised, effective_on: Date.new(2024, 1, 8), pay_rate: 62_400)
      # Raised on Jan 5 and put back on Jan 12: the first and last day match.
      undone = create(:employee, :salary, company: world[:company], first_name: "Una", last_name: "Undone", salary_type: "annual",
        pay_rate: 52_000, hire_date: Date.new(2020, 3, 2))
      change_compensation!(undone, effective_on: Date.new(2024, 1, 5), pay_rate: 62_400)
      change_compensation!(undone, effective_on: Date.new(2024, 1, 12), pay_rate: 52_000)
      run = import_client_files!(world)
      rows = PayrollExpectedEntries.new(run).payload[:missing_regulars].index_by { |row| row[:employee_id] }
      expect(rows.fetch(undone.id)).to include(usual_pay: false, resolved: false, pay_note: "Pay changed during this period. Enter the amount for this payday.")
      expect(rows.fetch(back.id)).to include(usual_pay: false, resolved: false, pay_note: "Returned Jan 8. Enter the amount for the days worked.")
      expect(rows.fetch(raised.id)).to include(usual_pay: false, resolved: false, pay_note: "Pay changed during this period. Enter the amount for this payday.")
      expect(rows.fetch(world[:grace].id)).to include(usual_pay: true, pay_note: nil)
      add(run, [ back.id ])
      expect(response).to have_http_status(:unprocessable_entity)
      add(run, [ raised.id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: [ back, raised ])).to be_empty
    end

    it "reads people's histories without a query per person" do
      run = import_client_files!(world)
      history_queries = lambda do
        count = 0
        callback = ->(*, payload) { count += 1 if payload[:sql].match?(/employee_status_events|employee_compensation_changes|FROM "payroll_items"/) }
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { PayrollExpectedEntries.new(run.reload).payload }
        count
      end
      before = history_queries.call
      3.times do |index|
        create(:employee, :salary, company: world[:company], first_name: "Sam", last_name: "Extra#{index}", salary_type: "annual", pay_rate: 52_000)
      end
      expect(PayrollExpectedEntries.new(run.reload).payload[:missing_regulars].count { |row| row[:label].start_with?("Sam ") }).to eq(3)
      expect(history_queries.call).to be <= before
    end

    it "keeps someone in a second regular run that pays no base salary listed, for staff to check" do
      run = import_client_files!(world)
      no_salary = create(:pay_period, company: world[:company], start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date,
        run_purpose: "regular", includes_base_salary: false)
      create(:payroll_item, :salary, pay_period: no_salary, employee: world[:noel], gross_pay: 0)
      # Staff may have typed his pay into it, so a full salary here isn't automatic.
      expect(expected_rows(run).fetch(world[:noel].id)).to include(usual_pay: false, resolved: false, pay_note: already_in(no_salary))
      add(run, [ world[:noel].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: world[:noel])).to be_empty
    end

    it "adds one person without changing anyone else's rate or amounts, and keeps their pay-change notice" do
      run = import_client_files!(world)
      abbott = world[:hourly].first
      # Abbott's raise reaches this open payroll as "recalculate to use it".
      change_compensation!(abbott, effective_on: run.start_date, pay_rate: 30)
      fields = %w[pay_rate employment_type hours_worked overtime_hours gross_pay withholding_tax social_security_tax medicare_tax
        employer_social_security_tax employer_medicare_tax total_deductions net_pay wage_rate_hours]
      snapshot = -> { run.payroll_items.reload.where.not(employee: world[:grace]).order(:employee_id).map { |item| item.attributes.slice("employee_id", *fields) } }
      before = snapshot.call
      abbott_item = run.payroll_items.find_by!(employee: abbott)
      expect(PayrollCompensationImpact.recalculation_required?(abbott_item)).to be(true)
      add(run, [ world[:grace].id ])
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      expect(snapshot.call).to eq(before)
      expect(PayrollCompensationImpact.recalculation_required?(abbott_item.reload)).to be(true)
      expect(abbott_item.pay_rate).not_to eq(30.to_d)
      expect(money(run).fetch("Grace Steady")[:gross_pay]).to eq(2000.to_d)
    end

    it "refuses while a new revision of the files waits, before touching the worksheet" do
      run = import_client_files!(world)
      send_files(world[:period], world[:staff], "%PDF-1.4 synthetic second revision")
      expect(run.reload.pending_portal_submission?).to be(true)
      revision = run.worksheet_revision
      add(run, [ world[:grace].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("pending portal revision")
      expect(run.reload.worksheet_revision).to eq(revision)
      expect(run.payroll_items.where(employee: world[:grace])).to be_empty
    end

    it "doesn't expect a $0 salary, so it can't block approval" do
      zero = create(:employee, :salary, company: world[:company], first_name: "Zed", last_name: "Zero", salary_type: "annual", pay_rate: 0)
      run = import_client_files!(world)
      payload = PayrollExpectedEntries.new(run).payload
      expect(payload[:missing_regulars].pluck(:employee_id)).not_to include(zero.id)
      expect(payload[:outstanding]).not_to include("Zed Zero")
      PayrollEntryResolution.create!(pay_period: run, employee: world[:grace], note: "Paid separately")
      PayrollEntryResolution.create!(pay_period: run, employee: world[:noel], note: "Starts next payday")
      gross = totals(run).first
      PayPeriodLifecycleService.new(pay_period: run, actor: world[:staff]).approve!
      expect(run.reload.status).to eq("approved")
      expect(totals(run).first).to eq(gross)
      expect(run.payroll_items.where(employee: zero)).to be_empty
    end
  end

  # Through the real void: it releases the files' automatic link, so only
  # the dates show that the payroll was voided or replaced.
  describe "a voided payroll for these dates" do
    let!(:world) { build_world }
    let(:authorization) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

    before { act_as(world) }

    # Start the payroll, set the files aside (no import, so no retained
    # selection keeps the link), pay the two salaried people, and commit it.
    def committed_run!(period = world[:period])
      post "/api/v1/admin/payroll_submission_periods/#{period.id}/start_payroll", as: :json
      expect(response).to have_http_status(:created), response.body
      run = PayPeriod.find(response.parsed_body["pay_period_id"])
      period.reload.transition!("resolve_source", actor: world[:staff], submission: period.current_submission, note: "Used the emailed files")
      expect(period.reload.pay_period_id).to eq(run.id)
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ world[:grace].id, world[:noel].id ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      lifecycle = PayPeriodLifecycleService.new(pay_period: run.reload, actor: world[:staff])
      lifecycle.approve!
      lifecycle.commit!
      run.reload
    end

    def detail(period = world[:period])
      get "/api/v1/admin/payroll_submission_periods/#{period.id}", as: :json
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("data")
    end

    it "refuses a second regular payroll after a void with no replacement, and says what to do" do
      run = committed_run!
      PayPeriodCorrectionService.void!(authorization: authorization, pay_period: run, actor: world[:staff], reason: "Wrong hours")
      expect(world[:period].reload.pay_period_id).to be_nil
      count = PayPeriod.where(company: world[:company]).count
      message = "Payroll ##{run.id} for these dates was voided and has no replacement yet. Open payroll ##{run.id}, choose Create " \
        "Correction Run, then enter the pay there, reading from these files."

      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(message)
      expect(PayPeriod.where(company: world[:company]).count).to eq(count)
      # The files page shows why, so it offers no Start.
      expect(detail).to include("pay_period_id" => nil, "pay_period_link_error" => message)
      # The button it names works there.
      expect(run.reload.can_create_correction_run?).to be(true)
    end

    it "points to the original when the replacement was voided too, where Create Correction Run works again" do
      run = committed_run!
      replacement = PayPeriodCorrectionService.reopen_unpaid!(authorization: authorization, pay_period: run, actor: world[:staff],
        reason: "Wrong hours")
      post "/api/v1/admin/pay_periods/#{replacement.id}/run_payroll", params: { employee_ids: [ world[:grace].id, world[:noel].id ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      lifecycle = PayPeriodLifecycleService.new(pay_period: replacement.reload, actor: world[:staff])
      lifecycle.approve!
      lifecycle.commit!
      PayPeriodCorrectionService.void!(authorization: authorization, pay_period: replacement.reload, actor: world[:staff], reason: "Wrong again")
      expect(replacement.reload).to be_voided
      expect(run.reload.can_create_correction_run?).to be(true)
      message = "Payroll ##{run.id} for these dates was voided and has no replacement yet. Open payroll ##{run.id}, choose Create " \
        "Correction Run, then enter the pay there, reading from these files."
      count = PayPeriod.where(company: world[:company]).count
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(message)
      expect(PayPeriod.where(company: world[:company]).count).to eq(count)
      expect(detail).to include("pay_period_link_error" => message)
    end

    it "points to a replacement with other dates, and says its dates" do
      run = committed_run!
      PayPeriodCorrectionService.void!(authorization: authorization, pay_period: run, actor: world[:staff], reason: "Wrong end date")
      replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: world[:staff], reason: "Wrong end date",
        new_end_date: Date.new(2024, 1, 13))
      expect(run.reload.superseded_by_id).to eq(replacement.id)
      message = "Payroll ##{run.id} for these dates was voided and payroll ##{replacement.id} (Jan 1 – Jan 13, 2024) replaced it. Open payroll " \
        "##{replacement.id} and enter the pay on its worksheet, reading from these files. A replacement payroll can't import them."
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(message)
      expect(detail).to include("pay_period_link_error" => message)
    end

    # Only a regular payroll stands in for these files. A voided bonus,
    # final, tips, commission or adjustment run, or a correction of one,
    # doesn't stop the regular payroll being started.
    it "counts only a voided regular payroll, or a correction of one" do
      # Made on other dates and moved, so the files don't link to it as they would to a new regular run.
      dates = world[:period].slice(:start_date, :end_date, :pay_date)
      other = create(:pay_period, company: world[:company], start_date: Date.new(2024, 3, 4), end_date: Date.new(2024, 3, 17),
        pay_date: Date.new(2024, 3, 22))
      other.update_columns(**dates.symbolize_keys)
      expect(world[:period].reload.pay_period_id).to be_nil
      PayPeriod::RUN_PURPOSES.each do |purpose|
        other.update_columns(run_purpose: purpose, includes_base_salary: purpose == "regular", status: "committed", correction_status: "voided")
        found = PayrollSubmissions::VoidedDates.find(company_id: world[:company].id, start_date: other.start_date, end_date: other.end_date)
        if purpose == "regular"
          expect(found&.message).to start_with("Payroll ##{other.id} for these dates was voided and has no replacement yet."), purpose
        else
          expect(found).to be_nil, purpose
        end
        expect(detail["pay_period_link_error"].present?).to eq(purpose == "regular"), purpose
      end

      # A live correction of a voided bonus run.
      other.update_columns(run_purpose: "bonus", includes_base_salary: false)
      correction = create(:pay_period, company: world[:company], start_date: Date.new(2024, 3, 4), end_date: Date.new(2024, 3, 17),
        pay_date: Date.new(2024, 3, 22))
      correction.update_columns(**dates.symbolize_keys, run_purpose: "correction", correction_status: "correction", source_pay_period_id: other.id, includes_base_salary: false)
      other.update_columns(superseded_by_id: correction.id)
      expect(PayrollSubmissions::VoidedDates.find(company_id: world[:company].id, start_date: other.start_date, end_date: other.end_date)).to be_nil
      expect(detail["pay_period_link_error"]).to be_nil
      start_payroll(world)
      expect(response).to have_http_status(:created), response.body
      started = PayPeriod.find(response.parsed_body["pay_period_id"])
      expect(started).to have_attributes(run_purpose: "regular", correction_status: nil)
      expect(world[:period].reload.pay_period_id).to eq(started.id)
    end

    it "refuses a second regular payroll beside the replacement, and points to it" do
      run = committed_run!
      replacement = PayPeriodCorrectionService.reopen_unpaid!(authorization: authorization, pay_period: run, actor: world[:staff],
        reason: "Wrong hours")
      expect(replacement).to have_attributes(correction_status: "correction", source_pay_period_id: run.id)
      count = PayPeriod.where(company: world[:company]).count
      message = "Payroll ##{run.id} for these dates was voided and payroll ##{replacement.id} replaced it. Open payroll " \
        "##{replacement.id} and enter the pay on its worksheet, reading from these files. A replacement payroll can't import them."

      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(message)
      expect(PayPeriod.where(company: world[:company]).count).to eq(count)
      expect(detail).to include("pay_period_link_error" => message)
      expect(PayPeriod.where(company: world[:company], start_date: run.start_date, end_date: run.end_date,
        correction_status: nil)).to be_empty
    end

    it "refuses files that arrive after the void too" do
      run = committed_run!
      PayPeriodCorrectionService.void!(authorization: authorization, pay_period: run, actor: world[:staff], reason: "Wrong hours")
      replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: world[:staff], reason: "Wrong hours")
      # The client sends a new revision after the void.
      send_files(world[:period], world[:staff], "%PDF-1.4 synthetic revision after the void")
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("payroll ##{replacement.id} replaced it")

      # And files for dates whose payroll was voided before they ever arrived.
      later = create(:pay_period, company: world[:company], start_date: Date.new(2024, 1, 15), end_date: Date.new(2024, 1, 28),
        pay_date: Date.new(2024, 2, 2))
      post "/api/v1/admin/pay_periods/#{later.id}/run_payroll", params: { employee_ids: [ world[:grace].id, world[:noel].id ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      lifecycle = PayPeriodLifecycleService.new(pay_period: later.reload, actor: world[:staff])
      lifecycle.approve!
      lifecycle.commit!
      PayPeriodCorrectionService.void!(authorization: authorization, pay_period: later.reload, actor: world[:staff], reason: "Wrong payday")
      files = PayrollSubmissionPeriod.create!(company: world[:company], source: "pay_period", start_date: later.start_date,
        end_date: later.end_date, pay_date: later.pay_date)
      send_files(files, world[:staff], "%PDF-1.4 synthetic files after the void")
      expect(files.reload.pay_period_id).to be_nil
      count = PayPeriod.where(company: world[:company]).count
      post "/api/v1/admin/payroll_submission_periods/#{files.id}/start_payroll", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to start_with("Payroll ##{later.id} for these dates was voided and has no replacement yet.")
      expect(PayPeriod.where(company: world[:company]).count).to eq(count)
    end
  end

  # Round 4: the table the money review asked for. Every kind of other
  # payroll for these dates, against Grace (expected from her past
  # payrolls) and Noel (expected only because he's on a fixed salary).
  #
  #   other run for these dates           Grace                     Noel
  #   voided (any purpose)                usual pay                 usual pay
  #   any purpose, pays base salary       "Already in #N", no add   not expected
  #   bonus/commission/tips, no base      usual pay                 usual pay
  #   any other, no base salary           "Already in #N", no add   "Already in #N", no add
  #   any correction, no base salary      "Already in #N", no add   "Already in #N", no add
  describe "paid in another payroll for these dates" do
    let!(:world) { build_world }
    let!(:run) { import_client_files!(world) }

    def add(ids)
      post "/api/v1/admin/pay_periods/#{run.id}/add_usual_pay", params: { employee_ids: ids }, as: :json
    end

    def other_run!(**attributes)
      create(:pay_period, company: world[:company], start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date).tap do |other|
        other.update_columns(**attributes) if attributes.any?
        create(:payroll_item, :salary, pay_period: other, employee: world[:grace], gross_pay: 2000)
        create(:payroll_item, :salary, pay_period: other, employee: world[:noel], gross_pay: 1600)
      end
    end

    it "decides from the run's purpose, base salary and correction state together" do
      other = other_run!
      grace, noel = world.values_at(:grace, :noel)
      PayPeriod::RUN_PURPOSES.product([ true, false ], [ nil, "correction", "voided" ]).each do |purpose, base_salary, correction|
        # A tips run never pays base salary (pay_periods_off_cycle_tips_salary_check).
        next if purpose == "off_cycle_tips" && base_salary

        other.update_columns(run_purpose: purpose, includes_base_salary: base_salary, correction_status: correction)
        label = "#{purpose}, base salary #{base_salary}, #{correction || 'live'}"
        rows = expected_rows(run)
        if correction == "voided"
          [ grace, noel ].each { |person| expect(rows.fetch(person.id)).to include(usual_pay: true, pay_note: nil), label }
        elsif base_salary
          expect(rows.fetch(grace.id)).to include(usual_pay: false, resolved: false, pay_note: already_in(other)), label
          expect(rows).not_to have_key(noel.id), label
        elsif correction || !purpose.in?(%w[bonus commission off_cycle_tips])
          [ grace, noel ].each do |person|
            expect(rows.fetch(person.id)).to include(usual_pay: false, resolved: false, pay_note: already_in(other)), label
          end
        else
          [ grace, noel ].each { |person| expect(rows.fetch(person.id)).to include(usual_pay: true, pay_note: nil), label }
        end
      end
    end

    # A correction holds whatever the runs before it did, so no purpose, on it
    # or on the run it replaces, makes a second full salary safe.
    it "leaves every correction to staff, whatever it replaces or is changed to" do
      original = other_run!(correction_status: "voided", includes_base_salary: false)
      live = other_run!(correction_status: "correction", includes_base_salary: false, source_pay_period_id: original.id)
      PayPeriod::RUN_PURPOSES.product(PayPeriod::RUN_PURPOSES, [ "correction", nil ]).each do |root, own, state|
        original.update_columns(run_purpose: root)
        live.update_columns(run_purpose: own, correction_status: state)
        rows = expected_rows(run)
        [ world[:grace], world[:noel] ].each do |person|
          expect(rows.fetch(person.id)).to include(usual_pay: false, pay_note: already_in(live)), "#{own} (#{state}) replacing #{root}"
        end
      end
    end

    it "never adds a salary beside a second correction, copied from a voided one that was changed to a final paycheck" do
      service = PayPeriodCorrectionService
      void = ->(period) { period.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current, void_reason: "Redo") }
      original = other_run!(includes_base_salary: false)
      void.call(original)
      first = service.create_correction_run!(source_pay_period: original.reload, actor: world[:staff], reason: "Redo it")
      first.update_columns(run_purpose: "final")
      void.call(first)
      original.update_columns(superseded_by_id: nil)
      second = service.create_correction_run!(source_pay_period: original.reload, actor: world[:staff], reason: "Redo it again")
      expect(second).to have_attributes(source_pay_period_id: original.id, includes_base_salary: false)
      create(:payroll_item, :salary, pay_period: second, employee: world[:grace], gross_pay: 2000) unless second.payroll_items.exists?(employee: world[:grace])
      expect(expected_rows(run).fetch(world[:grace].id)).to include(usual_pay: false, pay_note: already_in(second))
      add([ world[:grace].id ])
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "names the other payroll for someone paid by the hour, unless it only pays extra" do
      hourly = create(:employee, company: world[:company], first_name: "Hal", last_name: "Hourly")
      allow_any_instance_of(Company).to receive(:regular_pay_threshold).and_return(1)
      create(:payroll_item, pay_period: PayPeriod.where(company: world[:company], status: "committed").first, employee: hourly, gross_pay: 100)
      other = other_run!(includes_base_salary: false)
      create(:payroll_item, pay_period: other, employee: hourly, gross_pay: 100)
      PayPeriod::RUN_PURPOSES.each do |purpose|
        other.update_columns(run_purpose: purpose)
        extra = purpose.in?(%w[bonus commission off_cycle_tips])
        expect(expected_rows(run).fetch(hourly.id)).to include(usual_pay: false, can_enter_pay: true, pay_note: extra ? nil : already_in(other)), purpose
      end
    end

    it "never adds a salary beside the correction of a voided final paycheck run" do
      final = other_run!(run_purpose: "final", includes_base_salary: false)
      final.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current, void_reason: "Wrong amount")
      replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: final.reload, actor: world[:staff], reason: "Redo it")
      expect(replacement).to have_attributes(run_purpose: "correction", includes_base_salary: false)
      replacement.payroll_items.where(employee: world[:grace]).delete_all
      create(:payroll_item, :salary, pay_period: replacement, employee: world[:grace], gross_pay: 2000)
      expect(expected_rows(run).fetch(world[:grace].id)).to include(usual_pay: false, resolved: false, pay_note: already_in(replacement))
      add([ world[:grace].id ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "usual_pay_unavailable")
      expect(run.payroll_items.where(employee: world[:grace])).to be_empty
    end

    it "keeps someone in a final paycheck run made the usual way listed for staff to decide, and never adds a salary beside it" do
      post "/api/v1/admin/pay_periods", params: { pay_period: { start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date,
        run_purpose: "final" }, confirm_pay_date: run.pay_date.iso8601 }, as: :json
      expect(response).to have_http_status(:created), response.body
      final = PayPeriod.find(response.parsed_body.dig("pay_period", "id"))
      # The controller's default: a final paycheck run doesn't pay base salary.
      expect(final).to have_attributes(run_purpose: "final", includes_base_salary: false)
      create(:payroll_item, :salary, pay_period: final, employee: world[:grace], gross_pay: 2000)
      create(:payroll_item, :salary, pay_period: final, employee: world[:noel], gross_pay: 1600)
      payload = PayrollExpectedEntries.new(run.reload).payload
      rows = payload[:missing_regulars].index_by { |row| row[:employee_id] }
      [ world[:grace], world[:noel] ].each do |person|
        expect(rows.fetch(person.id)).to include(usual_pay: false, resolved: false, pay_note: already_in(final))
      end
      expect(payload[:outstanding]).to include("Grace Steady", "Noel Newhire")
      [ world[:grace], world[:noel] ].each do |person|
        add([ person.id ])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include("code" => "usual_pay_unavailable")
      end
      expect(run.payroll_items.where(employee: [ world[:grace], world[:noel] ])).to be_empty
    end

    it "names the run that pays the salary when someone is in several, else the final paycheck run" do
      bonus = other_run!(run_purpose: "bonus", includes_base_salary: false)
      final = other_run!(run_purpose: "final", includes_base_salary: false)
      regular = other_run!
      rows = expected_rows(run)
      expect(rows.fetch(world[:grace].id)).to include(usual_pay: false, pay_note: already_in(regular))
      expect(rows).not_to have_key(world[:noel].id)

      regular.update_columns(correction_status: "voided")
      rows = expected_rows(run)
      [ world[:grace], world[:noel] ].each { |person| expect(rows.fetch(person.id)).to include(usual_pay: false, pay_note: already_in(final)) }

      final.update_columns(correction_status: "voided")
      rows = expected_rows(run)
      # A bonus run alone pays no salary.
      [ world[:grace], world[:noel] ].each { |person| expect(rows.fetch(person.id)).to include(usual_pay: true, pay_note: nil) }
      expect(bonus.reload.correction_status).to be_nil
    end
  end

  # Round 4: leaving and coming back, read from the status history
  # (EmployeeStatusTransitionService). A termination's date is the last day
  # worked; an inactive date is the first day away. Everyone here is brought
  # back on Jan 20, after the period, which clears termination_date.
  describe "left during the period, brought back after it" do
    let!(:world) { build_world }
    let(:away_note) { "They weren't working here during these dates. Enter pay only if they're still owed some." }
    let(:not_on_payroll) do
      "They weren't on payroll for these dates, so this payroll can't pay them. Choose \"Not paid this time\". " \
        "If they're still owed pay, use an adjustment payroll."
    end

    # Never active before leaving, and a hire date after the period: the
    # calculation refuses them, so the row says so and offers no pay.
    it "doesn't ask for pay this payroll would refuse" do
      run = import_client_files!(world)
      grace = world[:grace]
      grace.update_columns(hire_date: Date.new(2020, 3, 2))
      [ Date.new(2024, 1, 10), Date.new(2024, 1, 16) ].each do |left|
        ActiveRecord::Base.transaction do
          grace.update_columns(status: "inactive")
          EmployeeStatusTransitionService.terminate!(employee: grace, actor: world[:staff], attributes: { effective_date: left })
          EmployeeStatusTransitionService.reactivate!(employee: grace.reload, actor: world[:staff], attributes: { effective_date: Date.new(2024, 1, 20) })
          expect(expected_rows(run).fetch(grace.id)).to include(usual_pay: false, can_enter_pay: false, pay_note: not_on_payroll), left.to_s
          raise ActiveRecord::Rollback
        end
        grace.reload
      end
      grace.update_columns(hire_date: Date.new(2024, 1, 20))
      expect(expected_rows(run).fetch(grace.id)).to include(usual_pay: false, can_enter_pay: false,
        pay_note: "Starts Jan 20, after these dates. Choose \"Not paid this time\".")
      items = run.payroll_items.pluck(:employee_id)
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll",
        params: { employee_ids: items + [ grace.id ], salary_overrides: { grace.id.to_s => "500.00" } }, as: :json
      expect(run.payroll_items.where(employee: grace)).to be_empty
    end

    it "says someone paid before was away for all of it, instead of blaming their setup" do
      world[:grace].update_columns(hire_date: Date.new(2020, 3, 2))
      run = import_client_files!(world)
      { terminate!: Date.new(2023, 12, 20), deactivate!: Date.new(2024, 1, 1) }.each do |event, date|
        ActiveRecord::Base.transaction do
          EmployeeStatusTransitionService.public_send(event, employee: world[:grace], actor: world[:staff], attributes: { effective_date: date })
          EmployeeStatusTransitionService.reactivate!(employee: world[:grace].reload, actor: world[:staff], attributes: { effective_date: Date.new(2024, 1, 20) })
          expect(expected_rows(run).fetch(world[:grace].id)).to include(usual_pay: false, resolved: false, can_enter_pay: false, pay_note: not_on_payroll), event.to_s
          raise ActiveRecord::Rollback
        end
        world[:grace].reload
      end
    end

    it "offers the full salary to someone who left and came back before the period" do
      world[:grace].update_columns(hire_date: Date.new(2020, 3, 2))
      run = import_client_files!(world)
      EmployeeStatusTransitionService.terminate!(employee: world[:grace], actor: world[:staff], attributes: { effective_date: Date.new(2023, 11, 20) })
      EmployeeStatusTransitionService.reactivate!(employee: world[:grace].reload, actor: world[:staff], attributes: { effective_date: Date.new(2024, 1, 1) })
      expect(expected_rows(run).fetch(world[:grace].id)).to include(usual_pay: true, pay_note: nil)
    end

    it "says when their last day was, so a full salary isn't offered" do
      cases = [
        [ :terminate!, Date.new(2023, 12, 31), :not_expected ],
        [ :terminate!, Date.new(2024, 1, 1), "Last day Jan 1" ],
        [ :terminate!, Date.new(2024, 1, 10), "Last day Jan 10" ],
        [ :terminate!, Date.new(2024, 1, 13), "Last day Jan 13" ],
        [ :terminate!, Date.new(2024, 1, 14), :full_period ],
        [ :deactivate!, Date.new(2024, 1, 1), :not_expected ],
        [ :deactivate!, Date.new(2024, 1, 2), "Last day Jan 1" ],
        [ :deactivate!, Date.new(2024, 1, 14), "Last day Jan 13" ],
        [ :deactivate!, Date.new(2024, 1, 15), :full_period ],
        # An earlier last worked day counts, not the date the paperwork took effect.
        [ :terminate!, Date.new(2024, 1, 14), "Last day Jan 10", Date.new(2024, 1, 10) ],
        [ :terminate!, Date.new(2024, 1, 18), "Last day Jan 10", Date.new(2024, 1, 10) ],
        [ :deactivate!, Date.new(2024, 1, 15), "Last day Jan 1", Date.new(2024, 1, 1) ],
        [ :terminate!, Date.new(2024, 1, 3), :away, Date.new(2023, 12, 28) ],
        [ :terminate!, Date.new(2024, 1, 18), :full_period, Date.new(2024, 1, 14) ]
      ]
      people = cases.each_with_index.map do |(event, date, _expected, last_worked_on), index|
        person = create(:employee, :salary, company: world[:company], first_name: "Lee", last_name: "Left#{index}", salary_type: "annual",
          pay_rate: 52_000, hire_date: Date.new(2020, 3, 2))
        EmployeeStatusTransitionService.public_send(event, employee: person, actor: world[:staff], attributes: { effective_date: date, last_worked_on: last_worked_on })
        EmployeeStatusTransitionService.reactivate!(employee: person.reload, actor: world[:staff], attributes: { effective_date: Date.new(2024, 1, 20) })
        expect(person.reload).to have_attributes(status: "active", termination_date: nil)
        person
      end
      run = import_client_files!(world)
      rows = expected_rows(run)
      cases.zip(people).each do |(event, date, expected), person|
        label = "#{event} #{date}"
        case expected
        when :not_expected then expect(rows).not_to have_key(person.id), label
        when :away then expect(rows.fetch(person.id)).to include(usual_pay: false, resolved: false, can_enter_pay: true, pay_note: away_note), label
        when :full_period then expect(rows.fetch(person.id)).to include(usual_pay: true, pay_note: nil), label
        else
          expect(rows.fetch(person.id)).to include(usual_pay: false, resolved: false, pay_note: "#{expected}. Enter the amount for the days worked."), label
        end
      end
      left = people[2]
      post "/api/v1/admin/pay_periods/#{run.id}/add_usual_pay", params: { employee_ids: [ left.id ] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(run.payroll_items.where(employee: left)).to be_empty
    end
  end

  # Round 4: someone payroll can't pay yet. Approval works as on main: a new
  # hire with unfinished setup is named on the pay run ("Not included —
  # incomplete setup") and doesn't hold it up.
  describe "unfinished setup" do
    let!(:world) { build_world }

    it "doesn't hold up approval for a new salaried hire, and still lists someone expected from past payrolls" do
      run = import_client_files!(world)
      blocker = Struct.new(:reason, :missing_keys, :missing_items, :status).new("W-4 is missing", [ "w4" ], [], "blocked")
      allow(PayrollReadinessPolicy).to receive(:company_has_gated_employees?).and_return(true)
      allow(PayrollReadinessPolicy).to receive(:readiness_blocker_for) { |employee:, **| blocker if employee.id == world[:noel].id }
      world[:noel].update_column(:readiness_gate_enforced, true)
      expect(PayrollReadinessPolicy.readiness_excluded_employees_for(run.reload).pluck(:employee_id)).to eq([ world[:noel].id ])
      payload = PayrollExpectedEntries.new(run.reload).payload
      expect(payload[:missing_regulars].pluck(:employee_id)).to eq([ world[:grace].id ])
      expect(payload[:outstanding]).to eq([ "Grace Steady" ])
      PayrollEntryResolution.create!(pay_period: run, employee: world[:grace], note: "Paid separately")
      PayPeriodLifecycleService.new(pay_period: run.reload, actor: world[:staff]).approve!
      expect(run.reload.status).to eq("approved")
    end
  end

  describe "the count" do
    let!(:world) { build_world }
    let!(:run) { import_client_files!(world) }

    it "counts people owed a required entry, and names a row with no hours or pay without counting it in" do
      owner = create(:employee, :salary, company: world[:company], first_name: "Morgan", last_name: "Owner", salary_type: "variable", pay_rate: 0)
      PayrollStandingChange.create!(company: world[:company], employee: owner, kind: "owner_pay", required: true, allow_none: false)
      idle = world[:hourly].last
      run.payroll_items.find_by!(employee: idle).update_columns(hours_worked: 0, overtime_hours: 0, gross_pay: 0, net_pay: 0)
      people = PayrollExpectedEntries.new(run).payload[:people]
      # 22 with pay, out of 22 + Pat (no hours or pay) + Grace and Noel + Morgan's owner pay.
      expect(people).to include(in_run: 22, expected: 26, owed: [ "Morgan Owner · Pay this period" ], no_hours_or_pay: [ idle.full_name ])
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
      audits = AuditLog.where(action: "payroll_submission_periods#start_payroll", record_id: world[:period].id).order(:id).map(&:metadata)
      expect(audits).to match([ include("pay_period_id" => run.id, "pay_date" => "2024-01-19"),
        include("pay_period_id" => run.id, "linked_existing" => true) ])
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

    it "keeps the payday check: asks about the date, and starts only with that same date confirmed" do
      decision = double(as_json: { "reason" => "Holiday" })
      allow(PaydayRule::PayPeriodGuard).to receive(:prepare!).and_wrap_original do |original, run, confirmed:|
        raise PaydayRule::PayPeriodGuard::ConfirmationRequired.new("Confirm this pay date. Holiday", decision) unless confirmed

        original.call(run, confirmed: confirmed)
      end
      runs = -> { PayPeriod.where(company: world[:company]).where(start_date: world[:period].start_date) }
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "pay_date_confirmation_required", "payday_decision" => { "reason" => "Holiday" },
        "pay_date" => "2024-01-19")
      expect(runs.call).to be_empty

      # Confirming a date that isn't the payday any more is refused, with the new date shown.
      start_payroll(world, confirmed_pay_date: "2024-01-18")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "pay_date_confirmation_required", "pay_date" => "2024-01-19",
        "error" => "The payday for these dates is now Jan 19, 2024, not Jan 18, 2024 as you confirmed. Check it, then confirm again.")
      expect(runs.call).to be_empty

      start_payroll(world, confirmed_pay_date: "2024-01-19")
      expect(response).to have_http_status(:created), response.body
      expect(runs.call.sole.pay_date).to eq(Date.new(2024, 1, 19))
      audit = AuditLog.where(action: "payroll_submission_periods#start_payroll", record_id: world[:period].id).sole
      expect(audit.metadata).to include("pay_date" => "2024-01-19", "confirmed_pay_date" => "2024-01-19")
    end

    it "refuses to reuse a run it linked by dates when another live run now has the same dates" do
      linked = create(:pay_period, company: world[:company], start_date: world[:period].start_date, end_date: world[:period].end_date,
        pay_date: Date.new(2024, 1, 19))
      expect(world[:period].reload.pay_period_id).to eq(linked.id)
      create(:pay_period, company: world[:company], start_date: world[:period].start_date, end_date: world[:period].end_date,
        pay_date: Date.new(2024, 1, 19))
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("More than one payroll has these dates. Open the right one and use the client's files there.")
      # Files already picked on the linked run keep it.
      allow(PayrollSubmissions::LinkPayPeriod).to receive(:retained_selection?).and_return(true)
      start_payroll(world)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("pay_period_id" => linked.id, "created" => false)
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

    it "isn't open to tax-only staff, a time supervisor, a View As session or a read-only practice copy" do
      expect_refused_for_lookers(world) { |headers| start_payroll(world, headers: headers) }
      expect(PayPeriod.where(company: world[:company]).where(start_date: world[:period].start_date)).to be_empty
    end

    it "records linking a run that already exists" do
      existing = create(:pay_period, company: world[:company], start_date: world[:period].start_date, end_date: world[:period].end_date,
        pay_date: Date.new(2024, 1, 19))
      start_payroll(world)
      expect(response).to have_http_status(:ok), response.body
      expect(world[:period].reload.pay_period_id).to eq(existing.id)
      audit = AuditLog.where(action: "payroll_submission_periods#start_payroll", record_id: world[:period].id).sole
      expect(audit.metadata).to include("pay_period_id" => existing.id, "linked_existing" => true)
    end

    it "refuses a practice copy up front and makes no run" do
      source = create(:company, organization: world[:company].organization)
      world[:company].update_columns(payroll_environment: "migration_rehearsal", test_workspace_purpose: "training_replay",
        migration_source_company_id: source.id, migration_rehearsal_status: "ready")
      expect(world[:company].reload).to be_practice_copy
      count = PayPeriod.where(company: world[:company]).count
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to eq(PayrollSubmissions::StartPayroll::PRACTICE_COPY)
      expect(PayPeriod.where(company: world[:company]).count).to eq(count)
    end

    it "shows starting the payroll in the files' activity, in plain words" do
      start_payroll(world)
      expect(response).to have_http_status(:created), response.body
      log = PayrollSubmissions::Audit.feed(world[:period]).find_by!(action: "payroll_submission_periods#start_payroll")
      expect(AuditLogPresenter::VERBS[log.action]).to eq("started a payroll from the client's files for")
      expect(AuditLogPresenter::VERBS["pay_periods#add_usual_pay"]).to eq("added the usual pay for salaried people to")
      usual = AuditLog.new(action: "pay_periods#add_usual_pay", metadata: { "usual_pay_employee_ids" => [ 1, 2 ] })
      expect(PayRunActivityPhrase.call(usual, run_label: "this run")).to eq("added the usual pay for 2 salaried people to this run")
      usual.metadata = { "usual_pay_employee_ids" => [ 1 ] }
      expect(PayRunActivityPhrase.call(usual, run_label: "this run")).to eq("added the usual pay for 1 salaried person to this run")
    end

    it "shows the real reason when the new run can't be saved" do
      allow_any_instance_of(PayPeriod).to receive(:save!).and_wrap_original do |original, *args|
        run = original.receiver
        run.errors.add(:pay_date, "must be after the end date")
        raise ActiveRecord::RecordInvalid, run
      end
      start_payroll(world)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Pay date must be after the end date")
    end

    it "rechecks write access after taking the locks" do
      allow_any_instance_of(Api::V1::Admin::PayrollSubmissionPeriodsController).to receive(:revalidate_current_company_write_access!)
        .and_raise(Api::V1::Admin::BaseController::CompanyWriteAccessChanged)
      start_payroll(world)
      expect(response).to have_http_status(:forbidden)
      expect(PayPeriod.where(company: world[:company]).where(start_date: world[:period].start_date)).to be_empty
    end
  end
end
