# frozen_string_literal: true

require "rails_helper"

RSpec.describe YearEnd::Checklist do
  before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

  let(:company) { create(:company, ein: "98-7654321") }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, company: company, department: department) }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: "accountant") }

  def pay(pay_date, worker: employee, **amounts)
    period = PayPeriod.find_by(company: company, pay_date: pay_date) ||
      create(:pay_period, :committed, company: company, start_date: pay_date - 17.days, end_date: pay_date - 3.days, pay_date: pay_date)
    create(:payroll_item, {
      company: company, employee: worker, pay_period: period,
      gross_pay: 2_000, net_pay: 1_600, withholding_tax: 150,
      social_security_tax: 124, employer_social_security_tax: 124,
      medicare_tax: 29, employer_medicare_tax: 29,
      social_security_taxable_wages: 2_000, social_security_taxable_tips: 0, medicare_taxable_wages: 2_000,
      fit_taxable_wages: amounts.fetch(:gross_pay, 2_000)
    }.merge(amounts))
  end

  def decide(w2: "cornerstone", form_1099: "no_filing", prior_provider_through: nil)
    { "w2_gu" => [ w2, prior_provider_through ], "form_1099" => [ form_1099, nil ] }.each do |filing_type, (party, through)|
      PayrollFilingResponsibilityRecorder.new(
        company: company, actor: accountant, tax_year: 2026, filing_types: [ filing_type ],
        responsible_party: party, imported_payroll_inclusion: "included", prior_provider_through: through
      ).call
    end
  end

  def checklist
    described_class.new(company: company.reload, year: 2026, user: accountant).call
  end

  def step(result, key)
    result[:steps].find { |entry| entry[:key] == key }
  end

  it "preserves preparation stamps and returns a checklist when filing progress fails" do
    decide(w2: "client")
    allow_any_instance_of(described_class).to receive(:overall_status).and_return("ready")
    baseline = checklist
    allow_any_instance_of(YearEnd::FilingProgress).to receive(:call).and_raise(StandardError, "private details")
    expect(YearEnd::ReadyCheck).not_to receive(:clear)
    expect(Rails.logger).to receive(:warn).with("year_end_filing_progress_failed company_id=#{company.id} tax_year=2026")
    result = checklist
    expect(result[:filing_progress]).to eq([])
    expect(result.except(:filing_progress)).to eq(baseline.except(:filing_progress))
  end

  it "rolls the filing deadline past weekends using the print-step rule" do
    expect(YearEnd::FilingProgress.due_date(2031)).to eq(Date.new(2032, 2, 2))
    expect(YearEnd::FilingProgress.due_date(2026)).to eq(Date.new(2027, 2, 1))
  end

  it "shows only Cornerstone filings and counts clients needing submission near the deadline" do
    decide(w2: "client", form_1099: "cornerstone")
    allow(Date).to receive(:current).and_return(Date.new(2027, 1, 10))
    result = checklist
    expect(result[:filing_progress]).to contain_exactly(hash_including(filing_type: "form_1099_nec", agency: "drt", status: "not_filed", due_date: "2027-02-01"))
    overview = YearEnd::ClientsOverview.new(user: accountant, year: 2026).call
    expect(overview[:filing_reminder_count]).to eq(1)
    PayrollFilingRecord.create!(company: company, filing_type: "form_1099_nec", agency: "drt", tax_year: 2026,
      status: "submitted", submitted_at: Time.current, confirmation_number: "CONF", source_fingerprint: "a" * 64)
    expect(YearEnd::ClientsOverview.new(user: accountant, year: 2026).call[:filing_reminder_count]).to eq(0)
  end

  it "keeps readiness, issue counts and next step unchanged when agency progress changes" do
    pay(Date.new(2026, 3, 6))
    decide
    before = checklist
    overview = -> { YearEnd::ClientsOverview.new(user: accountant, year: 2026).call }
    list_before = overview.call
    %w[ssa drt].each do |agency|
      PayrollFilingRecord.create!(company: company, filing_type: "w2_gu_w3_ss", agency: agency, tax_year: 2026,
        status: "accepted", submitted_at: Time.current, confirmation_number: "CONF", source_fingerprint: "a" * 64)
    end
    after = checklist
    expect(after.slice(:status, :issue_count, :next_step, :steps)).to eq(before.slice(:status, :issue_count, :next_step, :steps))
    expect(after[:filing_progress].map { |f| f[:status] }).to eq(%w[accepted accepted])
    list_after = overview.call
    expect(list_after[:counts]).to eq(list_before[:counts])
    expect(list_after[:clients].map { |r| r.except(:filing_progress) }).to eq(list_before[:clients].map { |r| r.except(:filing_progress) })
    expect(list_after[:clients].first[:issue_count]).to eq(after[:issue_count])
  end

  it "keeps the clients list and checklist in parity with a NULL filing contact" do
    pay(Date.new(2026, 3, 6))
    decide
    company.update_columns(filing_contact_name: nil)
    result = checklist
    row = YearEnd::ClientsOverview.new(user: accountant, year: 2026).call[:clients].find { |entry| entry[:company_id] == company.id }
    expect(row[:issue_count]).to eq(result[:issue_count])
    expect(row[:status]).to eq(result[:status])
    expect(step(result, "employer")[:issues]).to include(a_hash_including(code: "EMPLOYER_CONTACT_NAME_MISSING"))
  end

  it "shows a stored Social Security wage base that differs from the published SSA value as an employer issue" do
    pay(Date.new(2026, 3, 6))
    decide
    config = AnnualTaxConfig.find_by(tax_year: 2026) || create(:annual_tax_config, tax_year: 2026)
    config.update_columns(ss_wage_base: 200_000)

    expect(step(checklist, "employer")[:issues]).to include(
      a_hash_including(code: "EMPLOYER_EFILE_INVALID", message: a_string_including("$200,000.00", "$184,500.00"))
    )

    config.update_columns(ss_wage_base: 184_500)
    expect(step(checklist, "employer")[:issues].pluck(:message).join).not_to include("published SSA value")
  end

  it "contains an aggregator failure without logging private employee data" do
    pay(Date.new(2026, 3, 6))
    decide
    allow(W2GuAggregator).to receive(:new).and_raise(RuntimeError, "private SSN")
    W2FilingReadiness.create!(company: company, year: 2026)
    expect(Rails.logger).to receive(:error).with(/error_class=RuntimeError/)
    result = checklist
    expect(step(result, "reconciliation")[:status]).to eq("action_needed")
    expect(result.to_s).not_to include("private SSN")
  end

  it "keeps cached e-file issue counts in parity and invalidates them on edits" do
    pay(Date.new(2026, 3, 6))
    decide
    employee.update!(state: "ZZ")
    result = checklist
    overview = -> { YearEnd::ClientsOverview.new(user: accountant, year: 2026).call[:clients].find { |row| row[:company_id] == company.id } }
    expect(overview.call[:issue_count]).to eq(result[:issue_count])
    expect(overview.call[:issue_summary]).to include(hash_including(code: "EMPLOYEE_EFILE_INVALID"))
    employee.update!(state: "GU")
    expect(overview.call).to include(status: "needs_action", efile_check_pending: true)
    result = checklist
    expect(overview.call[:issue_count]).to eq(result[:issue_count])
  end

  it "names the client's own firm, never Cornerstone, in who files and the steps it skips" do
    company.organization.update!(name: "Harbor Payroll Co")
    pay(Date.new(2026, 3, 6))
    decide(w2: "cornerstone", form_1099: "client")
    decision = step(checklist, "filing_decision")
    expect(decision[:data][:w2][:label]).to eq("Harbor Payroll Co files")
    expect(decision[:summary]).to eq("W-2s: Harbor Payroll Co files. 1099s: The client files.")

    decide(w2: "client", form_1099: "client")
    expect(step(checklist, "employer")[:summary]).to eq("Harbor Payroll Co files no 2026 forms for this client.")
  end

  it "names the field of each contact problem in the e-file check, so the step can offer an Edit beside it" do
    pay(Date.new(2026, 3, 6))
    decide
    company.update_columns(email: "payroll@example.invalidending", phone: "671555", filing_contact_name: "Payroll Desk")

    issues = step(checklist, "employer")[:issues]
    expect(issues).to include(
      a_hash_including(code: "EMPLOYER_EFILE_INVALID", field: "email", message: a_string_including("Employer contact email")),
      a_hash_including(code: "EMPLOYER_EFILE_INVALID", field: "phone", message: a_string_including("Employer contact phone"))
    )
  end

  it "lists e-file address lines that do not fit by name and shows which ones were abbreviated" do
    pay(Date.new(2026, 3, 6))
    decide
    company.update!(address_line1: "1270 North Marine Corps Drive", address_line2: "Attention Payroll Office Suite 201")
    employee.update!(first_name: "Ana", last_name: "Cruz", address_line1: "777 Pale San Vitores Road #305", address_line2: nil)
    other = create(:employee, company: company, department: department, first_name: "Ben", last_name: "Santos", address_line1: "1234 Marine Corps Drive")
    pay(Date.new(2026, 3, 6), worker: other)

    result = checklist
    employer = step(result, "employer")
    people = step(result, "people")
    expect(employer[:issues]).to include(a_hash_including(code: "EMPLOYER_EFILE_INVALID", field: "ssa_address", address_line: "address_line2",
                                                            message: a_string_including("Employer: the address line 2 \"ATTENTION PAYROLL OFFICE STE 201\" is 32 characters")))
    expect(employer[:data][:efile_address_changes]).to eq([
      { field: "address_line1", before: "1270 North Marine Corps Drive", after: "1270 N MARINE CORPS DR", source: "abbreviated" },
      { field: "address_line2", before: "Attention Payroll Office Suite 201", after: "ATTENTION PAYROLL OFFICE STE 201", source: "abbreviated" }
    ])
    expect(people[:issues]).to include(a_hash_including(code: "EMPLOYEE_EFILE_INVALID", employee_id: employee.id, field: "ssa_address", address_line: "address_line1",
                                                          message: a_string_including("Ana Cruz: the street address \"777 PALE SAN VITORES RD #305\" is 28 characters")))
    expect(people[:data][:efile_address_changes]).to contain_exactly(
      a_hash_including(employee_id: employee.id, name: "Ana Cruz", ssa_address_line1: nil,
                       changes: [ { field: "address_line1", before: "777 Pale San Vitores Road #305", after: "777 PALE SAN VITORES RD #305", source: "abbreviated" } ]),
      a_hash_including(employee_id: other.id, name: "Ben Santos",
                       changes: [ { field: "address_line1", before: "1234 Marine Corps Drive", after: "1234 MARINE CORPS DR", source: "abbreviated" } ])
    )
    row = YearEnd::ClientsOverview.new(user: accountant, year: 2026).call[:clients].find { |entry| entry[:company_id] == company.id }
    expect(row).to include(status: result[:status], issue_count: result[:issue_count])
    expect(described_class.new(company: company.reload, year: 2026, user: accountant).w2_mark_ready_blockers.pluck(:field)).to include("ssa_address")

    employee.update!(ssa_address_line1: "777 PSV Rd #305")
    company.update!(ssa_address_line2: "Attn Payroll Ste 201")
    result = checklist
    expect(step(result, "employer")[:issues].pluck(:field)).not_to include("ssa_address")
    expect(step(result, "people")[:issues].pluck(:field)).not_to include("ssa_address")
    expect(step(result, "people")[:data][:efile_address_changes].find { |entry| entry[:employee_id] == employee.id })
      .to include(ssa_address_line1: "777 PSV Rd #305", changes: [ a_hash_including(after: "777 PSV RD #305", source: "ssa_address") ])
    expect(employee.reload.address_line1).to eq("777 Pale San Vitores Road #305")
  end

  it "keeps employee e-file issues for people named Employer Jones and Submitter Jones" do
    pay(Date.new(2026, 3, 6))
    decide
    %w[Employer Submitter].each do |first_name|
      employee.update!(first_name: first_name, last_name: "Jones", state: "ZZ")
      result = checklist
      expect(step(result, "people")[:issues]).to include(hash_including(code: "EMPLOYEE_EFILE_INVALID", employee_id: employee.id, message: /#{first_name}.*Jones/))
      row = YearEnd::ClientsOverview.new(user: accountant, year: 2026).call[:clients].find { |entry| entry[:company_id] == company.id }
      expect(row).to include(status: result[:status], issue_count: result[:issue_count])
    end
  end

  it "requires the filing decision before anything else" do
    pay(Date.new(2026, 3, 6))

    result = checklist

    expect(result[:status]).to eq("needs_action")
    expect(result[:next_step]).to eq("filing_decision")
    expect(step(result, "filing_decision")[:issues].map { |issue| issue[:code] }).to eq(%w[W2_FILER_NOT_CHOSEN FORM_1099_FILER_NOT_CHOSEN])
    expect(result[:steps].drop(1).map { |entry| entry[:status] }).to all(eq("waiting"))
    expect(described_class.new(company: company, year: 2026).w2_mark_ready_blockers.map { |issue| issue[:code] })
      .to include("W2_FILER_NOT_CHOSEN")
  end

  describe "with only the W-2 decision recorded" do
    before do
      pay(Date.new(2026, 3, 6))
      PayrollFilingResponsibilityRecorder.new(
        company: company, actor: accountant, tax_year: 2026, filing_types: [ "w2_gu" ],
        responsible_party: "cornerstone", imported_payroll_inclusion: "included"
      ).call
    end

    it "checks the W-2s on the W-2 decision alone and keeps the 1099 decision open" do
      result = checklist

      expect(step(result, "filing_decision")[:issues].map { |issue| issue[:code] }).to eq(%w[FORM_1099_FILER_NOT_CHOSEN])
      expect(result[:steps].drop(1).map { |entry| entry[:status] }).not_to include("waiting")
      expect(step(result, "reconciliation")[:status]).to eq("done")
      expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(true)
      expect(result[:status]).to eq("needs_action")
      expect(described_class.new(company: company, year: 2026).w2_mark_ready_blockers).to be_empty
    end

    it "stores the same sign-off flag whether the checklist or a mark-ready attempt writes the e-file check" do
      allow_any_instance_of(described_class).to receive(:reconciliation_step).and_wrap_original do |original, *args|
        original.call(*args).merge(status: "action_needed")
      end
      described_class.new(company: company, year: 2026).w2_mark_ready_blockers
      after_attempt = Rails.cache.read(YearEnd::EfileCheck.key(company.id, 2026))
      checklist
      after_checklist = Rails.cache.read(YearEnd::EfileCheck.key(company.id, 2026))

      expect(after_attempt[:sign_off_needed]).to be(true)
      expect(after_attempt[:sign_off_needed]).to eq(after_checklist[:sign_off_needed])
    end

    it "stamps the cached sign-off flag with the ready mark it was computed against" do
      described_class.new(company: company, year: 2026).w2_mark_ready_blockers
      expect(Rails.cache.read(YearEnd::EfileCheck.key(company.id, 2026))[:readiness]).to be_nil

      readiness = W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready", marked_ready_at: Time.current,
        ready_fingerprint: "a" * 64, marked_ready_by: accountant)
      checklist

      expect(Rails.cache.read(YearEnd::EfileCheck.key(company.id, 2026))[:readiness]).to eq(YearEnd::EfileCheck.readiness_stamp(readiness))
    end

    it "still blocks the W-2s on a real W-2 problem" do
      company.update_columns(ein: nil)

      expect(described_class.new(company: company.reload, year: 2026).w2_mark_ready_blockers.map { |issue| issue[:code] })
        .to eq(%w[EMPLOYER_EIN_MISSING])
    end
  end

  describe "when the 1099 report cannot be built" do
    before { pay(Date.new(2026, 3, 6)) }

    it "leaves the 1099 payee check open with what to do, and keeps it out of the W-2 sign-off" do
      decide(w2: "cornerstone", form_1099: "cornerstone")
      allow(Form1099NecAggregator).to receive(:new).and_raise(RuntimeError, "boom")
      expect(Rails.error).to receive(:report).with(an_instance_of(RuntimeError), hash_including(handled: true)).at_least(:once)

      result = checklist

      people = step(result, "people")
      expect(people[:status]).to eq("action_needed")
      expect(people[:issues]).to contain_exactly(a_hash_including(
        code: "PAYEES_UNAVAILABLE", message: "1099 payees could not be loaded. Open the 2026 1099-NEC report to see the problem, then reload this page."
      ))
      expect(result[:status]).to eq("needs_action")
      expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(true)
      expect(described_class.new(company: company, year: 2026).w2_mark_ready_blockers).to be_empty
    end

    it "says how to fix a missing 1099 threshold, so a 1099-only client is not ready" do
      decide(w2: "client", form_1099: "cornerstone")

      result = checklist

      expect(step(result, "people")[:issues]).to contain_exactly(a_hash_including(
        code: "PAYEES_UNAVAILABLE",
        message: "1099 payees could not be loaded: No 1099_nec reporting threshold is configured for 2026. Fix the 2026 1099-NEC setup, then reload this page."
      ))
      expect(result[:status]).to eq("needs_action")
    end
  end

  describe "prior provider overlap uses the pay date" do
    def imported_paycheck(pay_date, period_start:, period_end:)
      create_historical_filing_source(
        company: company, employee: employee, pay_date: pay_date,
        gross_pay: 2_000, federal_income_tax: 150, social_security_tax: 124, medicare_tax: 29,
        employer_social_security_tax: 124, employer_medicare_tax: 29,
        period_start: period_start, period_end: period_end
      )
    end

    before { decide(prior_provider_through: Date.new(2026, 3, 31)) }

    it "does not count a paycheck paid after the date whose work period started before it" do
      imported_paycheck(Date.new(2026, 4, 17), period_start: Date.new(2026, 3, 29), period_end: Date.new(2026, 4, 11))

      expect(step(checklist, "prior_provider")).to include(status: "done", issues: [])
    end

    it "blocks a paycheck paid on or before the date and names its pay dates" do
      imported_paycheck(Date.new(2026, 3, 27), period_start: Date.new(2026, 3, 8), period_end: Date.new(2026, 3, 21))

      issue = step(checklist, "prior_provider")[:issues].sole
      expect(issue).to include(code: "PRIOR_PROVIDER_OVERLAP", source: "imported_payroll")
      expect(issue[:message]).to start_with("Imported paychecks paid Mar 27, 2026–Mar 27, 2026 are in these W-2 totals")
    end
  end

  it "takes a record that files no forms off the to-do list without deleting anything" do
    pay(Date.new(2026, 6, 5))
    decide(w2: "no_filing", form_1099: "no_filing")

    result = checklist

    expect(result[:status]).to eq("not_filing")
    expect(result[:issue_count]).to eq(0)
    expect(result[:steps].drop(1).map { |entry| entry[:status] }).to all(eq("not_needed"))
    expect(PayPeriod.where(company: company).count).to eq(1)
    expect(PayrollFilingResponsibility.where(company: company, tax_year: 2026).count).to eq(2)
  end

  it "lists missing employer, SSN and address details, and clears each one once fixed" do
    company.update_columns(ein: nil, phone: nil)
    worker = create(:employee, company: company, department: department)
    worker.update_columns(ssn_encrypted: nil, city: nil)
    pay(Date.new(2026, 3, 6), worker: worker)
    decide

    result = checklist

    expect(step(result, "employer")[:issues].map { |issue| issue[:code] }).to eq(%w[EMPLOYER_EIN_MISSING EMPLOYER_PHONE_MISSING])
    people = step(result, "people")
    expect(people[:issues]).to include(a_hash_including(code: "EMPLOYEE_DETAILS_MISSING", employee_id: worker.id))
    expect(people.dig(:data, :employees, 0)).to include(employee_id: worker.id, missing_fields: %w[ssn address])
    expect(people.to_json).not_to include("ssn_encrypted")

    company.update!(ein: "98-7654321", phone: "671-555-0100")
    worker.update_columns(city: "Tamuning")
    result = checklist
    expect(step(result, "employer")[:status]).to eq("done")
    expect(step(result, "people").dig(:data, :employees, 0, :missing_fields)).to eq(%w[ssn])

    worker.update_columns(ssn_encrypted: "123-70-1234")
    expect(step(checklist, "people")[:status]).to eq("done")
  end

  it "blocks on fixable warnings (including unreviewed tips) and needs an acknowledgement for a judgment call" do
    item = pay(Date.new(2026, 4, 3), reported_tips: 200, gross_pay: 2_200, cash_tips_reported: nil,
      fit_taxable_wages: 2_000,
      social_security_taxable_wages: 2_000, social_security_taxable_tips: 200, medicare_taxable_wages: 2_200,
      social_security_tax: 136.40, employer_social_security_tax: 136.40, medicare_tax: 31.90, employer_medicare_tax: 31.90)
    decide

    warnings = step(checklist, "review_warnings")
    codes = warnings[:issues].map { |issue| [ issue[:code], issue[:warning_code] ] }
    expect(codes).to contain_exactly(
      [ "JUDGMENT_WARNING_BLOCKING", "tipped_occupation_code_missing" ],
      [ "JUDGMENT_WARNING_BLOCKING", "tip_classification_unreviewed" ],
      [ "JUDGMENT_WARNING_UNREVIEWED", "inconsistent_fit_taxable_wages" ]
    )
    tips = warnings.dig(:data, :warnings).find { |warning| warning[:code] == "tip_classification_unreviewed" }
    expect(tips).to include(kind: "blocker", status: "blocked")
    fit = warnings.dig(:data, :warnings).find { |warning| warning[:code] == "inconsistent_fit_taxable_wages" }
    expect(fit).to include(kind: "acknowledge", status: "needs_review")

    create(:employee_tipped_occupation, employee: employee)
    YearEndBox12Classification.create!(
      company: company, employee: employee, tax_year: 2026,
      source_scope: "payroll_item", payroll_item: item,
      cash_tips_reported: 200.0, classification_method: "pos_tender_reconciliation",
      evidence_reference: "Checked the tip log; all tips were cash tips.",
      reviewed_by: accountant, reviewed_by_name: accountant.name,
      reviewed_by_email: accountant.email, reviewed_by_role: accountant.role,
      reviewed_at: Time.current
    )
    YearEnd::AcknowledgementRecorder.new(
      company: company, actor: accountant, tax_year: 2026, warning_code: "inconsistent_fit_taxable_wages",
      warning_digest: fit[:digest], note: "Confirmed FIT taxable wages against saved paycheck."
    ).call

    warnings = step(checklist, "review_warnings")
    expect(warnings[:status]).to eq("done")
    expect(warnings.dig(:data, :warnings, 0)).to include(status: "reviewed", acknowledgement: a_hash_including(note: "Confirmed FIT taxable wages against saved paycheck."))

    pay(Date.new(2026, 5, 1), reported_tips: 0, gross_pay: 2_050, fit_taxable_wages: 2_000,
      social_security_taxable_wages: 2_050, social_security_taxable_tips: 0, medicare_taxable_wages: 2_050)
    warnings = step(checklist, "review_warnings")
    expect(warnings[:issues]).to contain_exactly(a_hash_including(code: "JUDGMENT_WARNING_UNREVIEWED", message: a_string_including("data changed")))
  end

  it "blocks ready when opening balances cover a period the prior provider files" do
    create_historical_filing_source(
      company: company, employee: employee, pay_date: Date.new(2026, 6, 30),
      gross_pay: 12_000, federal_income_tax: 900, social_security_tax: 744, medicare_tax: 174,
      employer_social_security_tax: 744, employer_medicare_tax: 174,
      period_type: "opening_summary", period_start: Date.new(2026, 1, 1), period_end: Date.new(2026, 6, 30)
    )
    pay(Date.new(2026, 8, 7))
    decide(prior_provider_through: Date.new(2026, 3, 31))

    result = checklist

    overlap = step(result, "prior_provider")
    expect(overlap[:status]).to eq("action_needed")
    expect(overlap[:issues]).to contain_exactly(a_hash_including(code: "PRIOR_PROVIDER_OVERLAP", source: "opening_balances"))
    expect(overlap[:issues].first[:message]).to include("Jan 1, 2026", "Mar 31, 2026")
    expect(described_class.new(company: company, year: 2026).w2_mark_ready_blockers.map { |issue| issue[:code] })
      .to include("PRIOR_PROVIDER_OVERLAP")

    decide(prior_provider_through: nil)
    expect(step(checklist, "prior_provider")[:status]).to eq("done")
  end

  it "ignores contractor-only payroll in the prior provider's W-2 period" do
    contractor = create(:employee, :contractor, company: company, department: department)
    pay(Date.new(2026, 2, 6), worker: contractor, employment_type: "contractor", social_security_tax: 0, medicare_tax: 0,
      employer_social_security_tax: 0, employer_medicare_tax: 0, social_security_taxable_wages: nil, social_security_taxable_tips: nil,
      medicare_taxable_wages: nil, withholding_tax: 0)
    pay(Date.new(2026, 8, 7))
    decide(prior_provider_through: Date.new(2026, 3, 31))

    expect(step(checklist, "prior_provider")).to include(status: "done", issues: [])

    pay(Date.new(2026, 3, 6))
    expect(step(checklist, "prior_provider")[:issues]).to contain_exactly(a_hash_including(code: "PRIOR_PROVIDER_OVERLAP", source: "cornerstone_payroll"))
  end

  it "shows an unresolved opening-balance cutover once in close-out and blocks marking W-2s ready" do
    item = pay(Date.new(2026, 3, 6))
    create_historical_filing_source(
      company: company, employee: employee, pay_date: Date.new(2026, 3, 20),
      gross_pay: 2_000, federal_income_tax: 150, social_security_tax: 124, medicare_tax: 29,
      employer_social_security_tax: 124, employer_medicare_tax: 29
    )
    decide

    report = W2GuAggregator.new(company, 2026).generate
    problems = Efw2W2GuGenerator.new(company: company, year: 2026, submitter: nil, report: report).structured_problems
    filing_problem = problems.find { |problem| problem[:code] == :cutover_overlap_unresolved }
    expect(filing_problem).to include(employee_id: employee.id, message: a_string_including("paycheck ##{item.id}"))
    preflight = W2GuPreflightValidator.new(company: company, year: 2026).run
    expect(preflight.fetch(:findings)).to include(a_hash_including(code: "BRIDGE_OVERLAP_NEEDS_DISPOSITION"))

    result = checklist
    matching_issues = result.fetch(:steps).flat_map { |entry| entry.fetch(:issues) }
      .select { |issue| issue[:message].include?("overlaps an imported historical balance cutover") }
    expect(matching_issues).to contain_exactly(a_hash_including(code: "EMPLOYEE_EFILE_INVALID", employee_id: employee.id,
      message: filing_problem.fetch(:message)))
    expect(step(result, "people").fetch(:issues)).to include(matching_issues.sole)
    expect(step(result, "prior_provider").fetch(:issues)).to be_empty
    expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(false)
    expect(described_class.new(company: company, year: 2026).w2_mark_ready_blockers).to include(matching_issues.sole)
  end

  describe "one-off contractor payees" do
    before { create(:information_return_threshold, tax_year: 2026, threshold_amount: 2_000) }

    def contractor_check(amount, number)
      create(:non_employee_check, company: company, check_type: "contractor", payable_to: "Synthetic Roofing", amount: amount,
        check_number: number, payment_period_type: "none", tax_year: nil, tax_month: nil, payment_date: Date.new(2026, 5, 2), printed_at: Time.current)
    end

    def identify(payee, note: "Synthetic Roofing LLC, W-9 on file in the client folder; EIN on the W-9.")
      YearEnd::AcknowledgementRecorder.new(company: company, actor: accountant, tax_year: 2026,
        warning_code: payee[:code], warning_digest: payee[:digest], note: note).call
    end

    it "blocks the 1099s until staff record why no 1099 is due, and again when the checks change" do
      first = contractor_check(1_500, "9001")
      second = contractor_check(1_000, "9002")
      decide(w2: "client", form_1099: "cornerstone")

      people = step(checklist, "people")
      payee = people.dig(:data, :one_off_payees).sole
      expect(payee).to include(name: "Synthetic Roofing", total_compensation: 2_500.0, status: "needs_identity", checks_path: "/checks-payments")
      expect(payee[:checks].map { |check| check[:id] }).to eq([ first.id, second.id ])
      expect(people[:issues]).to contain_exactly(a_hash_including(
        code: "PAYEE_IDENTITY_UNRESOLVED", warning_code: payee[:code], payee_key: payee[:payee_key],
        message: "Synthetic Roofing was paid $2,500.00 by checks 9001 and 9002 with no contractor record or TIN. " \
                 "Link the checks to a contractor, or record why no 1099 is due."
      ))
      expect(checklist[:status]).to eq("needs_action")

      identify(payee)
      result = checklist
      expect(step(result, "people")).to include(status: "done", issues: [])
      expect(step(result, "people").dig(:data, :one_off_payees, 0)).to include(status: "identified")
      expect(AuditLog.where(action: "year_end_acknowledgements#recorded", company_id: company.id).count).to eq(1)

      contractor_check(400, "9003")
      issue = step(checklist, "people")[:issues].sole
      expect(issue[:message]).to start_with("Synthetic Roofing needs to be resolved again: the checks changed")
    end

    it "leaves the 1099 filing out of progress and reminders while no payee gets a 1099" do
      decide(w2: "client", form_1099: "cornerstone")
      allow(Date).to receive(:current).and_return(Date.new(2027, 1, 10))
      overview = -> { YearEnd::ClientsOverview.new(user: accountant, year: 2026).call }
      expect(checklist[:filing_progress]).to eq([])
      expect(overview.call[:clients].sole[:filing_progress]).to eq([])
      expect(overview.call[:filing_reminder_count]).to eq(0)

      contractor_check(2_500, "9001")
      expect(checklist[:filing_progress].map { |filing| filing[:filing_type] }).to eq(%w[form_1099_nec])
      expect(overview.call[:filing_reminder_count]).to eq(1)
    end

    it "keeps the 1099 filing due while a smaller one-off payee could reach the threshold with a contractor's pay" do
      contractor = create(:employee, :contractor, company: company, department: department)
      pay(Date.new(2026, 3, 6), worker: contractor, employment_type: "contractor", gross_pay: 1_500, withholding_tax: 0,
        social_security_tax: 0, medicare_tax: 0, employer_social_security_tax: 0, employer_medicare_tax: 0)
      contractor_check(400, "9001")
      decide(w2: "client", form_1099: "cornerstone")
      allow(Date).to receive(:current).and_return(Date.new(2027, 1, 10))
      expect(checklist[:filing_progress]).to eq([])
      expect(YearEnd::ClientsOverview.new(user: accountant, year: 2026).call[:filing_reminder_count]).to eq(0)

      contractor_check(200, "9002")
      expect(checklist[:filing_progress].map { |filing| filing[:filing_type] }).to eq(%w[form_1099_nec])
      overview = YearEnd::ClientsOverview.new(user: accountant, year: 2026).call
      expect(overview[:clients].sole[:filing_progress].map { |filing| filing[:filing_type] }).to eq(%w[form_1099_nec])
      expect(overview[:filing_reminder_count]).to eq(1)
    end

    it "refuses an identification made on checks that have since changed" do
      contractor_check(2_500, "9001")
      decide(w2: "client", form_1099: "cornerstone")
      payee = step(checklist, "people").dig(:data, :one_off_payees).sole
      contractor_check(100, "9002")

      expect { identify(payee) }.to raise_error(YearEnd::AcknowledgementRecorder::StaleWarning)
    end

    it "asks again, and refuses the old identification, when two checks are edited by offsetting amounts" do
      first = contractor_check(1_500, "9001")
      second = contractor_check(1_000, "9002")
      decide(w2: "client", form_1099: "cornerstone")
      seen = step(checklist, "people").dig(:data, :one_off_payees).sole
      identify(seen)
      expect(step(checklist, "people").dig(:data, :one_off_payees, 0)).to include(status: "identified")

      # Same checks, same $2,500.00 total, different amounts on each.
      first.update_columns(amount: 1_200)
      second.update_columns(amount: 1_300)

      payee = step(checklist, "people").dig(:data, :one_off_payees).sole
      expect(payee).to include(total_compensation: 2_500.0, status: "needs_identity", acknowledgement_stale: true)
      expect(payee[:checks].map { |check| check[:amount] }).to eq([ 1_200.0, 1_300.0 ])
      expect(payee[:digest]).not_to eq(seen[:digest])
      expect { identify(seen) }.to raise_error(YearEnd::AcknowledgementRecorder::StaleWarning)
      expect(YearEnd::ClientsOverview.new(user: accountant, year: 2026).send(:unidentified_one_off_payees)[company.id]).to eq(1)
    end

    it "counts one-off payees in step 1 so the 1099 answer is not defaulted to no 1099s" do
      contractor_check(2_500, "9001")

      data = step(checklist, "filing_decision")[:data]

      expect(data).to include(contractor_count: 0, one_off_payee_count: 1)
    end

    it "does not cite the W-3SS for a 1099-only client" do
      company.update_columns(phone: nil, email: nil)
      contractor_check(2_500, "9001")
      decide(w2: "client", form_1099: "cornerstone")

      employer = step(checklist, "employer")

      expect(employer[:issues].map { |issue| issue[:message] }).to eq([
        "Add the employer phone number. It prints in the payer box on each 1099.",
        "Add the employer email for the Form 1096 contact."
      ])
      expect(employer[:summary]).to eq("These print on every 1099.")
    end

    it "does not hold up the W-2s" do
      contractor_check(2_500, "9001")
      pay(Date.new(2026, 3, 6))
      decide(w2: "cornerstone", form_1099: "cornerstone")

      result = checklist
      expect(step(result, "people")[:issues].map { |issue| issue[:code] }).to eq(%w[PAYEE_IDENTITY_UNRESOLVED])
      expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(true)
    end
  end

  describe "W-2 flags from the year-end wage rebuild" do
    it "blocks a paycheck that withheld FICA on a Section 125 benefit and asks for review of inconsistent FIT wages" do
      pay(Date.new(2026, 3, 6))
      decide
      report = W2GuAggregator.new(company, 2026).generate
      report[:employees].first.merge!(fica_withheld_on_section_125: true, inconsistent_fit_taxable_wages: true)
      allow(W2GuAggregator).to receive(:new).and_return(instance_double(W2GuAggregator, generate: report))

      warnings = step(checklist, "review_warnings")
      by_code = warnings.dig(:data, :warnings).index_by { |warning| warning[:code] }
      expect(by_code.fetch("fica_withheld_on_section_125")).to include(kind: "blocker", status: "blocked")
      expect(by_code.fetch("fica_withheld_on_section_125")[:explanation]).to include("refund the employee", "941-X")
      expect(by_code.fetch("inconsistent_fit_taxable_wages")).to include(kind: "acknowledge", status: "needs_review")
      expect(warnings[:issues].map { |issue| [ issue[:code], issue[:warning_code] ] }).to include(
        [ "JUDGMENT_WARNING_BLOCKING", "fica_withheld_on_section_125" ],
        [ "JUDGMENT_WARNING_UNREVIEWED", "inconsistent_fit_taxable_wages" ]
      )
      expect(described_class.new(company: company, year: 2026).w2_mark_ready_blockers.map { |issue| issue[:warning_code] })
        .to include("fica_withheld_on_section_125")
    end

    it "flags FICA withheld on a Section 125 benefit from a real paycheck" do
      item = pay(Date.new(2026, 3, 6))
      type = persist_legacy_configuration(DeductionType, company: company, name: "Section 125 health", category: "pre_tax", sub_category: "insurance")
      # The paycheck's stored Medicare base still includes the $100 benefit.
      item.payroll_item_deductions.create!(deduction_type: type, label: type.name, category: "pre_tax", amount: 100)
      decide

      codes = step(checklist, "review_warnings").dig(:data, :warnings).map { |warning| warning[:code] }
      expect(codes).to include("fica_withheld_on_section_125")
    end
  end

  it "is ready once every step is done and the W-2s are marked ready on the current numbers" do
    pay(Date.new(2026, 3, 6))
    decide

    result = checklist
    expect(result[:next_step]).to eq("mark_ready")
    expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(true)

    fingerprint = W2FilingInputsFingerprint.new(company: company, year: 2026).call
    W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready", preflight_fingerprint: fingerprint,
      ready_fingerprint: fingerprint, marked_ready_at: Time.current, marked_ready_by: accountant)

    expect(checklist).to include(status: "ready", issue_count: 0)

    pay(Date.new(2026, 4, 3))
    result = checklist
    expect(result[:status]).to eq("needs_action")
    expect(step(result, "mark_ready")[:issues].first[:message]).to include("changed after the W-2s were marked ready")
  end

  describe "print and file" do
    it "offers a 1099 draft and flags the final e-file until the firm's DRT transmitter code is saved" do
      owner = create(:user, company: company, organization: company.organization, role: "admin")
      contractor = create(:employee, :contractor, company: company, department: department)
      create(:information_return_threshold, tax_year: 2026, threshold_amount: 2_000)
      pay(Date.new(2026, 2, 6), worker: contractor, employment_type: "contractor", gross_pay: 3_000, net_pay: 3_000,
        social_security_tax: 0, medicare_tax: 0, employer_social_security_tax: 0, employer_medicare_tax: 0, withholding_tax: 0)
      decide(w2: "client", form_1099: "cornerstone")
      fingerprint = Form1099InputsFingerprint.new(company: company, year: 2026).call
      Form1099FilingReadiness.create!(company: company, tax_year: 2026, ready_fingerprint: fingerprint, marked_ready_by: owner, marked_ready_at: Time.current)
      forms = lambda do
        result = described_class.new(company: company, year: 2026, user: owner).call
        step(result, "print_and_file").dig(:data, :documents).select { |document| document[:key] == "form_1099_pub1220" }
      end

      final, draft = forms.call
      expect(final).to include(available: false, draft: false, missing_transmitter_code: true)
      expect(final.dig(:download, :params, :mode)).to eq("final")
      expect(draft).to include(available: true, draft: true, draft_confirmation: a_string_including("Test file only"))
      expect(draft.dig(:download, :params, :mode)).to eq("draft")

      FilingSubmitter.create!(organization: company.organization, tcc: "ABCDE")
      expect(forms.call.sole).to include(available: true, draft: false)
    end

    it "lists independent 1099 drafts for a 1099-only client" do
      decide(w2: "client", form_1099: "cornerstone")
      result = step(checklist, "print_and_file")
      expect(result[:status]).to eq("available")
      documents = result.dig(:data, :documents)
      expect(documents.pluck(:key)).to eq(%w[form_1099_recipient_copies form_1099_payer_record form_1099_pub1220 form_1096_totals])
      expect(documents).to all(include(draft: true))
      expect(documents.find { |document| document[:key] == "form_1099_pub1220" }).to include(
        contains_full_tin: true, draft_confirmation: "Test file only — review it, but don't upload it as your filing."
      )
    end

    it "waits for the W-2 decision and is not needed when the client files its own W-2s" do
      pay(Date.new(2026, 3, 6))
      expect(step(checklist, "print_and_file")).to include(status: "waiting", number: 8)

      decide(w2: "client")
      expect(step(checklist, "print_and_file")).to include(status: "not_needed", data: {})
    end

    it "lists draft copies before the W-2s are marked ready and final ones after, without changing the checklist's status" do
      pay(Date.new(2026, 3, 6))
      decide

      result = checklist
      print_step = step(result, "print_and_file")
      expect(print_step).to include(status: "available", number: 8, title: "Print and file", issues: [])
      expect(print_step.dig(:data, :final)).to be(false)
      documents = print_step.dig(:data, :documents)
      expect(documents.map { |document| document[:key] }).to eq(%w[w2_employee_copies w2_drt_copy_1 w2_efile w3ss_totals])
      expect(documents.first).to include(
        title: "Employee copies (B and C)", description: "Print and give to each employee by Feb 1, 2027.",
        contains_full_ssn: false, draft: true, available: true, unavailable_reason: nil,
        download: { path: "/admin/reports/w2_gu_employee_copies", params: { year: 2026 } }
      )
      # An accountant without client management can't download full SSNs.
      expect(documents[1]).to include(title: "Copy 1 for Guam DRT", description: "Your record; not mailed when you e-file.",
        contains_full_ssn: true, draft: true, available: false, unavailable_reason: "Needs client-management access (contains full SSNs).",
        download: { path: "/admin/reports/w2_gu_copy_1_drt", params: { year: 2026 } })
      expect(documents[2]).to include(format: "txt", contains_full_ssn: true, available: false,
        draft_confirmation: a_string_including("Test file only"),
        download: { path: "/admin/reports/w2_gu_efw2", params: { year: 2026, mode: "draft" } })
      expect(documents[3]).to include(title: "W-3SS totals (for your records)", available: true, draft_confirmation: nil,
        download: { path: "/admin/reports/w3ss_pdf", params: { year: 2026, mode: "draft" } })
      expect(result).to include(status: "needs_action", next_step: "mark_ready", issue_count: 1)

      fingerprint = W2FilingInputsFingerprint.new(company: company, year: 2026).call
      W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready", preflight_fingerprint: fingerprint,
        ready_fingerprint: fingerprint, marked_ready_at: Time.current, marked_ready_by: accountant)

      result = checklist
      expect(result).to include(status: "ready", issue_count: 0, next_step: nil)
      expect(step(result, "print_and_file").dig(:data, :final)).to be(true)
      expect(step(result, "print_and_file").dig(:data, :documents)[2]).to include(draft_confirmation: nil,
        download: { path: "/admin/reports/w2_gu_efw2", params: { year: 2026, mode: "final" } })
      expect(step(result, "print_and_file").dig(:data, :documents).map { |document| document[:draft] }).to eq([ false, false, false, false ])
    end

    it "offers Copy 1 to staff who may sign off the W-2s" do
      pay(Date.new(2026, 3, 6))
      decide
      manager = create(:user, company: company, organization: company.organization, role: "manager")

      documents = step(described_class.new(company: company.reload, year: 2026, user: manager).call, "print_and_file").dig(:data, :documents)
      expect(documents[1]).to include(available: true, unavailable_reason: nil)
      expect(documents[2]).to include(available: true, unavailable_reason: nil)
    end

    it "keeps a practice copy's documents drafts and withholds Copy 1" do
      pay(Date.new(2026, 3, 6))
      decide
      fingerprint = W2FilingInputsFingerprint.new(company: company, year: 2026).call
      W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready", preflight_fingerprint: fingerprint,
        ready_fingerprint: fingerprint, marked_ready_at: Time.current, marked_ready_by: accountant)
      company.update_columns(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_source_company_id: create(:company, organization: company.organization).id, migration_rehearsal_status: "ready")
      admin = create(:user, company: company, organization: company.organization, role: "admin")

      print_step = step(described_class.new(company: company.reload, year: 2026, user: admin).call, "print_and_file")
      expect(print_step[:summary]).to start_with("This is a practice copy")
      expect(print_step.dig(:data, :final)).to be(false)
      employee_copies, copy_1, efile, totals = print_step.dig(:data, :documents)
      expect(employee_copies).to include(draft: true, available: true)
      expect(copy_1).to include(draft: true, available: false, unavailable_reason: "Not available in a practice copy — it contains full SSNs.")
      expect(efile).to include(draft: true, available: false, unavailable_reason: "Not available in a practice copy — it contains full SSNs.")
      expect(totals).to include(draft: true, available: false, unavailable_reason: "Not available in a practice copy.")
    end

    # IRS General Instructions for Forms W-2 and W-3 (2026), Box 14b: with
    # tips from more than two occupations, any two codes go on the W-2. It is
    # a judgment call to acknowledge, not a blocker. The request spec checks
    # the clients list agrees.
    it "asks staff to confirm the two Box 14b codes for tips from more than two occupations instead of blocking" do
      pay(Date.new(2026, 3, 6))
      decide
      %w[101 202 303].each { |code| create(:employee_tipped_occupation, employee: employee, occupation_code: code, effective_from: Date.new(2026, 1, 1)) }

      result = checklist
      expect(step(result, "people")).to include(status: "done", issues: [])
      warning = step(result, "review_warnings").dig(:data, :warnings).find { |entry| entry[:code] == "box14b_more_than_two_codes" }
      expect(warning).to include(kind: "acknowledge", status: "needs_review",
        explanation: "Tips were received in more than two occupations. The W-2 shows two codes, as the IRS allows, and always includes 000 when any tips came from a nonqualifying occupation. Confirm these are right.")
      expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(false)
      expect(result).to include(status: "needs_action", issue_count: 1)

      YearEnd::AcknowledgementRecorder.new(
        company: company, actor: accountant, tax_year: 2026, warning_code: "box14b_more_than_two_codes",
        warning_digest: warning[:digest], note: "Tips came from three occupations; 101 and 202 are right."
      ).call
      result = checklist
      expect(step(result, "mark_ready").dig(:data, :can_mark_ready)).to be(true)
      expect(result).to include(status: "needs_action", issue_count: 1)

      fingerprint = W2FilingInputsFingerprint.new(company: company, year: 2026).call
      W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready", preflight_fingerprint: fingerprint,
        ready_fingerprint: fingerprint, marked_ready_at: Time.current, marked_ready_by: accountant)

      expect(checklist).to include(status: "ready", issue_count: 0)
    end

    it "explains why copies are unavailable when there are no W-2 employees" do
      decide

      documents = step(checklist, "print_and_file").dig(:data, :documents)
      expect(documents.map { |document| document[:unavailable_reason] }).to all(eq("No employees have 2026 W-2 wages."))
      expect(documents.map { |document| document[:available] }).to all(be(false))
    end
  end

  it "reuses the W-2GU report for the readiness fingerprint" do
    pay(Date.new(2026, 3, 6))
    decide
    fingerprint = W2FilingInputsFingerprint.new(company: company, year: 2026).call
    W2FilingReadiness.create!(company: company, year: 2026, status: "filing_ready", preflight_fingerprint: fingerprint,
      ready_fingerprint: fingerprint, marked_ready_at: Time.current)

    expect(W2GuAggregator).to receive(:new).once.and_call_original
    expect(checklist[:status]).to eq("ready")
  end
end
