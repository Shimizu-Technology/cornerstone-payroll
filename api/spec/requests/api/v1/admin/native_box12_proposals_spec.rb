# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Native Box 12 proposals", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:path) { "/api/v1/admin/year_end/box12_classifications" }
  let(:company) do
    create(:company, name: "Example Diner", ein: "66-0000790", filing_contact_name: "Example Reviewer", pay_frequency: "weekly",
      email: "payroll@example.com", phone: "671-555-0100", address_line1: "100 Example Rd", city: "Tamuning", state: "GU", zip: "96913")
  end
  let(:admin) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:employee) do
    create(:employee, company: company, first_name: "Sam", last_name: "Example", ssn_encrypted: "100-70-0790",
      address_line1: "200 Example Rd", city: "Tamuning", state: "GU", zip: "96913")
  end
  let(:headers) { { "X-Company-Id" => company.id.to_s } }
  let(:submitter) do
    FilingSubmitter.create!(organization: company.organization, ein: "66-0000791", name: "Example Payroll",
      address_line1: "300 Example Rd", city: "Tamuning", state: "GU", zip: "96913", contact_name: "Dana Example",
      contact_phone: "671-555-0101", contact_email: "filing@example.com", bso_user_id: "ABCDEFGH")
  end
  let(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 12, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: admin, confirmed_at: Time.current, notes: "Synthetic workweek")
  end

  before do
    travel_to Time.utc(2027, 2, 1, 2)
    create(:annual_tax_config, tax_year: 2027)
    CompanyAssignment.create!(user: admin, company: company)
    allow_any_instance_of(Api::V1::Admin::YearEndBox12ClassificationsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::YearEndBox12ClassificationsController).to receive(:current_company_id).and_return(company.id)
  end

  after { travel_back }

  def operating_profile(enabled:)
    profile = ClientOperatingProfile.for_date(company.id) || ClientOperatingProfiles::LegacyProfileBuilder.build(company, effective_on: Date.new(2027, 1, 1))
    profile.update!(options: profile.options.deep_merge("year_end" => { "native_box12_proposals" => enabled }))
  end

  def paycheck(start: Date.new(2027, 1, 3), pay_date: start + 10, worker: employee, tips: 0, service_charges: 0, overtime: 5, bonus: 0, rate: 20, source_type: "cornerstone_workbook")
    period = create(:pay_period, :committed, company: company, company_workweek: workweek, start_date: start, end_date: start + 6, pay_date: pay_date)
    gross = 40 * rate + overtime * rate * 1.5 + tips + service_charges + bonus
    item = create(:payroll_item, company: company, pay_period: period, employee: worker, employment_type: worker.employment_type,
      hours_worked: 40, overtime_hours: overtime, pay_rate: rate, reported_tips: tips, service_charge_wages: service_charges,
      bonus: bonus, gross_pay: gross, net_pay: gross - 100, withholding_tax: 100, fit_taxable_wages: gross,
      social_security_taxable_wages: gross - tips, social_security_taxable_tips: tips, medicare_taxable_wages: gross,
      import_source: source_type, import_origin: "intake")
    item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", hours: 40, rate: rate, amount: 40 * rate)
    if overtime.positive?
      item.payroll_item_earnings.create!(category: "overtime", label: "Overtime Pay", hours: overtime, rate: rate * 1.5, amount: overtime * rate * 1.5)
    end
    item.payroll_item_earnings.create!(category: "tips", label: "Tips", amount: tips) if tips.positive?
    item.payroll_item_earnings.create!(category: "service_charge", label: "Service Charges", amount: service_charges) if service_charges.positive?
    item.payroll_item_earnings.create!(category: "bonus", label: "Bonus", amount: bonus) if bonus.positive?
    item
  end

  def applied_hours(item, mode: "weekly_split", week1: 40 + item.overtime_hours, source_payload: {})
    period = item.pay_period
    snapshot = PayrollIntake::WorkweekEvidence.new(pay_period: period, overtime_mode: mode).capture!
    session = create(:payroll_intake_session, company: company, pay_period: period, source_type: item.import_source,
      status: "applied", reviewed_at: Time.current, applied_at: Time.current,
      evidence_snapshot: { "intake_settings" => { "overtime_mode" => mode }, "workweek" => snapshot })
    create(:payroll_intake_row, payroll_intake_session: session, employee: item.employee, applied_payroll_item: item,
      status: "applied", disposition: "included", dispositioned_at: Time.current, week1_hours: week1, week2_hours: 0,
      regular_hours: item.hours_worked, overtime_hours: item.overtime_hours, source_payload: source_payload)
  end

  def occupation(code = "101", worker: employee)
    worker.employee_tipped_occupations.create!(occupation_code: code, effective_from: Date.new(2026, 12, 1))
  end

  def workspace(year = 2027)
    get path, params: { year: year }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  def sources(year = 2027)
    workspace(year).fetch("employees").flat_map { |row| row.fetch("sources") }.index_by { |row| row.fetch("source_id") }
  end

  def save_review(item, source, tp: nil, tt: nil, proposal_digest: nil)
    post path, params: { classification: { tax_year: item.pay_period.pay_date.year, employee_id: item.employee_id, source_scope: "payroll_item",
      payroll_item_id: item.id, cash_tips_reported: tp, qualified_overtime_compensation: tt,
      classification_method: "source_payroll_review", evidence_reference: "Synthetic payroll sources reviewed",
      expected_source_digest: source.fetch("current_source_digest"), expected_proposal_digest: proposal_digest }.compact }, headers: headers, as: :json
  end

  def proposal_query_overhead
    [ true, false ].map do |include_proposals|
      count = 0
      callback = ->(_name, _start, _finish, _id, payload) do
        count += 1 unless payload[:cached] || payload[:name].in?(%w[SCHEMA TRANSACTION])
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        YearEnd::Box12Classifications::Workspace.new(company: company, year: 2027, user: admin, include_proposals: include_proposals).call
      end
      count
    end.reduce(:-)
  end

  def filing_snapshot(year)
    report = W2GuAggregator.new(company, year).generate
    generator = Efw2W2GuGenerator.new(company: company, year: year, submitter: submitter, report: report)
    { report: report, fingerprint: W2FilingInputsFingerprint.new(company: company, year: year, report: report).call,
      csv: W2GuCsvExporter.new(report).generate, efw2: generator.problems.empty? ? generator.generate : generator.problems }
  end

  it "proposes only the FLSA half-time premium and files an amount only after explicit review" do
    create(:employee_work_profile, employee: employee)
    item = paycheck
    applied_hours(item)
    original = item.attributes
    baseline = workspace
    baseline_builder = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2027, user: admin).call
    expect(baseline).to eq(JSON.parse(baseline_builder.to_json))
    # Native source keys from main's Workspace before proposals were added.
    expect(baseline.dig("employees", 0, "sources", 0).keys).to contain_exactly(*%w[
      source_scope source_id label pay_date gross_pay reported_tips social_security_taxable_tips overtime_hours overtime_info
      native_cash_tips_reported native_qualified_overtime_compensation effective_cash_tips_reported
      effective_qualified_overtime_compensation uses_unresolved_tip_fallback needs_tip_review needs_overtime_review
      tip_wage_misclassification correction_count lineage_baseline_conflict coverage_note status current_source_digest classification
    ])

    get "#{path}/csv_preview", params: { year: 2027 }, headers: headers
    csv_baseline = response.body
    expect(response).to have_http_status(:ok)
    expect(Efw2W2GuGenerator.new(company: company, year: 2027, submitter: submitter).problems.join).to match(/Box 12 TT.*unresolved/i)

    operating_profile(enabled: true)
    enabled = nil
    expect { enabled = workspace }.not_to change(YearEndBox12Classification, :count)
    source = enabled.dig("employees", 0, "sources", 0)
    proposal = source.delete("proposal")
    expect(proposal).to include("tt" => { "amount" => 50.0, "basis" => a_string_including("5.00 overtime hours", "$20.00", "× 0.5") })
    expect(enabled).to eq(baseline)
    get "#{path}/csv_preview", params: { year: 2027 }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(csv_baseline)

    expect(Efw2W2GuGenerator.new(company: company, year: 2027, submitter: submitter).problems.join).to match(/Box 12 TT.*unresolved/i)
    operating_profile(enabled: false)
    expect(workspace).to eq(baseline)
    save_review(item, source, tt: "45.00")
    expect(response).to have_http_status(:ok), response.body
    off_filing = filing_snapshot(2027)
    expect(off_filing.dig(:report, :employees, 0, :box12)).to include(a_hash_including(code: "TT", amount: 45.0))

    operating_profile(enabled: true)
    expect(sources.fetch(item.id)).not_to have_key("proposal")
    expect(filing_snapshot(2027)).to eq(off_filing)
    expect(item.reload.attributes).to eq(original)
  end

  it "keeps TT in manual review when another check has non-regular earnings for the same workweeks" do
    create(:employee_work_profile, employee: employee)
    occupation
    item = paycheck(tips: 80)
    applied_hours(item)
    separate = paycheck(start: item.pay_period.end_date, pay_date: Date.new(2027, 2, 1), overtime: 0)
    other_worker = create(:employee, company: company)
    paycheck(start: Date.new(2027, 1, 10), overtime: 0, bonus: 200)
    paycheck(start: item.pay_period.start_date, pay_date: Date.new(2027, 2, 4), worker: other_worker, overtime: 0, bonus: 100)

    operating_profile(enabled: true)
    expect(sources.fetch(item.id).dig("proposal", "tt", "amount")).to eq(50.0)

    separate.payroll_item_earnings.create!(category: "other", label: "Sales commission", amount: 100)
    source = sources.fetch(item.id)
    expect(source.fetch("proposal")).not_to have_key("tt")
    expect(source.dig("proposal", "tt_review_basis")).to match(/another paycheck.*same workweeks/i)
    expect(source.dig("proposal", "tp", "amount")).to eq(80.0)
    expect(source.fetch("needs_overtime_review")).to be(true)
  end

  %w[work_profile occupation intake_row intake_evidence earnings overlapping_check opt_in].each do |changed_input|
    it "rejects a copied draft after a change to #{changed_input}" do
      profile = create(:employee_work_profile, employee: employee)
      tipped_occupation = occupation
      item = paycheck(tips: 80)
      row = applied_hours(item)
      operating_profile(enabled: true)
      old_source = sources.fetch(item.id)
      expect(old_source.dig("proposal", "tp", "amount")).to eq(80.0)
      expect(old_source.dig("proposal", "tt", "amount")).to eq(50.0)

      case changed_input
      when "work_profile" then profile.update!(overtime_status: "needs_review")
      when "occupation" then tipped_occupation.update!(occupation_code: "000")
      when "intake_row" then row.update_columns(week1_hours: 46)
      when "intake_evidence"
        session = row.payroll_intake_session
        session.update_columns(evidence_snapshot: session.evidence_snapshot.deep_merge("workweek" => { "aligned_with_pay_period" => false }))
      when "earnings" then item.payroll_item_earnings.find_by!(category: "tips").update!(label: "Corrected tip earning label")
      when "overlapping_check" then paycheck(start: item.pay_period.end_date, overtime: 0, bonus: 100)
      when "opt_in" then operating_profile(enabled: false)
      end

      expect(sources.fetch(item.id).fetch("current_source_digest")).to eq(old_source.fetch("current_source_digest"))
      expect do
        save_review(item, old_source, tp: "80.00", tt: "50.00", proposal_digest: old_source.fetch("proposal").fetch("digest"))
      end.not_to change(YearEndBox12Classification, :count)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body.fetch("error")).to include("This draft changed; reload")
    end
  end

  it "accepts a current proposal digest with staff-edited amounts" do
    create(:employee_work_profile, employee: employee)
    occupation
    item = paycheck(tips: 80)
    applied_hours(item)
    operating_profile(enabled: true)
    source = sources.fetch(item.id)

    save_review(item, source, tp: "75.00", tt: "45.00", proposal_digest: source.fetch("proposal").fetch("digest"))
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("data")).to include("cash_tips_reported" => 75.0, "qualified_overtime_compensation" => 45.0)
  end

  it "adds a fixed number of proposal queries as eligible checks increase" do
    operating_profile(enabled: true)
    add_checks = lambda do |weeks|
      weeks.each do |week|
        worker = create(:employee, company: company)
        create(:employee_work_profile, employee: worker)
        occupation(worker: worker)
        item = paycheck(start: Date.new(2027, 1, 3) + 7 * week, worker: worker, tips: 80, source_type: "spike_email")
        days = (0..4).map { |offset| { "date" => (item.pay_period.start_date + offset).iso8601, "hours" => 9 } }
        applied_hours(item, mode: "daily_records", source_payload: { "daily_hours" => days })
        item.pay_period.update_columns(company_workweek_id: nil) if week.even?
      end
    end

    add_checks.call(0...2)
    expect(sources.values).to all(include("proposal" => a_hash_including("tp", "tt")))
    overhead = proposal_query_overhead
    add_checks.call(2...10)
    expect(sources.values).to all(include("proposal" => a_hash_including("tp", "tt")))
    expect(proposal_query_overhead).to eq(overhead)
  end

  it "uses the opt-in version covering the pay date for each check" do
    occupation
    before_switch = paycheck(start: Date.new(2027, 1, 3), pay_date: Date.new(2027, 1, 12), tips: 80, overtime: 0)
    paid_during = paycheck(start: Date.new(2027, 1, 10), pay_date: Date.new(2027, 1, 20), tips: 80, overtime: 0)
    after_switch = paycheck(start: Date.new(2027, 1, 24), pay_date: Date.new(2027, 2, 3), tips: 80, overtime: 0)
    enabled = ClientOperatingProfiles::LegacyProfileBuilder.build(company, effective_on: Date.new(2027, 1, 15))
    enabled.update!(ends_on: Date.new(2027, 1, 31), options: enabled.options.deep_merge("year_end" => { "native_box12_proposals" => true }))

    result = sources
    expect(result.fetch(before_switch.id)).not_to have_key("proposal")
    expect(result.fetch(paid_during.id).dig("proposal", "tp", "amount")).to eq(80.0)
    expect(result.fetch(after_switch.id)).not_to have_key("proposal")
  end

  it "leaves exempt, contract-only, bonus, and unreconciled overtime with manual review" do
    create(:employee_work_profile, employee: employee)
    contract = paycheck
    applied_hours(contract, mode: "source_reports")
    unreconciled = paycheck(start: Date.new(2027, 1, 10))
    applied_hours(unreconciled, week1: 46)
    bonus = paycheck(start: Date.new(2027, 1, 17), bonus: 100)
    applied_hours(bonus)
    exempt_worker = create(:employee, :salary, company: company)
    create(:employee_work_profile, employee: exempt_worker)
    exempt = paycheck(start: Date.new(2027, 1, 24), worker: exempt_worker)
    applied_hours(exempt)

    operating_profile(enabled: true)
    result = sources
    expect(result.keys).to contain_exactly(contract.id, unreconciled.id, bonus.id, exempt.id)
    expect(result.values).to all(include("needs_overtime_review" => true))
    expect(result.values.none? { |source| source.key?("proposal") }).to be(true)
  end

  it "requires a confirmed nonexempt profile even when hourly earnings reconcile" do
    item = paycheck
    applied_hours(item)
    create(:employee_work_profile, employee: employee, overtime_status: "needs_review")

    operating_profile(enabled: true)
    expect(sources.fetch(item.id)).not_to have_key("proposal")
  end

  it "proposes the full voluntary tip amount and excludes separately booked mandatory service charges" do
    occupation
    tipped = paycheck(tips: 26_000, service_charges: 450, overtime: 0)
    charges_only = paycheck(start: Date.new(2027, 1, 10), service_charges: 450, overtime: 0)
    mixed_occupation = paycheck(start: Date.new(2027, 1, 17), tips: 200, overtime: 0)
    employee.employee_tipped_occupations.create!(occupation_code: "000", effective_from: Date.new(2027, 1, 17))

    operating_profile(enabled: true)
    result = sources
    expect(result.fetch(tipped.id).fetch("proposal")).to include("tp" => { "amount" => 26_000.0, "basis" => a_string_including("occupation 101") })
    expect(result.fetch(mixed_occupation.id)).not_to have_key("proposal")
    expect(result).not_to have_key(charges_only.id)
  end

  it "uses applied daily work records and does not cap the reported overtime premium" do
    create(:employee_work_profile, employee: employee)
    item = paycheck(source_type: "spike_email", rate: 6_000)
    days = (0..4).map { |offset| { "date" => (item.pay_period.start_date + offset).iso8601, "hours" => 9 } }
    applied_hours(item, mode: "daily_records", source_payload: { "daily_hours" => days })

    operating_profile(enabled: true)
    expect(sources.fetch(item.id).dig("proposal", "tt", "amount")).to eq(15_000.0)
  end

  it "shows proposals only when the pay period and pay date are wholly in 2027" do
    occupation
    create(:employee_work_profile, employee: employee)
    old_year = paycheck(start: Date.new(2026, 12, 20), pay_date: Date.new(2026, 12, 30), tips: 100)
    crossover = paycheck(start: Date.new(2026, 12, 27), tips: 120)
    new_year = paycheck(tips: 140)
    [ old_year, crossover, new_year ].each { |item| applied_hours(item) }
    save_review(old_year, sources(2026).fetch(old_year.id), tp: "100.00", tt: "50.00")
    expect(response).to have_http_status(:ok), response.body
    prior_workspace = workspace(2026)
    prior_filing = filing_snapshot(2026)
    expect(prior_filing.fetch(:efw2)).to start_with("RA")

    operating_profile(enabled: true)
    expect(workspace(2026)).to eq(prior_workspace)
    expect(filing_snapshot(2026)).to eq(prior_filing)
    expect(sources(2026).fetch(old_year.id)).not_to have_key("proposal")
    result = sources
    expect(result.fetch(crossover.id)).not_to have_key("proposal")
    expect(result.fetch(new_year.id).dig("proposal", "tp", "amount")).to eq(140.0)
    expect(result.fetch(new_year.id).dig("proposal", "tt", "amount")).to eq(50.0)
  end
end
