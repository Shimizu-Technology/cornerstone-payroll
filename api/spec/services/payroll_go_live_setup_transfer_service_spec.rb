# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollGoLiveSetupTransferService do
  let(:organization) { create(:organization) }
  let(:source_company) { create(:company, organization:, name: "MoSa's predecessor", email: "old@example.com") }
  let(:company) { create(:company, organization:, name: "MoSa's successor", email: "new@example.com") }
  let(:actor) { create(:user, company:, organization:, role: "super_admin") }
  let(:effective_on) { Date.new(2026, 9, 21) }
  let(:batch) do
    create(:historical_import_batch, company:, status: "locked").tap do |record|
      create(:historical_client_bootstrap, company:, historical_import_batch: record, status: "applied")
    end
  end

  before do
    [ source_company, company ].each do |client|
      client.company_pay_schedules.create!(
        frequency: "biweekly",
        period_rule: client == source_company ? "biweekly" : "manual",
        period_start_weekday: client == source_company ? 1 : nil,
        period_anchor_date: client == source_company ? Date.new(2026, 1, 5) : nil,
        pay_date_rule: client == source_company ? "days_after_period_end" : "manual",
        pay_date_offset_days: client == source_company ? 5 : nil,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: client == source_company ? "operator_confirmed" : "legacy_system_default",
        confirmation_status: client == source_company ? "confirmed" : "needs_confirmation",
        confirmed_by: client == source_company ? actor : nil,
        confirmed_at: client == source_company ? Time.current : nil,
        notes: client == source_company ? "Employer confirmed schedule" : nil
      )
      client.company_workweeks.create!(
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: client == source_company ? "operator_confirmed" : "legacy_system_default",
        confirmation_status: client == source_company ? "confirmed" : "needs_confirmation",
        confirmed_by: client == source_company ? actor : nil,
        confirmed_at: client == source_company ? Time.current : nil,
        notes: client == source_company ? "Employer confirmed workweek" : nil
      )
    end
  end

  it "copies reviewed live setup while leaving paid history and loan balances behind" do
    source_company.update!(payroll_intake_source_types: %w[mosa_revel cornerstone_workbook],
      payroll_intake_primary_portal_source: "cornerstone_workbook")
    source = create(:employee, company: source_company, department: create(:department, company: source_company),
      first_name: "Rowan", last_name: "Halvorsen", hire_date: Date.new(2020, 4, 15), pay_rate: 22.50,
      bank_routing_number_encrypted: "121000358", bank_account_number_encrypted: "123456789")
    target = create(:employee, company:, department: create(:department, company:),
      first_name: "Rowan", last_name: "Halvorsen", ssn_encrypted: source.ssn_digits, hire_date: Date.new(2026, 1, 1), pay_rate: 1)
    EmployeeW4Election.create!(
      company: source_company, employee: source, created_by: actor, effective_on: Date.new(2025, 1, 1),
      filing_status: "single", allowances: 0, additional_withholding: 5, w4_dependent_credit: 0,
      w4_step2_multiple_jobs: false, w4_step4a_other_income: 0, w4_step4b_deductions: 0,
      w4_form_version: 2025, source: "staff", reason: "Source election"
    )
    loan_type = DeductionType.create!(company: source_company, name: "Employee loan", category: "post_tax",
      sub_category: "loan", default_amount: 50, active: true)
    EmployeeDeduction.create!(employee: source, deduction_type: loan_type, amount: 50, active: true)
    EmployeeLoan.create!(company: source_company, employee: source, deduction_type: loan_type, name: "Existing loan",
      original_amount: 500, opening_balance: 500, current_balance: 450, balance_as_of: Date.new(2026, 9, 1),
      balance_source: "quickbooks", status: "active")
    create(:pay_period, :committed, company: source_company)

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)
    expect(review.validation_errors).to be_empty
    expect(review.setup_plan.to_json).not_to include(source.ssn_encrypted)
    expect(review.setup_plan.fetch("company_field_proposals")).to include(include(
      "field" => "email",
      "proposed_value" => "new@example.com",
      "decision" => "retain_successor",
      "requires_review" => true
    ))
    expect(review.setup_plan.fetch("company_field_proposals")).to include(include(
      "field" => "bank_name",
      "decision" => "missing_in_both",
      "requires_review" => true
    ))

    expect do
      described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)
    end.to change(EmployeeW4Election.where(employee: target), :count).by(1)

    expect(target.reload).to have_attributes(hire_date: Date.new(2020, 4, 15), pay_rate: 22.50)
    # M3-4: the reviewed pay rate starts on the go-live date.
    expect(target.compensation_on(effective_on)).to have_attributes(pay_rate: 22.50, effective_on: effective_on, source: "go_live_setup_transfer")
    expect(target.bank_routing_number_encrypted).to be_nil
    expect(target.bank_account_number_encrypted).to be_nil
    expect(company.deduction_types.find_by!(name: "Employee loan")).to have_attributes(default_amount: 50.to_d)
    expect(target.employee_deductions.joins(:deduction_type).find_by!(deduction_types: { name: "Employee loan" })).to have_attributes(amount: 50.to_d)
    expect(target.employee_deductions.joins(:deduction_type).find_by!(deduction_types: { name: "Employee loan" })).not_to be_active
    expect(target.reload.configuration_review_items).to include(include("code" => "loan_balance_not_transferred"))
    expect(target.configuration_review_items).to include(include("code" => "certify_employee_profile"))
    expect(target.configuration_source).to eq("quickbooks_history")
    expect(company.employee_loans).to be_empty
    expect(company.pay_periods).to be_empty
    expect(company.historical_import_batches).to contain_exactly(batch)
    expect(company.reload.email).to eq("new@example.com")
    expect(company.payroll_intake_source_types).to eq(%w[mosa_revel cornerstone_workbook])
    expect(company.payroll_intake_primary_portal_source).to eq("cornerstone_workbook")
    expect(company.company_pay_schedules.find_by!(effective_on: effective_on)).to be_confirmed
  end

  it "keeps the successor's staff-only format configuration when preparing a transfer" do
    source_company.update!(payroll_intake_source_types: [ "mosa_revel" ])
    company.update!(payroll_intake_source_types: [ "spike_email" ])

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)
    expect(review.validation_errors).to be_empty
    expect(review.setup_plan.fetch("company_field_proposals")).to include(
      include("field" => "payroll_intake_source_types", "proposed_value" => [ "spike_email" ]),
      include("field" => "payroll_intake_primary_portal_source", "proposed_value" => nil, "decision" => "retain_successor")
    )
  end

  it "applies the reviewed salary basis and frequency on a future cutover" do
    cutover = PayrollBusinessClock.today + 30
    source = create(:employee, :salary, company: source_company, department: create(:department, company: source_company), salary_type: "annual", pay_frequency: "biweekly")
    target = create(:employee, :salary, company: company, ssn_encrypted: source.ssn_digits,
      salary_type: "per_period", pay_frequency: "semimonthly", pay_rate: 1000)

    review = described_class.preview!(company:, source_company:, batch:, effective_on: cutover, actor:)
    expect(review.validation_errors).to be_empty
    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    expect(target.reload).to have_attributes(salary_type: "per_period", pay_frequency: "semimonthly", pay_rate: 1000)
    expect(target.compensation_on(cutover)).to have_attributes(salary_type: "annual", pay_frequency: "biweekly", pay_rate: 52_000)
  end

  it "copies only a confirmed, reviewed work profile as confirmed and holds readiness for the rest" do
    cutover = PayrollBusinessClock.today + 30
    department = create(:department, company: source_company)
    reviewed, needs_review, unconfirmed = Array.new(3) do
      source = create(:employee, company: source_company, department:, hire_date: Date.new(2026, 1, 5))
      target = create(:employee, company:, ssn_encrypted: source.ssn_digits, hire_date: Date.new(2026, 1, 5))
      [ source, target ]
    end
    create(:employee_work_profile, employee: reviewed.first, confirmed_by: actor)
    create(:employee_work_profile, employee: needs_review.first, confirmed_by: actor, overtime_status: "needs_review")
    create(:employee_work_profile, employee: unconfirmed.first, confirmed_by: nil, confirmed_at: nil,
      confirmation_status: "needs_confirmation")

    review = described_class.preview!(company:, source_company:, batch:, effective_on: cutover, actor:)
    expect(review.validation_errors).to be_empty
    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    copied = ->(pair) { pair.last.employee_work_profiles.find_by!(effective_on: cutover) }
    expect(copied.call(reviewed)).to have_attributes(confirmation_status: "confirmed", source: "production_migration")
    expect(copied.call(needs_review)).to have_attributes(confirmation_status: "needs_confirmation", overtime_status: "needs_review",
      confirmed_by_id: nil, confirmed_at: nil)
    expect(copied.call(unconfirmed)).to have_attributes(confirmation_status: "needs_confirmation", confirmed_by_id: nil)
    expect(copied.call(unconfirmed).notes).to match(/still needs confirmation/)

    readiness = PayrollGoLiveReadiness.new(review.reload)
    expect(readiness.facts.fetch("work_profile_gaps")).to eq(2)
    expect(readiness.blockers).to include("Confirm every active worker's work profile from the go-live date on the Work profiles page")
  end

  it "applies the predecessor's hourly contractor basis on a future cutover" do
    cutover = PayrollBusinessClock.today + 30
    source = create(:employee, :contractor, company: source_company, department: create(:department, company: source_company),
      contractor_pay_type: "hourly", pay_rate: 25)
    target = create(:employee, :contractor, company: company, ssn_encrypted: source.ssn_digits,
      contractor_pay_type: "flat_fee", pay_rate: 500)

    review = described_class.preview!(company:, source_company:, batch:, effective_on: cutover, actor:)
    expect(review.validation_errors).to be_empty
    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    expect(target.reload).to have_attributes(contractor_pay_type: "flat_fee", pay_rate: 500)
    expect(target.compensation_on(cutover - 1)).to have_attributes(contractor_pay_type: "flat_fee", pay_rate: 500)
    expect(target.compensation_on(cutover)).to have_attributes(contractor_pay_type: "hourly", pay_rate: 25)
  end

  it "copies a linked loan field inactive without losing an existing successor ledger" do
    source = create(:employee, company: source_company)
    target = create(:employee, company: company)
    source_field = create(:payroll_field_definition, company: source_company, category: "loan", kind: "deduction", tax_treatment: "post_tax_deduction")
    target_field = create(:payroll_field_definition, company: company, category: "loan", kind: "deduction", tax_treatment: "post_tax_deduction")
    loan = EmployeeLoan.create!(company: source_company, employee: source, name: "Tracked loan", original_amount: 500, current_balance: 450, status: "active")
    source.employee_payroll_fields.create!(payroll_field_definition: source_field, employee_loan: loan, amount: 50, active: true)
    described_class.send(:copy_payroll_fields!, source, target, { source_field => target_field })
    copied = target.employee_payroll_fields.find_by!(payroll_field_definition: target_field)
    expect(copied).not_to be_active
    expect(copied.employee_loan_id).to be_nil
    expect(target.reload.configuration_review_items).to include(include("code" => "loan_balance_not_transferred"))

    target_loan = EmployeeLoan.create!(company: company, employee: target, name: "Verified successor loan", original_amount: 125, current_balance: 125, status: "active")
    copied.update!(employee_loan: target_loan, amount: 25, active: true)
    described_class.send(:copy_payroll_fields!, source, target, { source_field => target_field })
    expect(copied.reload).to have_attributes(employee_loan_id: target_loan.id, amount: 25.to_d, active: true)
    expect(target_loan.reload.current_balance).to eq(125)
  end

  it "copies a retirement proposal but requires certification and leaves tipped history behind" do
    source = create(
      :employee,
      company: source_company,
      department: create(:department, company: source_company),
      first_name: "Tiana",
      last_name: "Server"
    )
    target = create(
      :employee,
      company: company,
      first_name: "Tiana",
      last_name: "Server",
      ssn_encrypted: source.ssn_digits
    )
    source.employee_retirement_elections.create!(
      company: source_company,
      effective_on: Date.new(2026, 1, 1),
      participating: true,
      traditional_contribution_type: "percentage",
      traditional_rate: 0.05,
      source: "staff",
      reason: "Signed election"
    )
    source.employee_tipped_occupations.create!(
      occupation_code: "101",
      effective_from: Date.new(2026, 1, 1)
    )

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)
    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    election = target.reload.employee_retirement_elections.find_by!(effective_on: effective_on)
    expect(election).to have_attributes(
      traditional_rate: 0.05.to_d,
      source: "quickbooks_history"
    )
    expect(target.employee_tipped_occupations).to be_empty
    expect(target.configuration_review_items.pluck("code")).to include(
      "certify_employee_profile",
      "certify_retirement_configuration",
      "certify_tipped_pay"
    )
    expect(target.configuration_review_items).to all(include("requires_certification_evidence" => true))
  end

  it "does not apply a retirement election before its source effective date" do
    source = create(:employee, company: source_company, department: create(:department, company: source_company))
    target = create(:employee, company:, department: create(:department, company:), ssn_encrypted: source.ssn_digits)
    source.employee_retirement_elections.create!(
      company: source_company,
      effective_on: effective_on + 1.day,
      participating: true,
      traditional_contribution_type: "percentage",
      traditional_rate: 0.05,
      source: "staff",
      reason: "Future signed election"
    )

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)
    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    expect(target.reload.employee_retirement_elections).to be_empty
    expect(target.configuration_review_items).to include(include("code" => "certify_retirement_configuration"))
  end

  it "refuses a same-name identity conflict before changing successor setup" do
    source = create(:employee, company: source_company, first_name: "Same", last_name: "Name", ssn_encrypted: "900-70-0101", pay_rate: 30)
    target = create(:employee, company: company, first_name: "Same", last_name: "Name", ssn_encrypted: "900-70-0202", pay_rate: 15)
    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)

    expect(review.validation_errors).to include(/no active predecessor employee has the same verified payroll identity/)
    expect(review.setup_plan.fetch("employee_matches")).to be_empty
    expect(review.validation_errors.join).not_to include(source.ssn_digits, target.ssn_digits)
    expect {
      described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)
    }.to raise_error(ArgumentError, /no active predecessor employee has the same verified payroll identity/)
    expect(target.reload.ssn_digits).to eq("900700202")
    expect(target.pay_rate).to eq(15)
    expect(company.reload.email).to eq("new@example.com")
    expect(company.employee_w4_elections).to be_empty
  end

  it "refuses to match employees by name alone when payroll identity is missing" do
    create(:employee, company: source_company, first_name: "Matching", last_name: "Name")
    target = create(:employee, company: company, first_name: "Matching", last_name: "Name")
    target.update_columns(ssn_encrypted: nil)

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)

    expect(review.validation_errors).to include(/enter a valid SSN or business EIN/)
    expect(review.setup_plan.fetch("employee_matches")).to be_empty
  end

  it "matches a renamed business contractor by verified EIN" do
    source = create(
      :employee,
      company: source_company,
      employment_type: "contractor",
      contractor_type: "business",
      business_name: "Old Trade Name",
      contractor_ein: "66-1234567",
      first_name: "Old",
      last_name: "Contact"
    )
    target = create(
      :employee,
      company: company,
      employment_type: "contractor",
      contractor_type: "business",
      business_name: "Current Trade Name",
      contractor_ein: "66-1234567",
      first_name: "Current",
      last_name: "Contact"
    )

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)

    expect(review.validation_errors).to be_empty
    expect(review.setup_plan.fetch("employee_matches")).to contain_exactly(include(
      "source_employee_id" => source.id,
      "employee_id" => target.id,
      "match_method" => "business_ein"
    ))
    expect(review.warnings).to include(/matched to predecessor Old Contact by verified payroll identity/)
  end

  it "holds copied generic loan defaults inactive while retaining a successor's verified repayment" do
    source = create(:employee, company: source_company, department: create(:department, company: source_company), first_name: "Matched", last_name: "Borrower",
      default_payroll_adjustments: [
        { "label" => "Loan - Installment", "amount" => 250, "treatment" => "post_tax_deduction", "active" => true },
        { "label" => "Health coverage", "amount" => 50, "treatment" => "post_tax_deduction", "active" => true }
      ])
    target = create(:employee, company: company, department: create(:department, company: company), first_name: "Matched", last_name: "Borrower", ssn_encrypted: source.ssn_encrypted)
    field = create(:payroll_field_definition, company: company, name: "Verified repayment", category: "loan", kind: "deduction", tax_treatment: "post_tax_deduction", amount_type: "fixed")
    loan = EmployeeLoan.create!(company: company, employee: target, name: "Verified successor balance", original_amount: 600, current_balance: 600, balance_as_of: effective_on, payment_amount: 250)
    assignment = target.employee_payroll_fields.create!(payroll_field_definition: field, employee_loan: loan, amount: 250, active: true)
    persist_legacy_configuration(PayrollFieldDefinition, company: source_company, name: "Verified repayment", category: "loan", kind: "deduction", tax_treatment: "pre_tax_deduction", amount_type: "percentage", active: false)
    target_type = DeductionType.create!(company: company, name: "Separate tracked deduction", category: "post_tax", sub_category: "loan", active: true)
    EmployeeLoan.create!(company: company, employee: target, name: "Separate balance", original_amount: 100, current_balance: 100, deduction_type: target_type)
    persist_legacy_configuration(DeductionType, company: source_company, name: "Separate tracked deduction", category: "pre_tax", sub_category: "loan", active: false)
    create(:tax_table, tax_year: 2026)
    period = create(:pay_period, company: company, pay_date: effective_on)
    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)

    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    expect(field.reload).to have_attributes(tax_treatment: "post_tax_deduction", amount_type: "fixed", active: true)
    expect(target_type.reload).to have_attributes(category: "post_tax", active: true)
    expect(target.reload.active_payroll_adjustments.pluck("label")).to eq([ "Health coverage" ])
    expect(target.default_payroll_adjustments.find { |entry| entry["label"] == "Loan - Installment" }).to include("amount" => 250, "active" => false)
    expect(target.configuration_review_items).to include(include("code" => "loan_balance_not_transferred"))
    expect(assignment.reload).to have_attributes(employee_loan_id: loan.id, amount: 250.to_d, active: true)
    expect(loan.reload.current_balance).to eq(600)
    expect(loan.loan_transactions).to be_empty
    expect(source.reload.active_payroll_adjustments.pluck("label")).to include("Loan - Installment")

    item = create(:payroll_item, company: company, employee: target, pay_period: period, hours_worked: 80)
    item.sync_default_payroll_adjustments!(target)
    PayrollCalculator.for(target, item).calculate
    item.save!
    expect(item.post_tax_payroll_adjustments_total).to eq(50)
    expect(item.payroll_item_deductions.select { |entry| entry.employee_loan_id == loan.id }.sum(&:amount)).to eq(250)
  end

  it "blocks a transfer when an active employee cannot be matched" do
    create(:employee, company: source_company, first_name: "Source", last_name: "Only")
    create(:employee, company:, first_name: "Successor", last_name: "Only")

    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)

    expect(review.validation_errors).to include(/no active predecessor employee has the same verified payroll identity/)
    expect do
      described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)
    end.to raise_error(ArgumentError, /no active predecessor employee has the same verified payroll identity/)
  end

  it "rejects a stale preview after successor employee setup changes" do
    source = create(:employee, company: source_company, first_name: "Ethan", last_name: "Mercer", pay_rate: 30)
    target = create(:employee, company:, first_name: "Ethan", last_name: "Mercer", pay_rate: 15, ssn_encrypted: source.ssn_encrypted)
    review = described_class.preview!(company:, source_company:, batch:, effective_on:, actor:)

    target.employee_wage_rates.create!(label: "Corrected rate", rate: 25, active: true, is_primary: false)

    expect do
      described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)
    end.to raise_error(ArgumentError, /Source or successor setup changed/)
    expect(target.reload.pay_rate).to eq(15.to_d)
  end

  it "copies semimonthly_nth_weekdays columns during setup transfer" do
    source_company.update!(pay_frequency: "semimonthly")
    company.update!(pay_frequency: "semimonthly")
    source_company.company_pay_schedules.find_by!(ends_on: nil).update!(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      period_start_weekday: nil,
      period_anchor_date: nil,
      semimonthly_weekday: 3,
      semimonthly_first_ordinal: 2,
      semimonthly_second_ordinal: 4,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 0
    )

    source = create(:employee, company: source_company, department: create(:department, company: source_company),
      first_name: "Talia", last_name: "Reyes", pay_rate: 25)
    create(:employee, company:, department: create(:department, company:),
      first_name: "Talia", last_name: "Reyes", pay_rate: 15, ssn_encrypted: source.ssn_encrypted)

    nth_effective_on = Date.new(2026, 9, 24)
    review = described_class.preview!(company:, source_company:, batch:, effective_on: nth_effective_on, actor:)
    expect(review.validation_errors).to be_empty

    described_class.apply!(review:, actor:, acknowledgement: described_class::ACKNOWLEDGEMENT)

    copied = CompanyPaySchedule.for_date(company.id, nth_effective_on)
    expect(copied).to have_attributes(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: 3,
      semimonthly_first_ordinal: 2,
      semimonthly_second_ordinal: 4,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 0,
      period_start_weekday: nil,
      period_anchor_date: nil
    )
  end
end
