# frozen_string_literal: true

require "rails_helper"

# A recurring taxable "Bonus" that covers a 401(k) contribution stayed at its
# full amount when the yearly limit cut the contribution on the last payday.
# The Correct window must be able to change that saved pay line by its own
# identity (a payroll adjustment or a payroll field entry), never by the
# generic bonus column, and every total must follow.
RSpec.describe "Correcting a saved pay line on a finished paycheck" do
  let(:company) { create(:company, auto_create_fit_check: true) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:prior_period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 22),
      end_date: Date.new(2026, 12, 5), pay_date: Date.new(2026, 12, 10))
  end
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 12, 6),
      end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24))
  end
  let(:correction_date) { Date.new(2026, 12, 29) }

  before do
    config = create(:annual_tax_config, tax_year: 2026, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES)
    data = AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.fetch("single")
    status = create(:filing_status_config, annual_tax_config: config, standard_deduction: data.fetch(:adjustment))
    data.fetch(:standard).each_with_index do |(minimum, maximum, rate), index|
      create(:tax_bracket, filing_status_config: status, bracket_order: index + 1, min_income: minimum, max_income: maximum, rate: rate)
    end
  end

  def owner!(first_name, **attributes)
    create(:employee, company: company, first_name: first_name, last_name: "Example", employment_type: "salary",
      pay_rate: 52_000, pay_frequency: "biweekly", filing_status: "single", employer_retirement_match_rate: 0.04,
      payment_delivery_method: "direct_deposit", **attributes)
  end

  # Earlier pay this year, well under the Social Security wage base: a pay
  # cut for someone over it is refused (see below).
  def prior_pay!(employee)
    item = prior_period.payroll_items.build(employee: employee, company: company, employment_type: "salary",
      pay_rate: employee.pay_rate, bonus: 20_000)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    record_committed!(item)
  end

  def record_committed!(item)
    employee = item.employee
    employee.ytd_totals_for(2026).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: 2026).add_payroll_item!(item)
    # A payroll posts its liabilities once; with two people on the last
    # payday, both paychecks are saved first (see both_last_paydays!).
    PayrollLiabilityPostingService.post!(pay_period: item.pay_period, actor: actor) unless @post_later && item.pay_period_id == period.id
    item.reload
  end

  def both_last_paydays!
    @post_later = true
    [ avery_original, blake_original ].tap { PayrollLiabilityPostingService.post!(pay_period: period, actor: actor) }
  end

  def last_payday!(employee, **inputs)
    item = period.payroll_items.build(employee: employee, company: company, employment_type: "salary",
      pay_rate: employee.pay_rate, payment_delivery_method: "direct_deposit", **inputs)
    yield item if block_given?
    PayrollCalculator.for(employee, item).calculate
    item.save!
    record_committed!(item)
  end

  def preview(employee, inputs)
    IssueCorrectivePaycheckService.preview(original_pay_period: period, employee: employee, corrected_inputs: inputs, pay_date: correction_date)
  end

  def issue(employee, inputs, digest: nil)
    IssueCorrectivePaycheckService.issue!(original_pay_period: period, employee: employee, corrected_inputs: inputs,
      pay_date: correction_date, reason: "Bonus should match the capped 401(k)", actor: actor, expected_review_digest: digest).last
  end

  def line_key(result, label)
    result.dig(:meta, :pay_lines).find { |line| line[:label] == label }.fetch(:key)
  end

  def active_items(employee)
    employee.payroll_items.financially_reportable.joins(:pay_period).merge(PayPeriod.reportable_committed)
  end

  def total(employee, field)
    active_items(employee).sum(field)
  end

  # Person 1: the Bonus is a saved payroll adjustment, the 401(k) is pre-tax.
  let(:avery) do
    owner!("Avery").tap do |employee|
      prior_pay!(employee)
      employee.employee_retirement_year_inputs.create!(company: company, tax_year: 2026, source_reference: "Synthetic plan statement",
        reason: "Deferrals made earlier this year", external_traditional_deferrals: 24_000)
      verify_synthetic_retirement_plan!(employee, period.pay_date, traditional_contribution_type: "fixed", traditional_amount: 1_000,
        traditional_rate: 0, roth_rate: 0)
    end
  end
  let(:avery_original) do
    last_payday!(avery) do |item|
      item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 1_000, "treatment" => "taxable_addition" } ]
      item.mark_payroll_adjustments_overridden!
    end
  end

  # Person 2: the Bonus is a payroll field entry and the contribution is a
  # designated Roth catch-up; a non-taxable allowance rides along.
  let(:bonus_field) do
    PayrollFieldDefinition.create!(company: company, name: "Bonus", kind: "addition", tax_treatment: "taxable_addition",
      category: "other", amount_type: "fixed", default_amount: 1_500, active: true)
  end
  let(:allowance_field) do
    PayrollFieldDefinition.create!(company: company, name: "Car allowance", kind: "addition", tax_treatment: "non_taxable_addition",
      category: "other", amount_type: "fixed", default_amount: 500, active: true)
  end
  let(:blake) do
    owner!("Blake", date_of_birth: Date.new(1970, 3, 1)).tap do |employee|
      prior_pay!(employee)
      employee.employee_retirement_year_inputs.create!(company: company, tax_year: 2026, source_reference: "Synthetic plan statement",
        reason: "Deferrals made earlier this year", external_roth_deferrals: 31_500, prior_year_wage_status: "verified",
        prior_year_fica_wages: 250_000, prior_year_wage_source: "Synthetic prior-year W-2 Box 3")
      verify_synthetic_retirement_plan!(employee, period.pay_date, catch_up_enabled: true, traditional_rate: 0, roth_rate: 0,
        roth_contribution_type: "fixed", roth_amount: 1_500)
      employee.employee_payroll_fields.create!(payroll_field_definition: bonus_field, amount: 1_500, active: true)
      employee.employee_payroll_fields.create!(payroll_field_definition: allowance_field, amount: 500, active: true)
    end
  end
  let(:blake_original) { last_payday!(blake) }

  it "records both last paydays the way they were paid" do
    expect(avery_original).to have_attributes(gross_pay: 3_000.to_d, bonus: 0, retirement_payment: 500.to_d,
      withholding_tax: 216.15.to_d, net_pay: 2_054.35.to_d, employer_retirement_match: 120.to_d, additional_medicare_tax: 0)
    expect(avery_original.retirement_rule_snapshot.dig("requested", "traditional").to_d).to eq(1_000.to_d)

    expect(blake_original).to have_attributes(gross_pay: 3_500.to_d, bonus: 0, roth_retirement_payment: 1_000.to_d,
      withholding_tax: 430.38.to_d, net_pay: 2_301.87.to_d, employer_retirement_match: 140.to_d, additional_medicare_tax: 0)
    expect(blake_original.retirement_rule_snapshot.dig("requested", "roth").to_d).to eq(1_500.to_d)
  end

  it "lowers a saved Bonus adjustment to the capped 401(k) and keeps every total in step" do
    original = avery_original
    frozen = original.reload.attributes
    baseline = preview(avery, {})
    expect(baseline.dig(:meta, :pay_lines)).to eq([
      { key: "adjustment:0", label: "Bonus", kind: "taxable_addition", source: "payroll_adjustment", recorded: 1_000.0, corrected: 1_000.0,
        origin: "pay-period adjustment" }
    ])
    key = line_key(baseline, "Bonus")
    result = preview(avery, pay_lines: [ { key: key, amount: "500.00" } ])
    # The 401(k) was already cut to the $500 of room left, so it stays; the
    # match follows pay (4% of $2,500). Net pay goes down by the $500 less
    # $60 income tax, $31 Social Security and $7.25 Medicare.
    expect(result[:corrected]).to include(net_pay: 1_652.60, withholding_tax: 156.15, employer_retirement_match: 100.0,
      retirement_payment: 500.0, gross_pay: 2_500.0)
    expect(result[:deltas]).to include(net_pay: -401.75, retirement_payment: 0.0, gross_pay: -500.0, social_security_tax: -31.0,
      medicare_tax: -7.25, additional_medicare_tax: 0.0)
    expect(result.dig(:meta, :pay_lines).sole).to include(recorded: 1_000.0, corrected: 500.0)
    expect(result.dig(:meta, :income_tax_change)).to eq(-60.0)

    correction = issue(avery, { pay_lines: [ { key: key, amount: "500.00" } ] }, digest: result.dig(:meta, :review_digest))
    expect(correction).to have_attributes(net_pay: -401.75.to_d, retirement_payment: 0, withholding_tax: -60.to_d,
      employer_retirement_match: -20.to_d, gross_pay: -500.to_d)
    expect(correction.payroll_adjustments).to eq([ { "label" => "Bonus", "amount" => -500.0, "treatment" => "taxable_addition", "active" => true } ])
    expect(original.reload.attributes).to eq(frozen)

    expect_year_in_step(avery, gross: 2_500.to_d, retirement: 500.to_d)
    expect(w2_row(avery)[:box12].find { |row| row[:code] == "D" }[:amount].to_d).to eq(500.to_d)
    # The corrective paycheck takes money back, so no new deposit is made.
    expect(NonEmployeeCheck.where(pay_period_id: correction.pay_period_id)).to be_empty

    # The second correction starts from the corrected amount. It is paid by
    # paper check so it can be voided (direct-deposit reversal is refused).
    avery.update!(payment_delivery_method: "paper_check")
    again = preview(avery, {})
    expect(again.dig(:meta, :pay_lines).sole).to include(recorded: 500.0)
    expect(again[:recorded]).to include(net_pay: 1_652.60, withholding_tax: 156.15)
    expect(again.dig(:meta, :is_zero_change)).to be(true)
    second = issue(avery, { pay_lines: [ { key: key, amount: "600.00" } ] })
    expect(second.payroll_adjustments.sole["amount"]).to eq(100.0)
    expect(second.retirement_payment).to eq(0)
    expect(preview(avery, {}).dig(:meta, :pay_lines).sole).to include(recorded: 600.0)
    expect_year_in_step(avery, gross: 2_600.to_d, retirement: 500.to_d)

    # Voiding the second correction puts the recorded amount back to $500.
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
      pay_period: second.pay_period, actor: actor, reason: "Entered by mistake", acknowledge_later_runs: true)
    after_void = preview(avery, {})
    expect(after_void.dig(:meta, :pay_lines).sole).to include(recorded: 500.0)
    expect(after_void[:recorded]).to include(net_pay: 1_652.60)
    expect_year_in_step(avery, gross: 2_500.to_d, retirement: 500.to_d)
  end

  it "lowers a Bonus field entry beside a Roth catch-up and leaves the allowance alone" do
    original = blake_original
    blake.update!(payment_delivery_method: "paper_check")
    baseline = preview(blake, {})
    lines = baseline.dig(:meta, :pay_lines)
    expect(lines.map { |line| line.slice(:label, :kind, :source, :recorded) }).to contain_exactly(
      { label: "Bonus", kind: "taxable_addition", source: "payroll_field", recorded: 1_500.0 },
      { label: "Car allowance", kind: "non_taxable_addition", source: "payroll_field", recorded: 500.0 }
    )
    bonus_entry = original.payroll_item_field_entries.find_by!(label: "Bonus")
    expect(line_key(baseline, "Bonus")).to eq("field:#{bonus_entry.id}")

    result = preview(blake, pay_lines: [ { key: line_key(baseline, "Bonus"), amount: 1_000 } ])
    expect(result[:corrected]).to include(net_pay: 1_950.12, withholding_tax: 320.38, employer_retirement_match: 120.0,
      roth_retirement_payment: 1_000.0, gross_pay: 3_000.0)
    expect(result[:deltas]).to include(net_pay: -351.75, gross_pay: -500.0, withholding_tax: -110.0, roth_retirement_payment: 0.0, non_taxable_pay: 0.0)

    correction = issue(blake, { pay_lines: [ { key: line_key(baseline, "Bonus"), amount: 1_000 } ] }, digest: result.dig(:meta, :review_digest))
    expect(correction.net_pay).to eq(-351.75.to_d)
    expect(correction.payroll_item_field_entries.map { |row| [ row.label, row.amount ] }).to eq([ [ "Bonus", -500.to_d ] ])
    expect_year_in_step(blake, gross: 3_000.to_d, roth: 1_000.to_d)
    again = preview(blake, {})
    expect(again.dig(:meta, :pay_lines).find { |line| line[:label] == "Bonus" }).to include(recorded: 1_000.0)
    expect(again.dig(:meta, :pay_lines).find { |line| line[:label] == "Car allowance" }).to include(recorded: 500.0)
    expect(again.dig(:meta, :is_zero_change)).to be(true)

    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
      pay_period: correction.pay_period, actor: actor, reason: "Entered by mistake", acknowledge_later_runs: true)
    expect(preview(blake, {}).dig(:meta, :pay_lines).find { |line| line[:label] == "Bonus" }).to include(recorded: 1_500.0)
    expect_year_in_step(blake, gross: 3_500.to_d, roth: 1_000.to_d)
  end

  def income_tax_deposit!(amount)
    create(:non_employee_check, company: company, pay_period: period, payable_to: "Treasurer of Guam", amount: amount,
      check_type: "tax_deposit", auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
      payment_period_type: "pay_period", tax_month: nil, payment_date: period.pay_date)
  end

  it "gives the payroll's Guam income tax as three plain figures, counting every correction of that payroll" do
    both_last_paydays!
    on_record = avery_original.withholding_tax + blake_original.withholding_tax
    deposit = income_tax_deposit!(on_record)
    first = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "500.00" } ])
    avery_change = -first.dig(:meta, :income_tax_change).to_d
    expect(avery_change).to eq(60.to_d)
    expect(first[:meta]).to include(auto_income_tax_deposits: true, income_tax_checks_on_record: on_record.to_f,
      income_tax_after_correction: (on_record - avery_change).to_f, income_tax_deposit_difference: avery_change.to_f)
    expect(first[:meta].keys).not_to include(:income_tax_deposit_state, :income_tax_check_count)
    issue(avery, { pay_lines: [ { key: "adjustment:0", amount: "500.00" } ] })

    key = line_key(preview(blake, {}), "Bonus")
    second = preview(blake, pay_lines: [ { key: key, amount: "1000.00" } ])
    blake_change = -second.dig(:meta, :income_tax_change).to_d
    expect(blake_change).to eq(110.to_d)
    expect(second[:meta]).to include(income_tax_checks_on_record: on_record.to_f,
      income_tax_after_correction: (on_record - avery_change - blake_change).to_f, income_tax_deposit_difference: (avery_change + blake_change).to_f)
    expect(deposit.reload.amount).to eq(on_record)

    # After issuing, the figures are what the server counts with this
    # correction in, whether or not a check is printed.
    deposit.update_columns(printed_at: Time.current)
    issue(blake, { pay_lines: [ { key: key, amount: "1000.00" } ] })
    expect(IssueCorrectivePaycheckService.income_tax_deposit_figures(period)).to eq(auto_income_tax_deposits: true,
      income_tax_checks_on_record: on_record.to_f, income_tax_after_correction: (on_record - avery_change - blake_change).to_f,
      income_tax_deposit_difference: (avery_change + blake_change).to_f)
  end

  # The app's existing recognition of a payroll's Guam income tax checks
  # (PayrollLiabilityOldFitCheckLink.fit_checks): a tax deposit check made
  # out to the Treasurer of Guam that staff recorded by hand counts; a voided
  # one doesn't.
  it "counts a Guam income tax check staff recorded by hand, and not a voided one" do
    avery_original
    hand = ->(amount) { create(:non_employee_check, company: company, pay_period: period, payable_to: "Treasurer  of Guam", amount: amount,
      check_type: "tax_deposit", auto_generated_type: nil, payment_period_type: "pay_period", tax_month: nil, payment_date: period.pay_date) }
    hand.(250)
    hand.(100).update_columns(voided: true)
    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "500.00" } ])
    after = avery_original.withholding_tax - 60
    expect(result[:meta]).to include(income_tax_checks_on_record: 250.0, income_tax_after_correction: after.to_f,
      income_tax_deposit_difference: (250 - after).to_f, income_tax_new_check: nil)
  end

  # A check linked to taxes counts what it pays of each payroll: one $700
  # check paying $400 of payroll A's income tax and $300 of payroll B's.
  # A voided check never counts, linked or not.
  it "counts a tax check's links to each payroll's income tax, not its whole amount ($700: $400 to A, $300 to B)" do
    taxed = lambda do |pay_period, first_name, tax|
      employee = owner!(first_name)
      item = pay_period.payroll_items.build(employee: employee, company: company, employment_type: "salary", pay_rate: employee.pay_rate)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      item.update_columns(withholding_tax: tax, additional_withholding: 0)
      record_committed!(item)
      PayrollLiabilityEntry.joins(:payroll_liability_posting).find_by!(payroll_item_id: item.id,
        category: PayrollLiabilityOldFitCheckLink::CATEGORY, payroll_liability_postings: { pay_period_id: pay_period.id })
    end
    a_entry = taxed.(period, "Alex", 400)
    b_entry = taxed.(prior_period, "Bailey", 300)
    tax_check = ->(amount) { create(:non_employee_check, company: company, pay_period: period, payable_to: "Treasurer of Guam", amount: amount,
      check_type: "tax_deposit", auto_generated_type: nil, payment_period_type: "pay_period", tax_month: nil, payment_date: period.pay_date) }
    voided = tax_check.(50)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: voided, entry_ids: [ a_entry.id ])
    voided.update_columns(voided: true)
    shared = tax_check.(700)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: shared, entry_ids: [ a_entry.id, b_entry.id ],
      exact_amounts: { a_entry.id => 400.to_d, b_entry.id => 300.to_d })

    expect(IssueCorrectivePaycheckService.income_tax_deposit_figures(period, change: -100)).to eq(auto_income_tax_deposits: true,
      income_tax_checks_on_record: 400.0, income_tax_after_correction: 300.0, income_tax_deposit_difference: 100.0)
    expect(IssueCorrectivePaycheckService.income_tax_deposit_figures(prior_period)).to eq(auto_income_tax_deposits: true,
      income_tax_checks_on_record: 300.0, income_tax_after_correction: 300.0, income_tax_deposit_difference: 0.0)
  end

  # A payment that covers income tax and something else is saved as another
  # kind of payment; its income tax part still counts, and only that part.
  it "counts the income tax part of a payment that also covers something else ($400 of $700)" do
    avery_original.update_columns(withholding_tax: 400, additional_withholding: 0)
    posting = PayrollLiabilityPosting.find_by!(pay_period_id: period.id)
    tax = PayrollLiabilityEntry.find_by!(payroll_liability_posting: posting, payroll_item_id: avery_original.id,
      category: PayrollLiabilityOldFitCheckLink::CATEGORY)
    other = PayrollLiabilityEntry.where(payroll_liability_posting: posting).where.not(category: tax.category).first!
    payment = create(:non_employee_check, company: company, pay_period: period, payable_to: "Treasurer of Guam", amount: 700,
      check_type: "other", auto_generated_type: nil, payment_period_type: "pay_period", tax_month: nil, payment_date: period.pay_date)
    { tax => 400, other => 300 }.each do |entry, amount|
      PayrollLiabilityCheckAllocation.create!(company: company, non_employee_check: payment, payroll_liability_entry: entry, amount: amount)
    end

    expect(IssueCorrectivePaycheckService.income_tax_deposit_figures(period)).to include(income_tax_checks_on_record: 400.0,
      income_tax_after_correction: 400.0, income_tax_deposit_difference: 0.0)
    payment.update_columns(voided: true)
    expect(IssueCorrectivePaycheckService.income_tax_deposit_figures(period)).to include(income_tax_checks_on_record: nil)
  end

  # $100 more on record than withheld; a raise that makes its own tax check
  # counts that check before issuing, so the preview and the result agree.
  it "counts the tax check a raise will make, so the preview and the result agree" do
    avery_original
    income_tax_deposit!(avery_original.withholding_tax + 100)
    lines = { pay_lines: [ { key: "adjustment:0", amount: "1100.00" } ] }
    reviewed = preview(avery, lines)
    change = reviewed.dig(:meta, :income_tax_change).to_d
    expect(change).to be_positive
    on_record = avery_original.withholding_tax + 100 + change
    expect(reviewed[:meta]).to include(income_tax_new_check: change.to_f, income_tax_checks_on_record: on_record.to_f,
      income_tax_after_correction: (avery_original.withholding_tax + change).to_f, income_tax_deposit_difference: 100.0)
    issued = issue(avery, lines, digest: reviewed.dig(:meta, :review_digest))
    expect(NonEmployeeCheck.where(pay_period_id: issued.pay_period_id).sum(:amount)).to eq(change)
    expect(IssueCorrectivePaycheckService.income_tax_deposit_figures(period))
      .to eq(reviewed[:meta].slice(:auto_income_tax_deposits, :income_tax_checks_on_record, :income_tax_after_correction, :income_tax_deposit_difference))
  end

  it "counts a correction's own deposit when it raised the income tax" do
    both_last_paydays!
    on_record = avery_original.withholding_tax + blake_original.withholding_tax
    income_tax_deposit!(on_record)
    raised = issue(avery, { pay_lines: [ { key: "adjustment:0", amount: "1500.00" } ] })
    expect(raised.withholding_tax).to be_positive
    own = NonEmployeeCheck.where(pay_period_id: raised.pay_period_id, auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit])
    expect(own.sum(:amount)).to eq(raised.total_income_tax_withheld)

    key = line_key(preview(blake, {}), "Bonus")
    result = preview(blake, pay_lines: [ { key: key, amount: "1000.00" } ])
    change = -result.dig(:meta, :income_tax_change).to_d
    total_on_record = on_record + own.sum(:amount)
    expect(result[:meta]).to include(income_tax_checks_on_record: total_on_record.to_f,
      income_tax_after_correction: (total_on_record - change).to_f, income_tax_deposit_difference: change.to_f)
  end

  # The original payroll had no tax check, but a correction made its own:
  # the figures still show, so staff compare before changing anything.
  it "shows the figures when only a correction's own tax check exists" do
    avery_original
    raised = issue(avery, { pay_lines: [ { key: "adjustment:0", amount: "1500.00" } ] })
    own = NonEmployeeCheck.where(pay_period_id: raised.pay_period_id, auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit])
    expect(own.sum(:amount)).to be_positive
    expect(NonEmployeeCheck.where(pay_period_id: period.id)).to be_empty

    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "500.00" } ])
    change = -result.dig(:meta, :income_tax_change).to_d
    expect(change).to be_positive
    after = avery_original.withholding_tax + raised.withholding_tax - change
    expect(result[:meta]).to include(income_tax_checks_on_record: own.sum(:amount).to_f,
      income_tax_after_correction: after.to_f, income_tax_deposit_difference: (own.sum(:amount) - after).to_f)
  end

  it "gives no figures when no tax check exists, and gives them when one exists even with automatic tax checks off" do
    avery_original
    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "500.00" } ])
    expect(result[:meta]).to include(auto_income_tax_deposits: true, income_tax_checks_on_record: nil,
      income_tax_after_correction: nil, income_tax_deposit_difference: nil)

    income_tax_deposit!(avery_original.withholding_tax)
    company.update!(auto_create_fit_check: false)
    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "500.00" } ])
    change = -result.dig(:meta, :income_tax_change).to_d
    expect(result[:meta]).to include(auto_income_tax_deposits: false, income_tax_checks_on_record: avery_original.withholding_tax.to_f,
      income_tax_after_correction: (avery_original.withholding_tax - change).to_f, income_tax_deposit_difference: change.to_f)
  end

  it "leaves a person whose lines are not changed alone" do
    avery_original
    before = [ avery.ytd_totals_for(2026).reload.attributes, company.payroll_liability_entries.count ]
    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "1000.00" } ])
    expect(result.dig(:meta, :is_zero_change)).to be(true)
    expect { issue(avery, { pay_lines: [ { key: "adjustment:0", amount: "1000.00" } ] }) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidStateError, /already recorded/)
    expect([ avery.ytd_totals_for(2026).reload.attributes, company.payroll_liability_entries.count ]).to eq(before)
  end

  [
    [ [ { key: "adjustment:7", amount: "1" } ], /isn't on this paycheck/ ],
    [ [ { key: "field:0", amount: "1" } ], /isn't on this paycheck/ ],
    [ [ { key: "adjustment:0", amount: "1" }, { key: "adjustment:0", amount: "2" } ], /more than once/ ],
    [ [ { key: "adjustment:0", amount: "-1" } ], /can't be less than zero/ ],
    [ [ { key: "adjustment:0", amount: "Infinity" } ], /number of dollars and cents/ ],
    [ [ { key: "adjustment:0", amount: "1.005" } ], /number of dollars and cents/ ],
    [ [ { key: "adjustment:0", amount: "" } ], /number of dollars and cents/ ],
    [ [ { key: "adjustment:0" } ], /number of dollars and cents/ ],
    [ [ { key: "adjustment:0", amount: "1", label: "Renamed" } ], /only the amount/i ],
    [ [ { key: "adjustment:0", amount: "1", treatment: "non_taxable_addition" } ], /only the amount/i ],
    [ { "adjustment:0" => "1" }, /list of pay lines/ ],
    [ nil, /list of pay lines/ ]
  ].each do |lines, message|
    it "refuses #{lines.inspect} with a plain message" do
      avery_original
      expect { preview(avery, pay_lines: lines) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect { issue(avery, { pay_lines: lines }) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect(period.supplemental_pay_periods).to be_empty
    end
  end

  it "refuses a whole new adjustment list instead of dropping it" do
    avery_original
    lines = [ { "label" => "Bonus", "amount" => 1, "treatment" => "taxable_addition" } ]
    expect { preview(avery, payroll_adjustments: lines) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /change the amount on the saved line/i)
  end

  it "refuses lines that are not extra pay: deductions, employer, retirement and inactive lines" do
    employer = PayrollFieldDefinition.create!(company: company, name: "Employer gift", kind: "employer_contribution",
      tax_treatment: "employer_contribution", category: "other", amount_type: "fixed", default_amount: 15, active: true)
    avery.employee_payroll_fields.create!(payroll_field_definition: employer, amount: 15, active: true)
    original = last_payday!(avery) do |item|
      item.payroll_adjustments = [
        { "label" => "Bonus", "amount" => 50, "treatment" => "taxable_addition" },
        { "label" => "Uniform", "amount" => 20, "treatment" => "post_tax_deduction" },
        { "label" => "Old bonus", "amount" => 30, "treatment" => "taxable_addition", "active" => false }
      ]
      item.mark_payroll_adjustments_overridden!
    end
    expect(original.payroll_item_field_entries.map(&:label)).to include("Employer gift")
    expect(original.retirement_payment).to be_positive
    lines = preview(avery, {}).dig(:meta, :pay_lines)
    expect(lines.map { |line| line[:key] }).to eq([ "adjustment:0" ])
    [ "adjustment:1", "adjustment:2", "field:#{original.payroll_item_field_entries.find_by!(label: 'Employer gift').id}" ].each do |key|
      expect { preview(avery, pay_lines: [ { key: key, amount: "1" } ]) }
        .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /isn't on this paycheck/)
    end
  end

  it "refuses two saved lines that can't be told apart" do
    avery_original.update_columns(payroll_adjustments: [
      { "label" => "Bonus", "amount" => 50, "treatment" => "taxable_addition" },
      { "label" => "Bonus", "amount" => 60, "treatment" => "taxable_addition" }
    ])
    expect { preview(avery, pay_lines: [ { key: "adjustment:0", amount: "10" } ]) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /two lines called Bonus/)
  end

  it "keeps working for a correction saved before pay lines existed" do
    original = avery_original
    old = issue(avery, { bonus: 100 })
    expect(old.calculation_context_snapshot.dig("corrective_paycheck", "input_adjustments").keys).to eq([ "bonus" ])
    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "500.00" } ])
    expect(result.dig(:meta, :pay_lines).sole).to include(recorded: 1_000.0, corrected: 500.0)
    expect(result[:recorded]).to include(bonus: 100.0)
    expect(result[:corrected]).to include(bonus: 100.0, gross_pay: 2_600.0)
    expect(original.reload.payroll_adjustments.sole["amount"]).to eq(1_000)
    issue(avery, { pay_lines: [ { key: "adjustment:0", amount: "500.00" } ] })
    expect(total(avery, :gross_pay)).to eq(prior_gross(avery) + 2_600.to_d)
  end

  # Year-to-date rows, the W-2GU report and posted liabilities all agree with
  # the original paycheck plus its active corrections.
  it "removes a saved Bonus adjustment by setting it to $0" do
    avery_original
    result = preview(avery, pay_lines: [ { key: "adjustment:0", amount: "0" } ])
    expect(result.dig(:meta, :pay_lines).sole).to include(recorded: 1_000.0, corrected: 0.0)
    expect(result[:deltas]).to include(gross_pay: -1_000.0)
    correction = issue(avery, { pay_lines: [ { key: "adjustment:0", amount: "0" } ] })
    expect(correction.payroll_adjustments).to eq([ { "label" => "Bonus", "amount" => -1_000.0, "treatment" => "taxable_addition", "active" => true } ])
    expect(preview(avery, {}).dig(:meta, :pay_lines).sole).to include(recorded: 0.0, corrected: 0.0)
    expect_year_in_step(avery, gross: 2_000.to_d, retirement: 500.to_d)
  end

  it "removes a saved Bonus field by setting it to $0" do
    blake_original
    key = line_key(preview(blake, {}), "Bonus")
    issue(blake, { pay_lines: [ { key: key, amount: "0.00" } ] })
    expect(preview(blake, {}).dig(:meta, :pay_lines).find { |line| line[:label] == "Bonus" }).to include(recorded: 0.0, corrected: 0.0)
    expect(total(blake, :gross_pay)).to eq(prior_gross(blake) + 2_000.to_d)
    expect(blake.ytd_totals_for(2026).reload).to have_attributes(gross_pay: total(blake, :gross_pay), roth_retirement: 1_000.to_d,
      withholding_tax: total(blake, :withholding_tax), medicare_tax: total(blake, :medicare_tax))
  end

  let(:split_quarters) { "The app can't split this between quarters yet. Nothing was changed. Contact support before correcting this pay." }

  # Form 941 reports each quarter's wages, taxes and Additional Medicare
  # wages; a refused correction leaves every quarter as it was.
  def form_941_quarters
    (1..4).map do |quarter|
      report = Form941GuAggregator.new(company, 2026, quarter).generate
      report.merge(meta: report[:meta].except(:generated_at))
    end
  end

  def over_limit(name)
    "#{name}'s pay this year is over the Social Security limit ($184,500), so this change would move wages between quarters. #{split_quarters}"
  end

  # A salaried person paid once on the last payday with a Bonus adjustment.
  def bonus_payday!(name, bonus, pay_period: period, pay_rate: 26_000)
    person = create(:employee, company: company, first_name: name, last_name: "Example", employment_type: "salary", pay_rate: pay_rate,
      pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check")
    item = pay_period.payroll_items.build(employee: person, company: company, employment_type: "salary", pay_rate: pay_rate,
      payment_delivery_method: "paper_check")
    item.payroll_adjustments = [ { "label" => "Bonus", "amount" => bonus, "treatment" => "taxable_addition" } ]
    item.mark_payroll_adjustments_overridden!
    yield item if block_given?
    PayrollCalculator.for(person, item).calculate
    item.save!
    record_committed!(item)
    person
  end

  it "raises pay across $200,000 of Medicare wages, but refuses a pay cut for someone over the Social Security limit" do
    gray = create(:employee, company: company, first_name: "Gray", last_name: "Example", employment_type: "salary", pay_rate: 2_600,
      pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check")
    prior = prior_period.payroll_items.build(employee: gray, company: company, employment_type: "salary", pay_rate: 2_600, bonus: 199_700)
    PayrollCalculator.for(gray, prior).calculate
    prior.save!
    record_committed!(prior)
    original = last_payday!(gray) do |item|
      item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 50, "treatment" => "taxable_addition" } ]
      item.mark_payroll_adjustments_overridden!
    end
    expect(total(gray, :medicare_taxable_wages)).to eq(199_950.to_d)
    expect(original.additional_medicare_tax).to eq(0)

    up = issue(gray, { pay_lines: [ { key: "adjustment:0", amount: "500.00" } ] })
    expect(up.additional_medicare_tax).to eq(3.60.to_d)
    expect(total(gray, :additional_medicare_tax)).to eq(3.60.to_d)

    before = [ form_941_quarters, total(gray, :medicare_taxable_wages), PayPeriod.where(corrects_pay_period_id: period.id).count ]
    message = over_limit("Gray Example")
    expect { preview(gray, pay_lines: [ { key: "adjustment:0", amount: "0" } ]) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
    expect { issue(gray, { pay_lines: [ { key: "adjustment:0", amount: "0" } ] }) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
    expect([ form_941_quarters, total(gray, :medicare_taxable_wages), PayPeriod.where(corrects_pay_period_id: period.id).count ]).to eq(before)
    expect(total(gray, :additional_medicare_tax)).to eq(3.60.to_d)
  end

  it "refuses a pay cut that would take someone back under the Social Security limit, and allows one just under it" do
    over = bonus_payday!("Sasha", 183_600)
    expect(total(over, :medicare_taxable_wages)).to eq(184_600.to_d)
    expect { preview(over, pay_lines: [ { key: "adjustment:0", amount: "183000.00" } ]) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, over_limit("Sasha Example"))

    under = bonus_payday!("Toby", 183_000)
    expect(total(under, :medicare_taxable_wages)).to eq(184_000.to_d)
    expect(preview(under, pay_lines: [ { key: "adjustment:0", amount: "182000.00" } ])[:deltas]).to include(gross_pay: -1_000.0)
    # The limit comes from the year's tax settings.
    AnnualTaxConfig.for_year(2026).update_columns(ss_wage_base: 190_000)
    expect(preview(over, pay_lines: [ { key: "adjustment:0", amount: "183000.00" } ])[:deltas]).to include(gross_pay: -600.0)
  end

  it "refuses a pay date before the original payday in the preview, as the issue does" do
    avery_original
    lines = { pay_lines: [ { key: "adjustment:0", amount: "1500.00" } ] }
    expect { IssueCorrectivePaycheckService.preview(original_pay_period: period, employee: avery, corrected_inputs: lines, pay_date: Date.new(2026, 12, 20)) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, "pay_date must be on or after the original period's pay_date (2026-12-24)")
    expect {
      IssueCorrectivePaycheckService.issue!(original_pay_period: period, employee: avery, corrected_inputs: lines, pay_date: Date.new(2026, 12, 20),
        reason: "Bonus amount", actor: actor)
    }.to raise_error(ArgumentError, /on or after the original period's pay_date/)
  end

  describe "a pay cut dated in a later quarter" do
    let(:september) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 9, 6), end_date: Date.new(2026, 9, 19),
        pay_date: Date.new(2026, 9, 25))
    end
    let(:quinn) do
      create(:employee, company: company, first_name: "Quinn", last_name: "Example", employment_type: "salary", pay_rate: 2_600,
        pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check")
    end
    let!(:quinn_original) do
      item = september.payroll_items.build(employee: quinn, company: company, employment_type: "salary", pay_rate: 2_600,
        payment_delivery_method: "paper_check")
      item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 500, "treatment" => "taxable_addition" } ]
      item.mark_payroll_adjustments_overridden!
      PayrollCalculator.for(quinn, item).calculate
      item.save!
      record_committed!(item)
    end

    def quinn_preview(amount, pay_date)
      IssueCorrectivePaycheckService.preview(original_pay_period: september, employee: quinn,
        corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: amount } ] }, pay_date: pay_date)
    end

    def quinn_issue(amount, pay_date)
      IssueCorrectivePaycheckService.issue!(original_pay_period: september, employee: quinn,
        corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: amount } ] }, pay_date: pay_date, reason: "Bonus was too high", actor: actor)
    end

    it "refuses a pay cut dated in another quarter, in the preview and on issue, and gives a date that works" do
      expected = "This correction lowers taxable wages, so its pay date must be in the same quarter as the paycheck it corrects " \
        "(Jul 1, 2026 to Sep 30, 2026), because Form 941 counts wages by the date they're paid. Use a pay date from Sep 25, 2026 to Sep 30, 2026."
      expect { quinn_preview("0", Date.new(2026, 10, 2)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError, expected) { |error|
        expect(error.details).to eq(code: "pay_date_outside_quarter", suggested_pay_date: "2026-09-30", form_941_amendment: nil)
      }
      expect { quinn_issue("0", Date.new(2026, 10, 2)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError, expected)
      expect(PayPeriod.where(corrects_pay_period_id: september.id)).to be_empty

      # In the quarter it works; a raise keeps the usual rule.
      expect(quinn_preview("0", Date.new(2026, 9, 30))[:deltas]).to include(gross_pay: -500.0)
      expect(quinn_preview("600.00", Date.new(2026, 10, 2))[:deltas]).to include(gross_pay: 100.0)
      expect(quinn_preview("600.00", Date.new(2026, 10, 2)).dig(:meta, :form_941_amendment)).to be_nil
    end

    it "says the quarter's 941 must be amended when the app shows it as filed, and links to the 941-X page" do
      PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3,
        status: "accepted", submitted_at: Time.current, confirmation_number: "MEF-Q3", source_fingerprint: "a" * 64)
      amendment = { quarter: "Q3 2026", path: "/app/form-941x?company_id=#{company.id}" }
      expect { quinn_preview("0", Date.new(2026, 10, 2)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError,
        /The app shows the Q3 2026 Form 941 as filed, so it must be amended with a Form 941-X too\.\z/) { |error|
        expect(error.details).to include(form_941_amendment: amendment)
      }
      expect(quinn_preview("0", Date.new(2026, 9, 30)).dig(:meta, :form_941_amendment)).to eq(amendment)
      expect(quinn_preview("600.00", Date.new(2026, 10, 2)).dig(:meta, :form_941_amendment)).to be_nil
    end

    # A raise dated in the next quarter put wages there; lowering the pay now
    # would need the cut split between the two quarters.
    it "refuses a pay cut when an earlier correction to the paycheck is dated in another quarter ($100, +$200, then $150)" do
      march = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 3, 15), end_date: Date.new(2026, 3, 28),
        pay_date: Date.new(2026, 3, 31))
      riley = create(:employee, company: company, first_name: "Riley", last_name: "Example", employment_type: "salary", pay_rate: 26_000,
        pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check")
      item = march.payroll_items.build(employee: riley, company: company, employment_type: "salary", pay_rate: 26_000,
        payment_delivery_method: "paper_check")
      item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 100, "treatment" => "taxable_addition" } ]
      item.mark_payroll_adjustments_overridden!
      PayrollCalculator.for(riley, item).calculate
      item.save!
      record_committed!(item)
      bonus = ->(amount) { { pay_lines: [ { key: "adjustment:0", amount: amount } ] } }
      riley_preview = ->(amount, date) { IssueCorrectivePaycheckService.preview(original_pay_period: march, employee: riley, corrected_inputs: bonus.(amount), pay_date: date) }
      riley_issue = lambda do |amount, date|
        IssueCorrectivePaycheckService.issue!(original_pay_period: march, employee: riley, corrected_inputs: bonus.(amount), pay_date: date,
          reason: "Bonus amount", actor: actor).last
      end

      # A raise keeps today's rule: it may be dated in the next quarter.
      raised = riley_issue.("300.00", Date.new(2026, 4, 3))
      expect(raised.gross_pay).to eq(200.to_d)

      before = [ form_941_quarters, PayPeriod.where(corrects_pay_period_id: march.id).count ]
      message = "This correction lowers taxable wages, but an earlier correction to this paycheck is dated Apr 3, 2026, in another quarter. #{split_quarters}"
      expect { riley_preview.("150.00", Date.new(2026, 3, 31)) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect { riley_issue.("150.00", Date.new(2026, 3, 31)) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect { riley_issue.("150.00", Date.new(2026, 4, 6)) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect([ form_941_quarters, PayPeriod.where(corrects_pay_period_id: march.id).count ]).to eq(before)

      # Raising it again is still allowed.
      expect(riley_preview.("350.00", Date.new(2026, 4, 6))[:deltas]).to include(gross_pay: 50.0)
    end

    it "refuses a pay cut for someone whose year is over the Social Security limit ($190,000 in Q2 plus $20,000 in Q3, then Q2 down $1,000)" do
      june = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20),
        pay_date: Date.new(2026, 6, 26))
      morgan = create(:employee, company: company, first_name: "Morgan", last_name: "Example", employment_type: "salary", pay_rate: 26_000,
        pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check")
      { june => 189_000, september => 19_000 }.each do |pay_period, amount|
        item = pay_period.payroll_items.build(employee: morgan, company: company, employment_type: "salary", pay_rate: 26_000,
          payment_delivery_method: "paper_check")
        item.payroll_adjustments = [ { "label" => "Bonus", "amount" => amount, "treatment" => "taxable_addition" } ]
        item.mark_payroll_adjustments_overridden!
        PayrollCalculator.for(morgan, item).calculate
        item.save!
        record_committed!(item)
      end
      expect(june.payroll_items.find_by!(employee: morgan).gross_pay).to eq(190_000.to_d)
      expect(september.payroll_items.find_by!(employee: morgan).gross_pay).to eq(20_000.to_d)

      before = [ form_941_quarters, PayPeriod.where(corrects_pay_period_id: june.id).count ]
      message = over_limit("Morgan Example")
      lower = { pay_lines: [ { key: "adjustment:0", amount: "188000.00" } ] }
      expect { IssueCorrectivePaycheckService.preview(original_pay_period: june, employee: morgan, corrected_inputs: lower, pay_date: Date.new(2026, 6, 30)) }
        .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect { IssueCorrectivePaycheckService.issue!(original_pay_period: june, employee: morgan, corrected_inputs: lower, pay_date: Date.new(2026, 6, 30),
        reason: "Bonus was too high", actor: actor) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect([ form_941_quarters, PayPeriod.where(corrects_pay_period_id: june.id).count ]).to eq(before)
      # Q3 carries the year's Additional Medicare wages.
      expect(before.first[2].dig(:lines, :line5d_add_medicare_wages)).to eq(10_000.0)
    end
  end

  # Over the wage base, the year's Social Security wages follow its running
  # total, so a cut in one quarter would move capped wages into another.
  it "refuses cuts for someone over the Social Security limit ($185,000 in Q1, $3,000 in Q2, cut $5,000 in Q1, then $1,000 in Q2)" do
    march = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 3, 15), end_date: Date.new(2026, 3, 28),
      pay_date: Date.new(2026, 3, 31))
    june = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20),
      pay_date: Date.new(2026, 6, 26))
    casey = bonus_payday!("Casey", 184_000, pay_period: march)
    item = june.payroll_items.build(employee: casey, company: company, employment_type: "salary", pay_rate: 26_000, payment_delivery_method: "paper_check")
    item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 2_000, "treatment" => "taxable_addition" } ]
    item.mark_payroll_adjustments_overridden!
    PayrollCalculator.for(casey, item).calculate
    item.save!
    record_committed!(item)
    expect([ march, june ].map { |pay_period| pay_period.payroll_items.find_by!(employee: casey).gross_pay }).to eq([ 185_000, 3_000 ])

    before = [ form_941_quarters, PayPeriod.where(corrects_pay_period_id: [ march.id, june.id ]).count ]
    [ [ march, "179000.00", Date.new(2026, 3, 31) ], [ june, "1000.00", Date.new(2026, 6, 30) ] ].each do |pay_period, amount, date|
      lower = { pay_lines: [ { key: "adjustment:0", amount: amount } ] }
      expect { IssueCorrectivePaycheckService.preview(original_pay_period: pay_period, employee: casey, corrected_inputs: lower, pay_date: date) }
        .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, over_limit("Casey Example"))
      expect { IssueCorrectivePaycheckService.issue!(original_pay_period: pay_period, employee: casey, corrected_inputs: lower, pay_date: date,
        reason: "Bonus was too high", actor: actor) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, over_limit("Casey Example"))
    end
    expect([ form_941_quarters, PayPeriod.where(corrects_pay_period_id: [ march.id, june.id ]).count ]).to eq(before)
  end

  # Form 941 counts a paycheck by its check date when one is saved, so a cut
  # is dated in that quarter, on or after both the check date and the
  # payroll's pay date.
  it "dates a pay cut by the paycheck's check date (Mar 31 payroll, check dated Apr 2, $3,000, cut $500)" do
    march = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 3, 15), end_date: Date.new(2026, 3, 28),
      pay_date: Date.new(2026, 3, 31))
    jordan = bonus_payday!("Jordan", 2_000, pay_period: march) { |item| item.check_date = Date.new(2026, 4, 2) }
    expect(march.payroll_items.find_by!(employee: jordan)).to have_attributes(gross_pay: 3_000.to_d, check_date: Date.new(2026, 4, 2))
    lower = { pay_lines: [ { key: "adjustment:0", amount: "1500.00" } ] }
    cut_preview = ->(date) { IssueCorrectivePaycheckService.preview(original_pay_period: march, employee: jordan, corrected_inputs: lower, pay_date: date) }
    cut_issue = lambda do |date|
      IssueCorrectivePaycheckService.issue!(original_pay_period: march, employee: jordan, corrected_inputs: lower, pay_date: date,
        reason: "Bonus was too high", actor: actor).last
    end

    before = form_941_quarters
    expected = "This correction lowers taxable wages, so its pay date must be in the same quarter as the paycheck it corrects " \
      "(Apr 1, 2026 to Jun 30, 2026), because Form 941 counts wages by the date they're paid. Use a pay date from Apr 2, 2026 to Jun 30, 2026."
    expect { cut_preview.(Date.new(2026, 3, 31)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError, expected) { |error|
      expect(error.details).to eq(code: "pay_date_outside_quarter", suggested_pay_date: "2026-06-30", form_941_amendment: nil)
    }
    expect { cut_issue.(Date.new(2026, 3, 31)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError, expected)
    expect { cut_preview.(Date.new(2026, 4, 1)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError, expected)
    expect(form_941_quarters).to eq(before)
    expect(before[1].dig(:lines, :line5c_medicare_wages)).to eq(3_000.0)

    expect(cut_issue.(Date.new(2026, 4, 2)).gross_pay).to eq(-500.to_d)
    after = form_941_quarters
    expect(after.first).to eq(before.first)
    expect(after[1].dig(:lines, :line5c_medicare_wages)).to eq(2_500.0)

    # The 941-X notice names the quarter the paycheck was paid in.
    PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 2,
      status: "accepted", submitted_at: Time.current, confirmation_number: "MEF-Q2", source_fingerprint: "b" * 64)
    expect { IssueCorrectivePaycheckService.preview(original_pay_period: march, employee: jordan, corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "1000.00" } ] },
      pay_date: Date.new(2026, 3, 31)) }.to raise_error(IssueCorrectivePaycheckService::PayDateQuarterError, /The app shows the Q2 2026 Form 941 as filed/)
  end

  # Whatever the cause, a cut can't leave a 941 wage figure below zero for
  # the person in the quarter it's paid in. Here an earlier cut (made before
  # this check) left the Q2 paycheck's capped Social Security wages at $0.
  it "refuses a cut that would leave a person's 941 wages below zero in its quarter, and allows an ordinary one" do
    march = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 3, 15), end_date: Date.new(2026, 3, 28),
      pay_date: Date.new(2026, 3, 31))
    june = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20),
      pay_date: Date.new(2026, 6, 26))
    drew = bonus_payday!("Drew", 184_000, pay_period: march)
    item = june.payroll_items.build(employee: drew, company: company, employment_type: "salary", pay_rate: 26_000, payment_delivery_method: "paper_check")
    item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 2_000, "treatment" => "taxable_addition" } ]
    item.mark_payroll_adjustments_overridden!
    PayrollCalculator.for(drew, item).calculate
    item.save!
    record_committed!(item)
    cut = ->(amount) { { pay_lines: [ { key: "adjustment:0", amount: amount } ] } }

    # The old $5,000 Q1 cut, on record from before the quarter checks.
    allow_any_instance_of(IssueCorrectivePaycheckService).to receive(:validate_pay_cut_quarter!)
    IssueCorrectivePaycheckService.issue!(original_pay_period: march, employee: drew, corrected_inputs: cut.("179000.00"),
      pay_date: Date.new(2026, 3, 31), reason: "Bonus was too high", actor: actor)
    allow_any_instance_of(IssueCorrectivePaycheckService).to receive(:validate_pay_cut_quarter!).and_call_original
    before = [ form_941_quarters, PayPeriod.where(corrects_pay_period_id: june.id).count ]
    expect(before.first[1].dig(:lines, :line5a_ss_wages)).to eq(0.0)

    message = "This correction would bring Drew Example's Social Security wages on the Q2 2026 Form 941 below zero. #{split_quarters}"
    expect { IssueCorrectivePaycheckService.preview(original_pay_period: june, employee: drew, corrected_inputs: cut.("1000.00"), pay_date: Date.new(2026, 6, 30)) }
      .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
    expect { IssueCorrectivePaycheckService.issue!(original_pay_period: june, employee: drew, corrected_inputs: cut.("1000.00"),
      pay_date: Date.new(2026, 6, 30), reason: "Bonus was too high", actor: actor) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
    expect([ form_941_quarters, PayPeriod.where(corrects_pay_period_id: june.id).count ]).to eq(before)

    ordinary = IssueCorrectivePaycheckService.preview(original_pay_period: march, employee: drew, corrected_inputs: cut.("178000.00"),
      pay_date: Date.new(2026, 3, 31))
    expect(ordinary[:deltas]).to include(gross_pay: -1_000.0)
  end

  # The form's own count decides, so imported history counts too.
  context "when Form 941 also counts imported history" do
    let(:june) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20),
        pay_date: Date.new(2026, 6, 26))
    end

    def correct_bonus(employee, amount, how = :preview, **rest)
      IssueCorrectivePaycheckService.public_send(how, original_pay_period: june, employee: employee,
        corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: amount } ] }, pay_date: Date.new(2026, 6, 30), **rest)
    end

    # The preview and issuing it always give the same answer.
    def expect_refused_twice(employee, amount, message)
      expect { correct_bonus(employee, amount) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect { correct_bonus(employee, amount, :issue!, reason: "Bonus was too high", actor: actor) }
        .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, message)
      expect(june.supplemental_pay_periods).to be_empty
    end

    it "refuses plainly for a year the form has no Social Security limit for" do
      sam = bonus_payday!("Sam", 2_000, pay_period: june)
      allow_any_instance_of(Form941GuAggregator).to receive(:ss_wage_base).and_raise(Form941GuAggregator::MissingWageBase)
      expect_refused_twice(sam, "1500.00", "The app can't check this change against the Q2 2026 Form 941, because it doesn't have 2026's " \
        "Social Security limit. Nothing was changed. Contact support before correcting this pay.")
    end

    it "refuses a $500 cut when an imported adjustment of -$2,800 leaves $200 in the quarter, and allows a $200 one" do
      riley = bonus_payday!("Riley", 2_000, pay_period: june)
      history = create_historical_filing_source(company: company, employee: riley, pay_date: Date.new(2026, 4, 10), gross_pay: 5_000,
        federal_income_tax: 0, social_security_tax: 0, medicare_tax: 0, employer_social_security_tax: 0, employer_medicare_tax: 0)
      HistoricalPaycheckAdjustment.create!(company: company, historical_paycheck: history.fetch(:paycheck), created_by: actor, kind: "correction",
        effective_pay_date: Date.new(2026, 4, 10), filing_year: 2026, filing_quarter: 2, reason: "Spec adjustment",
        idempotency_key: "riley-adjustment", gross_pay: -7_800, adjusted_gross: -7_800, net_pay: -7_800, total_payroll_cost: -7_800)
      bridge = history.fetch(:bridge)
      # The form can't be made while the import is changed or unfinished, so a
      # cut can't be checked against it either.
      unready = "The app can't check this change against the Q2 2026 Form 941, because the imported payroll history isn't finished or has " \
        "changed since it was applied. Nothing was changed. Contact support before correcting this pay."
      expect_refused_twice(riley, "1500.00", unready)
      bridge.update_columns(status: "reversed")
      expect_refused_twice(riley, "1500.00", unready)
      bridge.update_columns(status: "applied")
      bridge.update_columns(preview_summary: bridge.preview_summary.merge(
        "adjustment_digest" => HistoricalPayroll::Ledger.new(batch: history.fetch(:batch)).adjustment_digest))
      before = form_941_quarters
      expect(before[1].dig(:lines, :line5c_medicare_wages)).to eq(200.0)

      message = "This correction would bring Riley Example's wages subject to income tax on the Q2 2026 Form 941 below zero. #{split_quarters}"
      expect_refused_twice(riley, "1500.00", message)
      expect(form_941_quarters).to eq(before)
      expect(correct_bonus(riley, "1800.00")[:deltas]).to include(gross_pay: -200.0)
    end
  end

  # The review covers the pay date: a preview for one date can't issue on
  # another, even with the same amounts.
  it "refuses to issue on a pay date other than the one previewed, as a stale preview" do
    avery_original
    lines = { pay_lines: [ { key: "adjustment:0", amount: "1500.00" } ] }
    reviewed = IssueCorrectivePaycheckService.preview(original_pay_period: period, employee: avery, corrected_inputs: lines, pay_date: Date.new(2026, 12, 30))
    expect {
      IssueCorrectivePaycheckService.issue!(original_pay_period: period, employee: avery, corrected_inputs: lines, pay_date: Date.new(2026, 12, 31),
        reason: "Bonus amount", actor: actor, expected_review_digest: reviewed.dig(:meta, :review_digest))
    }.to raise_error(IssueCorrectivePaycheckService::StalePreviewError, /preview changed/)
    expect(PayPeriod.where(corrects_pay_period_id: period.id)).to be_empty
    issued = IssueCorrectivePaycheckService.issue!(original_pay_period: period, employee: avery, corrected_inputs: lines, pay_date: Date.new(2026, 12, 30),
      reason: "Bonus amount", actor: actor, expected_review_digest: reviewed.dig(:meta, :review_digest)).last
    expect(issued.pay_period.pay_date).to eq(Date.new(2026, 12, 30))
  end

  describe "a line that is a percentage of pay" do
    let(:phone_field) do
      PayrollFieldDefinition.create!(company: company, name: "Phone reimbursement", kind: "addition", tax_treatment: "non_taxable_addition",
        category: "other", amount_type: "percentage", default_percentage: 10, active: true)
    end
    let(:finley) do
      create(:employee, company: company, first_name: "Finley", last_name: "Example", employment_type: "salary", pay_rate: 26_000,
        pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check").tap do |employee|
        employee.employee_payroll_fields.create!(payroll_field_definition: phone_field, percentage: 10, active: true)
      end
    end
    let!(:finley_original) do
      last_payday!(finley) do |item|
        item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 100, "treatment" => "taxable_addition" } ]
        item.mark_payroll_adjustments_overridden!
      end
    end

    it "follows a pay change from the Bonus box, as main already does" do
      expect(finley_original.payroll_item_field_entries.find_by!(label: "Phone reimbursement").amount).to eq(110.to_d)
      # The Bonus box adds $100 and the reimbursement follows with $10.
      expect(preview(finley, bonus: 100)[:deltas]).to include(gross_pay: 100.0, total_additions: 110.0)
    end

    it "shows the calculated amount, says it follows pay, and starts the next correction from what was paid" do
      baseline = preview(finley, {})
      phone = baseline.dig(:meta, :pay_lines).find { |line| line[:label] == "Phone reimbursement" }
      expect(phone).to include(recorded: 110.0, corrected: 110.0, follows_pay: true)

      result = preview(finley, pay_lines: [ { key: "adjustment:0", amount: "200.00" } ])
      lines = result.dig(:meta, :pay_lines)
      expect(lines.find { |line| line[:label] == "Bonus" }).to include(recorded: 100.0, corrected: 200.0)
      expect(lines.find { |line| line[:label] == "Phone reimbursement" }).to include(recorded: 110.0, corrected: 120.0, follows_pay: true)
      expect(result[:deltas]).to include(gross_pay: 100.0, total_additions: 110.0)

      correction = issue(finley, { pay_lines: [ { key: "adjustment:0", amount: "200.00" } ] }, digest: result.dig(:meta, :review_digest))
      expect(correction.payroll_item_field_entries.map { |row| [ row.label, row.amount ] }).to eq([ [ "Phone reimbursement", 10.to_d ] ])

      again = preview(finley, {})
      expect(again.dig(:meta, :pay_lines).find { |line| line[:label] == "Phone reimbursement" }).to include(recorded: 120.0, corrected: 120.0)
      expect(again.dig(:meta, :is_zero_change)).to be(true)
      expect { preview(finley, pay_lines: [ { key: phone[:key], amount: "50.00" } ]) }
        .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /Phone reimbursement is a percentage of pay/)
    end
    # The correction replays the paycheck's saved field assignment, so a
    # later change to the field's setup doesn't change what the line does.
    it "keeps following pay when the field was changed to a fixed amount after payday" do
      phone_field.update_columns(amount_type: "fixed", default_amount: 50, default_percentage: nil)
      phone = preview(finley, {}).dig(:meta, :pay_lines).find { |line| line[:label] == "Phone reimbursement" }
      expect(phone).to include(recorded: 110.0, follows_pay: true)
      result = preview(finley, pay_lines: [ { key: "adjustment:0", amount: "200.00" } ])
      expect(result.dig(:meta, :pay_lines).find { |line| line[:label] == "Phone reimbursement" }).to include(corrected: 120.0, follows_pay: true)
      expect { preview(finley, pay_lines: [ { key: phone[:key], amount: "50.00" } ]) }
        .to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /Phone reimbursement is a percentage of pay/)
    end

    it "lets a fixed field be changed when the field was changed to a percentage after payday" do
      meal_field = PayrollFieldDefinition.create!(company: company, name: "Meal allowance", kind: "addition", tax_treatment: "non_taxable_addition",
        category: "other", amount_type: "fixed", default_amount: 50, active: true)
      jules = create(:employee, company: company, first_name: "Jules", last_name: "Example", employment_type: "salary", pay_rate: 26_000,
        pay_frequency: "biweekly", filing_status: "single", payment_delivery_method: "paper_check")
      jules.employee_payroll_fields.create!(payroll_field_definition: meal_field, amount: 50, active: true)
      last_payday!(jules)
      meal_field.update_columns(amount_type: "percentage", default_amount: nil, default_percentage: 10)

      meal = preview(jules, {}).dig(:meta, :pay_lines).sole
      expect(meal).to include(label: "Meal allowance", recorded: 50.0, corrected: 50.0, origin: "recurring field")
      expect(meal).not_to have_key(:follows_pay)
      result = preview(jules, pay_lines: [ { key: meal[:key], amount: "40.00" } ])
      expect(result.dig(:meta, :pay_lines).sole).to include(recorded: 50.0, corrected: 40.0)
      expect(result[:deltas]).to include(total_additions: -10.0, gross_pay: 0.0)
    end
  end

  describe "the warning before approval" do
    def limit_warnings
      PayrollWageWarnings.new(period.reload).warnings.select { |warning| warning[:code] == PayrollWageWarnings::RETIREMENT_LIMIT_ADDITION }
    end

    it "says when the yearly limit cut a contribution but the matching Bonus stayed full, without changing it" do
      avery_item = avery_original
      blake_item = blake_original
      expect(limit_warnings).to be_empty # Finished payroll: the Correct window is the fix.
      period.update_columns(status: "calculated", committed_at: nil)

      warnings = limit_warnings
      expect(warnings.map { |warning| warning[:message] }).to eq([
        "Avery Example’s 401(k) was cut to $500.00 because of the yearly limit. This paycheck also has a $1,000.00 Bonus. " \
          "If that Bonus is there to cover the 401(k), change it to $500.00.",
        "Blake Example’s Roth 401(k) was cut to $1,000.00 because of the yearly limit. This paycheck also has a $1,500.00 Bonus. " \
          "If that Bonus is there to cover the Roth 401(k), change it to $1,000.00."
      ])
      expect(avery_item.retirement_rule_snapshot["yearly_limit_cut"]).to eq([ "traditional" ])
      expect(blake_item.retirement_rule_snapshot["yearly_limit_cut"]).to eq([ "roth" ])
      expect(warnings.first).to include(employee_id: avery.id, payroll_item_id: avery_item.id)
      expect(warnings.last).to include(employee_id: blake.id, payroll_item_id: blake_item.id)
      expect(avery_item.reload.payroll_adjustments.sole["amount"]).to eq(1_000)
      expect(blake_item.reload.payroll_item_field_entries.find_by!(label: "Bonus").amount).to eq(1_500.to_d)

      # Keeping it is a recorded review, and approval is not held for it.
      PayrollWageWarnings.record_review!(period: period, warning_key: warnings.first[:key], reason: "Owner asked to keep the full bonus", user: actor)
      logs = AuditLog.where(company_id: company.id, record_type: "pay_periods", record_id: period.id, action: PayrollWageWarnings::REVIEW_ACTION).to_a
      kept = PayrollWageWarnings.new(period).warnings(audit_logs: logs).find { |warning| warning[:key] == warnings.first[:key] }
      expect(kept[:review]).to include(reason: "Owner asked to keep the full bonus")

      # Lowering the Bonus to the capped amount clears it.
      avery_item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 500, "treatment" => "taxable_addition" } ]
      PayrollCalculator.for(avery, avery_item).calculate
      avery_item.save!
      expect(avery_item.retirement_payment).to eq(500.to_d)
      expect(limit_warnings.map { |warning| warning[:employee_id] }).to eq([ blake.id ])
    end

    it "names every line with the uncut amount and asks which one covers it" do
      last_payday!(avery) do |item|
        item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 1_000, "treatment" => "taxable_addition" },
          { "label" => "Holiday bonus", "amount" => 1_000, "treatment" => "taxable_addition" } ]
        item.mark_payroll_adjustments_overridden!
      end
      period.update_columns(status: "calculated", committed_at: nil)
      expect(limit_warnings.map { |warning| warning[:message] }).to eq([
        "Avery Example’s 401(k) was cut to $500.00 because of the yearly limit. This paycheck also has $1,000.00 lines called Bonus and Holiday bonus. " \
          "If one of them is there to cover the 401(k), change that one to $500.00."
      ])
    end

    it "warns only when the yearly limit cut it: not for someone with no active election" do
      ellis = owner!("Ellis")
      ellis.employee_retirement_year_inputs.create!(company: company, tax_year: 2026, source_reference: "Synthetic plan statement",
        reason: "Deferrals made earlier this year", external_traditional_deferrals: 24_500)
      verify_synthetic_retirement_plan!(ellis, period.pay_date, participating: false, traditional_contribution_type: "fixed",
        traditional_amount: 500, traditional_rate: 0, roth_rate: 0)
      item = last_payday!(ellis) do |row|
        row.payroll_adjustments = [ { "label" => "Bonus", "amount" => 500, "treatment" => "taxable_addition" } ]
        row.mark_payroll_adjustments_overridden!
      end
      expect(item.retirement_payment).to eq(0)
      expect(item.retirement_rule_snapshot).not_to have_key("yearly_limit_cut")
      period.update_columns(status: "calculated", committed_at: nil)
      expect(limit_warnings).to be_empty
    end

    it "warns when Traditional is cut to $0 while only Roth catch-up room is left" do
      drew = owner!("Drew", date_of_birth: Date.new(1970, 3, 1))
      drew.employee_retirement_year_inputs.create!(company: company, tax_year: 2026, source_reference: "Synthetic plan statement",
        reason: "Deferrals made earlier this year", external_roth_deferrals: 24_500, prior_year_wage_status: "verified",
        prior_year_fica_wages: 250_000, prior_year_wage_source: "Synthetic prior-year W-2 Box 3")
      verify_synthetic_retirement_plan!(drew, period.pay_date, catch_up_enabled: true, traditional_contribution_type: "fixed",
        traditional_amount: 500, traditional_rate: 0, roth_rate: 0)
      item = last_payday!(drew) do |row|
        row.payroll_adjustments = [ { "label" => "Bonus", "amount" => 500, "treatment" => "taxable_addition" } ]
        row.mark_payroll_adjustments_overridden!
      end
      expect(item.retirement_payment).to eq(0)
      expect(item.retirement_rule_snapshot["remaining_after"].to_d).to be_positive
      period.update_columns(status: "calculated", committed_at: nil)
      expect(limit_warnings.map { |warning| warning[:message] }).to eq([
        "Drew Example’s 401(k) was cut to $0.00 because of the yearly limit. This paycheck also has a $500.00 Bonus. " \
          "If that Bonus is there to cover the 401(k), change it to $0.00."
      ])
    end

    it "says what kind each line is when two lines have the same name" do
      last_payday!(avery, bonus: 1_000) do |item|
        item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 1_000, "treatment" => "taxable_addition" } ]
        item.mark_payroll_adjustments_overridden!
      end
      period.update_columns(status: "calculated", committed_at: nil)
      expect(limit_warnings.map { |warning| warning[:message] }).to eq([
        "Avery Example’s 401(k) was cut to $500.00 because of the yearly limit. This paycheck also has $1,000.00 lines called " \
          "Bonus (Bonus box) and Bonus (pay-period adjustment). If one of them is there to cover the 401(k), change that one to $500.00."
      ])
    end

    it "keeps one contribution's reason when pay later cuts only the other one" do
      harper = create(:employee, company: company, first_name: "Harper", last_name: "Example", employment_type: "salary", pay_rate: 26_000,
        pay_frequency: "biweekly", filing_status: "single")
      harper.employee_retirement_year_inputs.create!(company: company, tax_year: 2026, source_reference: "Synthetic plan statement",
        reason: "Deferrals made earlier this year", external_traditional_deferrals: 23_510)
      verify_synthetic_retirement_plan!(harper, period.pay_date, traditional_contribution_type: "fixed", traditional_amount: 600,
        roth_contribution_type: "fixed", roth_amount: 600, traditional_rate: 0, roth_rate: 0)
      item = last_payday!(harper)
      snapshot = item.retirement_rule_snapshot
      # The yearly limit left $990 of room for $1,200 asked; then pay ran
      # short and only Roth was cut further.
      expect(snapshot.dig("requested", "traditional").to_d).to eq(600)
      expect(item.retirement_payment).to be < 600
      expect(item.roth_retirement_payment.to_d).to be < snapshot.dig("applied", "traditional").to_d
      expect(snapshot["explanations"]).to include("Employee contributions were reduced because the paycheck did not have enough available pay.")
      expect(snapshot["yearly_limit_cut"]).to eq([ "traditional" ])
    end

    # The older profile rate (no saved election) at the yearly limit is the
    # case that started this work: it warns the same way, for a one-time
    # Bonus adjustment and for a recurring Bonus field.
    def legacy_owner!(first_name)
      owner!(first_name).tap do |employee|
        employee.update!(retirement_rate: 0.2)
        employee.employee_retirement_year_inputs.create!(company: company, tax_year: 2026, source_reference: "Synthetic plan statement",
          reason: "Deferrals made earlier this year", external_traditional_deferrals: 24_300)
      end
    end

    it "warns for the older profile rate at the limit with a one-time Bonus adjustment" do
      jordan = legacy_owner!("Jordan")
      item = last_payday!(jordan) do |row|
        row.payroll_adjustments = [ { "label" => "Bonus", "amount" => 500, "treatment" => "taxable_addition" } ]
        row.mark_payroll_adjustments_overridden!
      end
      expect(item.retirement_rule_snapshot.dig("election", "source")).to eq("legacy_employee_profile")
      expect(item.retirement_rule_snapshot.dig("requested", "traditional").to_d).to eq(500)
      expect(item.retirement_payment).to eq(200)
      expect(item.retirement_rule_snapshot["yearly_limit_cut"]).to eq([ "traditional" ])
      period.update_columns(status: "calculated", committed_at: nil)
      expect(limit_warnings.map { |warning| warning[:message] }).to eq([
        "Jordan Example’s 401(k) was cut to $200.00 because of the yearly limit. This paycheck also has a $500.00 Bonus. " \
          "If that Bonus is there to cover the 401(k), change it to $200.00."
      ])
    end

    it "warns for the older profile rate at the limit with a recurring Bonus field" do
      kai = legacy_owner!("Kai")
      kai.employee_payroll_fields.create!(payroll_field_definition: bonus_field, amount: 500, active: true)
      item = last_payday!(kai)
      expect(item.payroll_item_field_entries.find_by!(label: "Bonus").amount).to eq(500)
      expect(item.retirement_payment).to eq(200)
      period.update_columns(status: "calculated", committed_at: nil)
      expect(limit_warnings.map { |warning| warning[:message] }).to eq([
        "Kai Example’s 401(k) was cut to $200.00 because of the yearly limit. This paycheck also has a $500.00 Bonus. " \
          "If that Bonus is there to cover the 401(k), change it to $200.00."
      ])
    end

    it "stays quiet for an older paycheck that didn't save why it was cut" do
      item = avery_original
      period.update_columns(status: "calculated", committed_at: nil)
      item.update_columns(retirement_rule_snapshot: item.retirement_rule_snapshot.except("yearly_limit_cut"))
      expect(limit_warnings).to be_empty
    end

    it "stays quiet when nothing was cut or nothing matches the uncut amount" do
      avery_original
      other = owner!("Casey")
      prior_pay!(other)
      verify_synthetic_retirement_plan!(other, period.pay_date, traditional_contribution_type: "fixed", traditional_amount: 500, traditional_rate: 0, roth_rate: 0)
      last_payday!(other) { |item| item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 500, "treatment" => "taxable_addition" } ] }
      expect(other.payroll_items.find_by!(pay_period: period).retirement_payment).to eq(500)
      period.update_columns(status: "calculated", committed_at: nil)
      avery.payroll_items.find_by!(pay_period: period).tap do |item|
        item.payroll_adjustments = [ { "label" => "Bonus", "amount" => 900, "treatment" => "taxable_addition" } ]
        PayrollCalculator.for(avery, item).calculate
        item.save!
      end
      expect(limit_warnings).to be_empty
    end
  end

  def expect_year_in_step(employee, gross:, retirement: 0.to_d, roth: 0.to_d)
    expect(total(employee, :gross_pay)).to eq(prior_gross(employee) + gross)
    ytd = employee.ytd_totals_for(2026).reload
    expect(ytd.gross_pay).to eq(total(employee, :gross_pay))
    expect(ytd.withholding_tax).to eq(total(employee, :withholding_tax))
    expect(ytd.medicare_tax).to eq(total(employee, :medicare_tax))
    expect(ytd.net_pay).to eq(total(employee, :net_pay))
    expect(ytd.retirement).to eq(retirement)
    expect(ytd.roth_retirement).to eq(roth)
    w2 = w2_row(employee)
    expect(w2[:box1_wages_tips_other_comp].to_d).to eq(total(employee, :fit_taxable_wages))
    expect(w2[:box2_federal_income_tax_withheld].to_d).to eq(total(employee, :withholding_tax))
    expect(w2[:box5_medicare_wages_tips].to_d).to eq(prior_gross(employee) + gross)
    expect(w2[:box6_medicare_tax_withheld].to_d).to eq(total(employee, :medicare_tax))
    expect(total(employee, :additional_medicare_tax)).to eq(0)
    expect(liability_total("guam_income_tax_withheld")).to eq(total(employee, :withholding_tax))
    expect(liability_total("medicare_employee") + liability_total("additional_medicare_employee")).to eq(total(employee, :medicare_tax))
    expect(liability_total("retirement_employer")).to eq(total(employee, :employer_retirement_match))
  end

  def w2_row(employee)
    W2GuAggregator.new(company, 2026).generate.fetch(:employees).find { |row| row[:employee_id] == employee.id }
  end

  def liability_total(category)
    company.payroll_liability_entries.where(category: category).sum(:amount)
  end

  def prior_gross(employee)
    employee.payroll_items.where(pay_period: prior_period).sum(:gross_pay)
  end
end
