# frozen_string_literal: true

require "rails_helper"

RSpec.describe Books::PayrollJournal, type: :request do
  let(:company) { create(:company, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:reader) { described_class.new(user: actor, company_id: company.id) }

  def run_for(date = 0, **attributes)
    start = Date.new(2026, 1, 1) + date
    create(:pay_period, :committed, company: company, start_date: start, end_date: start + 6, pay_date: start + 7, **attributes)
  end

  def paycheck(period, earnings: { "regular" => 100 }, employee: nil, **attributes)
    employee ||= create(:employee, company: period.company)
    item = create(:payroll_item, pay_period: period, employee: employee, employment_type: employee.employment_type,
      **{ gross_pay: 100, net_pay: 100 }.merge(attributes))
    earnings.each { |category, amount| item.payroll_item_earnings.create!(category: category, label: category.humanize, amount: amount) }
    item
  end

  def deduction(item, kind, amount, category: "post_tax", label: kind.humanize, loan: nil)
    type = DeductionType.create!(company: item.company, name: label, category: category, sub_category: kind)
    item.payroll_item_deductions.create!(deduction_type: type, category: category, amount: amount, label: label, employee_loan: loan)
  end

  def post(period)
    PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
  end

  def result(period, service = reader)
    service.call(pay_period_id: period.id)
  end

  def sql_during
    statements = []
    observer = ->(*, payload) { statements << payload.fetch(:sql) unless payload[:cached] || payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { yield }
    statements
  end

  it "ties mixed saved earnings, taxes, deductions and net pay to the cent" do
    period = run_for
    item = paycheck(period, earnings: {
      "regular" => 700, "overtime" => 100, "salary" => 100, "bonus" => 50, "service_charge" => 50,
      "tips" => 100, "non_taxable" => 40
    }, gross_pay: 1_100, reported_tips: 100, tips_paid_out: 50, bonus: 50, service_charge_wages: 50, non_taxable_pay: 40,
      withholding_tax: 70, additional_withholding: 10, social_security_tax: 60, medicare_tax: 15, additional_medicare_tax: 5,
      employer_social_security_tax: 60, employer_medicare_tax: 10, retirement_payment: 40, roth_retirement_payment: 10,
      employer_retirement_match: 25, employer_roth_retirement_match: 5, loan_deduction: 10, loan_payment: 40, insurance_payment: 20,
      custom_deductions: [ { label: "Uniform", amount: 5 } ],
      payroll_adjustments: [ { label: "Pretax adjustment", treatment: "pre_tax_deduction", amount: 5 } ],
      total_deductions: 350, net_pay: 790)
    loan = EmployeeLoan.create!(company: company, employee: item.employee, name: "Practice advance",
      tracking_mode: "recurring_no_balance", payment_amount: 30, first_deduction_date: period.pay_date)
    loan_row = deduction(item, "loan", 30, loan: loan)
    deduction(item, "insurance", 20)
    deduction(item, "garnishment", 15)
    deduction(item, "child_support", 10)
    deduction(item, "benefit", 12, category: "employer_contribution")
    match = deduction(item, "retirement", 25, category: "employer_contribution", label: "401(k) Employer Match")
    item.update!(calculation_context_snapshot: {
      "built_in_employer_match_mirrors" => { "version" => 1, "sources" => { "employer_retirement_match" => match.deduction_type_id } }
    })
    posting = post(period)

    entry = result(period)
    journal = entry.journals.fetch(0)
    expect(entry.status).to eq(:needs_choices)
    expect(journal).to have_attributes(date: period.pay_date, debit_cents: 120_200, credit_cents: 120_200)
    expect(journal.lines.map { |line| [ line.category, line.side, line.amount_cents ] }).to contain_exactly(
      [ "wages_regular", :debit, 70_000 ],
      [ "wages_overtime", :debit, 10_000 ],
      [ "wages_salary", :debit, 10_000 ],
      [ "wages_bonus", :debit, 5_000 ],
      [ "wages_service_charge", :debit, 5_000 ],
      [ "untaxed_pay", :debit, 4_000 ],
      [ "tips_in_paycheck", :debit, 5_000 ],
      [ "guam_income_tax_withheld", :credit, 7_000 ],
      [ "guam_income_tax_withheld", :credit, 1_000 ],
      [ "social_security_employee", :credit, 6_000 ],
      [ "social_security_employer_expense", :debit, 6_000 ],
      [ "social_security_employer", :credit, 6_000 ],
      [ "medicare_employee", :credit, 1_000 ],
      [ "medicare_employer_expense", :debit, 1_000 ],
      [ "medicare_employer", :credit, 1_000 ],
      [ "additional_medicare_employee", :credit, 500 ],
      [ "retirement_employee", :credit, 4_000 ],
      [ "roth_retirement_employee", :credit, 1_000 ],
      [ "retirement_employer_expense", :debit, 2_500 ],
      [ "retirement_employer", :credit, 2_500 ],
      [ "roth_retirement_employer_expense", :debit, 500 ],
      [ "roth_retirement_employer", :credit, 500 ],
      [ "insurance", :credit, 2_000 ],
      [ "garnishment", :credit, 1_500 ],
      [ "child_support", :credit, 1_000 ],
      [ "benefit_employer_expense", :debit, 1_200 ],
      [ "benefit_employer", :credit, 1_200 ],
      [ "loan", :credit, 3_000 ],
      [ "loan_deduction", :credit, 1_000 ],
      [ "employee_deduction", :credit, 500 ],
      [ "employee_deduction", :credit, 500 ],
      [ "net_pay", :credit, 79_000 ]
    )
    expect(journal.lines).to include(
      have_attributes(category: "net_pay", source_ids: include(payroll_item_id: item.id, employee_id: item.employee_id)),
      have_attributes(category: "loan", source_ids: include(deduction_id: loan_row.id, employee_loan_id: loan.id))
    )
    expected = posting.entries.to_h { |row| [ row.id, (row.amount * 100).to_i ] }
    posted_credits = journal.lines.select { |line| line.side == :credit && line.source_ids[:liability_entry_id] }
      .group_by { |line| line.source_ids[:liability_entry_id] }.transform_values { |lines| lines.sum(&:amount_cents) }
    expect(posted_credits).to eq(expected)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(actor)
    get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: period.id }
    expect(response).to have_http_status(:ok)
    register = response.parsed_body.fetch("report").fetch("summary")
    saved_wages_and_tips = journal.lines.select { |line| line.category.start_with?("wages_") || line.category == "tips_in_paycheck" }
    expect(saved_wages_and_tips.sum(&:amount_cents) + register.fetch("total_tips_paid_out").to_d * 100)
      .to eq(register.fetch("total_gross").to_d * 100)
    expect(journal.lines.find { |line| line.category == "net_pay" }.amount_cents).to eq(register.fetch("total_net").to_d * 100)
    untaxed_earning = item.payroll_item_earnings.find_by!(category: "non_taxable")
    expect(entry.choices.map(&:key)).to include(
      "loan:#{loan.id}", "loan:loan_deduction:#{item.id}", "tips_in_paycheck", "untaxed_earning:#{untaxed_earning.id}"
    )
  end

  it "does not turn report-only or already-paid tips into a new accounting amount" do
    period = run_for
    paycheck(period, reported_tips: 40, tips_paid_out: 40, total_deductions: 40, earnings: { "regular" => 100, "tips" => 40 }, gross_pay: 140)
    post(period)

    entry = result(period)
    expect(entry.status).to eq(:ready)
    expect(entry.journals.first.lines.map(&:category)).to contain_exactly("wages_regular", "net_pay")
    expect(entry.journals.first.debit_cents).to eq(10_000)
  end

  it "refuses a mismatch between the two saved reported-tip amounts" do
    period = run_for
    paycheck(period, reported_tips: 40, cash_tips_reported: 0, earnings: { "regular" => 100, "tips" => 40 }, gross_pay: 140, net_pay: 140)
    post(period)

    expect(result(period)).to have_attributes(status: :refused, journals: [], reason: /saved reported tips disagree/)
  end

  it "refuses negative tips already paid on a regular paycheck even if the saved amounts balance" do
    period = run_for
    item = paycheck(period, total_deductions: -10, net_pay: 110)
    item.update_columns(tips_paid_out: -10)
    post(period)

    expect(result(period)).to have_attributes(status: :refused, journals: [], reason: /Tips already paid cannot be negative/)
  end

  it "accepts older paychecks with no cash-tips snapshot and explicit zeros on untipped paychecks" do
    period = run_for
    paycheck(period, reported_tips: 40, cash_tips_reported: nil, earnings: { "regular" => 100, "tips" => 40 }, gross_pay: 140, net_pay: 140)
    paycheck(period, reported_tips: 0, cash_tips_reported: 0)
    post(period)

    expect(result(period)).to have_attributes(status: :needs_choices, choices: contain_exactly(have_attributes(key: "tips_in_paycheck")))
  end

  it "omits a net-pay line when withholdings leave zero take-home pay" do
    period = run_for
    paycheck(period, withholding_tax: 100, total_deductions: 100, net_pay: 0)
    post(period)

    entry = result(period)
    expect(entry.status).to eq(:ready)
    expect(entry.journals.first.lines.map { |line| [ line.category, line.side, line.amount_cents ] }).to contain_exactly(
      [ "wages_regular", :debit, 10_000 ],
      [ "guam_income_tax_withheld", :credit, 10_000 ]
    )
  end

  it "keeps the saved labels of employer contributions whose field definitions are gone" do
    period = run_for
    item = paycheck(period)
    [ "Health contribution", "Life contribution" ].each do |label|
      item.payroll_item_field_entries.create!(label: label, kind: "employer_contribution", category: "benefit",
        tax_treatment: "employer_contribution", amount: 10, employee_paid: false, employer_paid: true)
    end
    post(period)

    entry = result(period)
    expect(entry.status).to eq(:needs_choices)
    expect(entry.choices.map(&:key)).to contain_exactly(
      "employer_contribution:payroll_field:snapshot:#{item.employee_id}:benefit:benefit provider:Health contribution",
      "employer_contribution:payroll_field:snapshot:#{item.employee_id}:benefit:benefit provider:Life contribution"
    )
  end

  it "asks about each person's employer contribution when only its label is left" do
    period = run_for
    items = Array.new(2) { paycheck(period) }
    items.each do |item|
      item.payroll_item_field_entries.create!(label: "Health plan", kind: "employer_contribution", category: "benefit",
        tax_treatment: "employer_contribution", amount: 10, employee_paid: false, employer_paid: true)
    end
    post(period)

    keys = result(period).choices.map(&:key)
    expect(keys).to match_array(items.map { |item| "employer_contribution:payroll_field:snapshot:#{item.employee_id}:benefit:benefit provider:Health plan" })
    expect(keys.map { |key| Books::ChoiceRules.treatments_for(key) }).to all(eq(%w[employer_contribution]))
  end

  it "keeps an itemized payroll field and its mirror as one garnishment" do
    period = run_for
    item = paycheck(period, total_deductions: 25, net_pay: 75)
    row = deduction(item, "garnishment", 25, label: "Payroll Field Order")
    field = item.payroll_item_field_entries.build(label: row.label, kind: "deduction", category: "garnishment",
      tax_treatment: "post_tax_deduction", amount: 25)
    PayrollComponentMirrors.record!(field, row)
    field.save!
    post(period)

    entry = result(period)
    lines = entry.journals.first.lines.select { |line| line.category == "garnishment" }
    expect(lines).to contain_exactly(have_attributes(side: :credit, amount_cents: 2_500,
      source_ids: include(payroll_field_entry_id: field.id, deduction_id: row.id)))
  end

  it "records bonus-only pay and contractor fees separately from regular employee wages" do
    period = run_for(run_purpose: "bonus", includes_base_salary: false)
    bonus = paycheck(period, earnings: { "bonus" => 100 }, bonus: 100)
    contractor = create(:employee, :contractor, company: company)
    fee = paycheck(period, earnings: { "contract_fee" => 100 }, employee: contractor)
    post(period)

    entry = result(period)
    expect(entry.status).to eq(:ready)
    expect(entry.journals.first.lines).to include(
      have_attributes(category: "wages_bonus", amount_cents: 10_000, source_ids: include(payroll_item_id: bonus.id)),
      have_attributes(category: "contractor_contract_fee", amount_cents: 10_000, source_ids: include(payroll_item_id: fee.id))
    )
  end

  it "refuses contractors with employee payroll taxes or built-in retirement amounts" do
    contractor = create(:employee, :contractor, company: company)
    cases = [
      { withholding_tax: 10, total_deductions: 10, net_pay: 90 },
      { employer_medicare_tax: 10 },
      { roth_retirement_payment: 10, total_deductions: 10, net_pay: 90 },
      { employer_retirement_match: 10 }
    ]
    cases.each_with_index do |amounts, offset|
      period = run_for(14 * offset)
      paycheck(period, earnings: { "contract_fee" => 100 }, employee: contractor, **amounts)
      post(period)

      expect(result(period)).to have_attributes(status: :refused, journals: [], reason: /Contractor pay contains employee taxes or built-in retirement/)
    end
  end

  it "uses contractor categories for take-home pay and saved rounding" do
    period = run_for
    contractor = create(:employee, :contractor, company: company)
    item = paycheck(period, earnings: { "contract_fee" => 99.99 }, employee: contractor)
    item.payroll_item_earnings.create!(category: "other", label: PayrollEarningsRounding::HISTORICAL_LABEL, amount: 0.01)
    post(period)

    entry = result(period)
    expect(entry.status).to eq(:ready)
    expect(entry.journals.first.lines.map { |line| [ line.category, line.side, line.amount_cents ] }).to contain_exactly(
      [ "contractor_contract_fee", :debit, 9_999 ],
      [ "contractor_rounding", :debit, 1 ],
      [ "contractor_net_pay", :credit, 10_000 ]
    )
  end

  it "separates identically labeled choices by worker, worker type and tax treatment" do
    period = run_for
    contractor = create(:employee, :contractor, company: company)
    item = paycheck(period, earnings: { "other" => 100 }, total_deductions: 20, net_pay: 80, payroll_adjustments: [
      { label: "Uniform", treatment: "pre_tax_deduction", amount: 10 },
      { label: "Uniform", treatment: "post_tax_deduction", amount: 10 }
    ])
    paycheck(period, earnings: { "other" => 100 }, employee: contractor, total_deductions: 10, net_pay: 90,
      payroll_adjustments: [ { label: "Uniform", treatment: "post_tax_deduction", amount: 10 } ])
    post(period)

    entry = result(period)
    expect(entry.status).to eq(:needs_choices)
    expect(entry.choices.map(&:key)).to contain_exactly(
      "earning:unlinked:#{item.employee_id}:Other", "contractor:earning:unlinked:#{contractor.id}:Other",
      "payroll_adjustments:#{item.employee_id}:pre_tax_deduction:Uniform", "payroll_adjustments:#{item.employee_id}:post_tax_deduction:Uniform",
      "contractor:payroll_adjustments:#{contractor.id}:post_tax_deduction:Uniform"
    )
  end

  it "never gives two deleted fields with one label but a different treatment, category or person the same key" do
    period = run_for
    mirrored = lambda do |item, category, treatment|
      type = DeductionType.new(company: company, name: "Payroll Field: Plan #{item.id}", sub_category: category,
        category: treatment.delete_suffix("_deduction")).tap { |row| row.save!(validate: false) }
      row = item.payroll_item_deductions.create!(deduction_type: type, category: type.category, amount: 5, label: "Plan")
      field = item.payroll_item_field_entries.build(label: "Plan", kind: "deduction", category: category, tax_treatment: treatment, amount: 5)
      PayrollComponentMirrors.record!(field, row)
      field.save!(validate: false)
    end
    first = paycheck(period, total_deductions: 5, net_pay: 95)
    second = paycheck(period, total_deductions: 5, net_pay: 95)
    third = paycheck(period, total_deductions: 5, net_pay: 95)
    mirrored.call(first, "garnishment", "post_tax_deduction")
    mirrored.call(second, "benefit", "post_tax_deduction")
    mirrored.call(third, "benefit", "pre_tax_deduction")
    post(period)

    entry = result(period)
    expect(entry.reason).to be_nil
    expect(entry.choices.map(&:key)).to contain_exactly(
      "payroll_field:snapshot:#{first.employee_id}:post_tax_deduction:garnishment:garnishment payee:Plan",
      "payroll_field:snapshot:#{second.employee_id}:post_tax_deduction:benefit:benefit provider:Plan",
      "payroll_field:snapshot:#{third.employee_id}:pre_tax_deduction:benefit:benefit provider:Plan"
    )
  end

  it "tells an earning typed on the paycheck from a payroll field with the same label" do
    period = run_for
    typed = paycheck(period, earnings: { "other" => 100 }, custom_earnings: [ { label: "Other", amount: 100 } ])
    field = paycheck(period, earnings: { "other" => 100 })
    field.payroll_item_field_entries.create!(label: "Other", kind: "addition", category: "phone", tax_treatment: "taxable_addition", amount: 100)
    post(period)

    expect(typed.reload.custom_earnings).to be_present
    expect(result(period).choices.map(&:key)).to contain_exactly("earning:custom_earnings:#{typed.employee_id}:Other",
      "earning:payroll_field:snapshot:#{field.employee_id}:phone:Other")
  end

  it "asks about each person's earning when only a label names it" do
    period = run_for
    typed, adjusted, deleted = %w[typed adjusted deleted].map do |source|
      Array.new(2) do
        item = paycheck(period, earnings: {}, custom_earnings: source == "typed" ? [ { label: "Stipend", amount: 100 } ] : [],
          payroll_adjustments: source == "adjusted" ? [ { label: "Stipend", treatment: "taxable_addition", amount: 100 } ] : [])
        item.payroll_item_earnings.create!(category: "other", label: "Stipend", amount: 100)
        if source == "deleted"
          item.payroll_item_field_entries.create!(label: "Stipend", kind: "addition", category: "phone", tax_treatment: "taxable_addition", amount: 100)
        end
        item.employee_id
      end
    end
    post(period)

    keys = result(period).choices.map(&:key)
    expect(keys).to match_array(typed.map { |id| "earning:custom_earnings:#{id}:Stipend" } + adjusted.map { |id| "earning:payroll_adjustments:#{id}:Stipend" } +
      deleted.map { |id| "earning:payroll_field:snapshot:#{id}:phone:Stipend" })
    expect(keys.map { |key| Books::ChoiceRules.treatments_for(key) }).to all(eq(%w[use_account]))
  end

  it "keeps two earnings with nearly one label apart, whether or not both are paid" do
    employee = create(:employee, company: company)
    keys = [ %w[typed field], %w[typed], %w[field] ].each_with_index.map do |sources, index|
      period = run_for(index * 7)
      item = paycheck(period, employee: employee, earnings: {}, gross_pay: 50 * sources.size, net_pay: 50 * sources.size,
        custom_earnings: sources.include?("typed") ? [ { label: "Stipend", amount: 50 } ] : [])
      item.payroll_item_earnings.create!(category: "other", label: "Stipend", amount: 50) if sources.include?("typed")
      if sources.include?("field")
        item.payroll_item_earnings.create!(category: "other", label: "stipend", amount: 50)
        item.payroll_item_field_entries.create!(label: "stipend", kind: "addition", category: "phone", tax_treatment: "taxable_addition", amount: 50)
      end
      post(period)
      result(period).choices.map(&:key)
    end
    typed, field = "earning:custom_earnings:#{employee.id}:Stipend", "earning:payroll_field:snapshot:#{employee.id}:phone:stipend"
    expect(keys).to eq([ [ typed, field ], [ typed ], [ field ] ])
  end

  describe "untaxed pay" do
    let(:phone) { untaxed_field("Phone allowance", "phone") }

    def untaxed_field(name, category)
      PayrollFieldDefinition.create!(company: company, name: name, kind: "addition", category: category, tax_treatment: "non_taxable_addition")
    end

    def add_field(item, definition, amount, label: definition.name, category: definition.category)
      item.payroll_item_field_entries.create!(payroll_field_definition: definition, label: label, kind: "addition", category: category,
        tax_treatment: "non_taxable_addition", amount: amount)
      item.payroll_item_earnings.create!(category: "non_taxable", label: label, amount: amount)
    end

    def questions(period)
      post(period)
      entry = result(period)
      expect(entry.reason).to be_nil
      entry.choices.map(&:key)
    end

    it "asks about a set-up field once, whoever it pays and however much" do
      keys = [ 40, 55 ].each_with_index.map do |amount, index|
        period = run_for(index * 7)
        2.times { add_field(paycheck(period, net_pay: 100 + amount), phone, amount) }
        questions(period)
      end

      expect(keys.flatten.uniq).to eq([ "untaxed_earning:payroll_field:#{phone.id}:phone:Phone allowance" ])
      expect(Books::ChoiceRules.treatments_for(keys.flatten.first)).to eq(%w[reimbursement_claim new_expense])
    end

    it "asks again when the field is renamed, recategorized or a different one, or when it pays a contractor" do
      period = run_for
      contractor = create(:employee, :contractor, company: company)
      add_field(paycheck(period, net_pay: 110), phone, 10)
      add_field(paycheck(period, net_pay: 110), phone, 10, label: "Travel")
      add_field(paycheck(period, net_pay: 110), phone, 10, category: "reimbursement")
      add_field(paycheck(period, net_pay: 110), untaxed_field("Uniform allowance", "other"), 10)
      add_field(paycheck(period, net_pay: 110, employee: contractor, earnings: { "contract_fee" => 100 }), phone, 10)

      keys = questions(period)
      expect(keys.uniq.size).to eq(5)
      expect(keys).to include("contractor:untaxed_earning:payroll_field:#{phone.id}:phone:Phone allowance")
      expect(keys.map { |key| Books::ChoiceRules.treatments_for(key) }).to all(eq(%w[reimbursement_claim new_expense]))
    end

    it "asks each time about an amount typed on one paycheck or a field that is gone" do
      employee = create(:employee, company: company)
      rows = []
      keys = Array.new(2) do |index|
        period = run_for(index * 7)
        item = paycheck(period, employee: employee, net_pay: 160, non_taxable_pay: 10,
          payroll_adjustments: [ { label: "Mileage", treatment: "non_taxable_addition", amount: 20 } ])
        rows << item.payroll_item_earnings.create!(category: "non_taxable", label: "Non-Taxable Pay", amount: 10)
        rows << item.payroll_item_earnings.create!(category: "non_taxable", label: "Mileage", amount: 20)
        add_field(item, phone, 30)
        item.payroll_item_field_entries.sole.update_columns(payroll_field_definition_id: nil)
        rows << item.payroll_item_earnings.find_by!(label: "Phone allowance")
        questions(period)
      end

      expect(keys.flatten).to match_array(rows.map { |row| "untaxed_earning:#{row.id}" })
    end

    it "asks about a correction that takes an allowance back under the same key" do
      original_period = run_for
      original = paycheck(original_period, net_pay: 140)
      add_field(original, phone, 40)
      first = questions(original_period)
      corrected = run_for(14, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: original_period)
      item = paycheck(corrected, employee: original.employee, correction_for_payroll_item: original, correction_reason: "Practice correction",
        calculation_context_snapshot: { "corrective_paycheck" => { "component_ledger_version" => 1 } }, earnings: {}, gross_pay: 0, net_pay: -15)
      add_field(item, phone, -15)

      expect(questions(corrected)).to match_array(first + [ "negative_net_pay" ])
    end

    # Built by hand: payroll saves one row per label and never mixes sources.
    it "asks each time when one amount covers a field and something typed" do
      period = run_for
      item = paycheck(period, net_pay: 130, payroll_adjustments: [ { label: "Phone allowance", treatment: "non_taxable_addition", amount: 10 } ])
      add_field(item, phone, 20)
      row = item.payroll_item_earnings.find_by!(category: "non_taxable").tap { |earning| earning.update!(amount: 30) }

      expect(questions(period)).to eq([ "untaxed_earning:#{row.id}" ])
    end
  end

  # Built by hand: payroll refused the corrections that would save one row for both.
  it "says so when one amount covers two sources with one label" do
    period = run_for
    item = paycheck(period, earnings: { "other" => 100 }, custom_earnings: [ { label: "Other", amount: 60 } ])
    item.payroll_item_field_entries.create!(label: "Other", kind: "addition", category: "phone", tax_treatment: "taxable_addition", amount: 40)
    post(period)

    expect(result(period).choices.sole).to have_attributes(key: "earning:custom_earnings:#{item.employee_id}+payroll_field:snapshot:#{item.employee_id}:phone:Other",
      question: "This one amount covers an earning typed on the paycheck and a payroll field with the same name. Which account should it use?")
  end

  it "asks again when a deduction's or contribution's payee changes, but not when it is retyped or left blank" do
    fields = [ [ "Court order", "deduction", "garnishment", "post_tax_deduction" ], [ "Health plan", "employer_contribution", "benefit", "employer_contribution" ] ]
    fields = fields.map do |name, kind, category, treatment|
      PayrollFieldDefinition.create!(company: company, name: name, kind: kind, category: category, tax_treatment: treatment, payee_name: "Payee One, Inc.")
    end
    type = DeductionType.create!(company: company, name: "Payroll Field: Court order", category: "post_tax", sub_category: "garnishment")
    employee = create(:employee, company: company)
    keys = [ "Payee One, Inc.", " PAYEE ONE INC", "Payee Two", nil, "" ].each_with_index.map do |payee, index|
      fields.each { |field| field.update!(payee_name: payee) }
      period = run_for(index * 7)
      item = paycheck(period, employee: employee, total_deductions: 10, net_pay: 90)
      row = item.payroll_item_deductions.create!(deduction_type: type, category: "post_tax", amount: 10, label: "Court order")
      fields.each do |field|
        entry = item.payroll_item_field_entries.build(payroll_field_definition: field, label: field.name, kind: field.kind, category: field.category,
          tax_treatment: field.tax_treatment, amount: 10, employee_paid: field.kind == "deduction", employer_paid: field.kind != "deduction")
        PayrollComponentMirrors.record!(entry, row) if field.kind == "deduction"
        entry.save!
      end
      post(period)
      found = result(period)
      expect(found.reason).to be_nil
      found.choices.map(&:key)
    end

    expect(keys[0]).to contain_exactly("payroll_field:#{fields[0].id}:post_tax_deduction:garnishment:payee one inc",
      "employer_contribution:payroll_field:#{fields[1].id}:benefit:payee one inc")
    expect(keys.map(&:size)).to all(eq(2))
    expect(keys[1]).to eq(keys[0])
    expect(keys[2] & keys[1]).to be_empty
    expect(keys[3]).to eq(keys[4])
    expect(keys[3] & keys[2]).to be_empty
    expect(keys.flatten).to all(satisfy { |key| Books::ChoiceRules.treatments_for(key) })
  end

  it "reads only the imported run IDs from onboarding evidence" do
    period = run_for
    paycheck(period)
    post(period)
    statements = sql_during { result(period) }
    onboarding = statements.grep(/prior_provider_history_onboardings/)
    expect(onboarding.size).to eq(1)
    expect(onboarding.first).to include("evidence -> 'source_run_ids'")
    expect(onboarding.first).not_to match(/SELECT "prior_provider_history_onboardings"\.\*/)
  end

  it "uses saved signed correction lines and the corrective payday" do
    original_period = run_for
    original = paycheck(original_period)
    post(original_period)
    corrected = run_for(14, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: original_period)
    item = paycheck(corrected, employee: original.employee, correction_for_payroll_item: original, correction_reason: "Practice correction",
      calculation_context_snapshot: { "corrective_paycheck" => { "component_ledger_version" => 1 } },
      earnings: { "regular" => -40 }, gross_pay: -40, net_pay: -30, total_deductions: -10, withholding_tax: -10)
    post(corrected)

    entry = result(corrected)
    expect(entry.status).to eq(:needs_choices)
    expect(entry.journals.first.lines).to contain_exactly(
      have_attributes(category: "wages_regular", side: :credit, amount_cents: 4_000, date: corrected.pay_date),
      have_attributes(category: "guam_income_tax_withheld", side: :debit, amount_cents: 1_000),
      have_attributes(category: "net_pay", side: :debit, amount_cents: 3_000,
        source_ids: include(payroll_item_id: item.id), choice: have_attributes(key: "negative_net_pay", question: /recover or offset/))
    )
  end

  it "refuses a corrective paycheck when the original payday was restated without an audit log" do
    original_period = run_for
    original = paycheck(original_period)
    post(original_period)
    corrected = run_for(14, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: original_period)
    paycheck(corrected, employee: original.employee, correction_for_payroll_item: original, correction_reason: "Practice correction",
      calculation_context_snapshot: { "corrective_paycheck" => { "component_ledger_version" => 1 } })
    post(corrected)
    expect(result(corrected).status).to eq(:ready)

    PayPeriodPayDateCorrectionService.call(pay_period: original_period, new_pay_date: original_period.pay_date + 1,
      reason: "Practice date correction", actor: actor)

    expect(original_period.payroll_liability_postings.find_by!(posting_type: "replacement").metadata).to have_key("old_pay_date")
    expect(result(corrected)).to have_attributes(status: :refused, journals: [], reason: /original payroll's pay date was changed/)
  end

  it "treats a same-amount check reissue as the same net-pay obligation" do
    period = run_for
    item = paycheck(period, check_number: "401")
    post(period)
    before = result(period)
    item.check_events.create!(event_type: "voided", check_number: "401", user: actor, details: { payroll_obligation_retained: true })
    item.update!(check_number: "402", reprint_of_check_number: "401")
    item.check_events.create!(event_type: "reprinted", check_number: "402", user: actor)

    expect(result(period)).to eq(before)
  end

  it "reverses a proven payroll void at the saved Guam event date" do
    period = run_for
    paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80)
    post(period)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
      pay_period: period, actor: actor, reason: "Practice void")

    entry = result(period)
    original, reversal = entry.journals
    expect(entry.status).to eq(:ready)
    expect(reversal).to have_attributes(kind: :payroll_void, date: PayrollBusinessClock.date_for(period.reload.voided_at))
    expect(reversal.lines.map { |line| [ line.side, line.amount_cents ] }).to eq(
      original.lines.map { |line| [ line.side == :debit ? :credit : :debit, line.amount_cents ] }
    )
  end

  it "reverses only the affected paycheck" do
    period = run_for
    item = paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80, check_number: "401")
    other = paycheck(period)
    post(period)
    item.employee.ytd_totals_for(period.pay_date.year).add_payroll_item!(item)
    company_ytd = CompanyYtdTotal.find_or_create_by!(company: company, year: period.pay_date.year)
    [ item, other ].each { |row| company_ytd.add_payroll_item!(row) }
    ReversePaycheckService.call(payroll_item: item, actor: actor, reason: "Practice reversal")

    original, reversal = result(period).journals
    expect(reversal).to have_attributes(kind: :paycheck_reversal, date: PayrollBusinessClock.date_for(item.reload.payroll_reversed_at),
      debit_cents: 10_000, credit_cents: 10_000)
    expect(reversal.lines.map { |line| line.source_ids.fetch(:payroll_item_id) }.uniq).to eq([ item.id ])
    expect(original.lines.map { |line| line.source_ids.fetch(:payroll_item_id) }).to include(other.id)
  end

  [ true, false ].each do |all_reversed|
    it "voids a run after #{all_reversed ? 'all' : 'one of'} its paychecks have reversed" do
      period = run_for
      reversed = paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80, check_number: "401")
      remaining = paycheck(period, withholding_tax: 10, total_deductions: 10, net_pay: 90, check_number: "402") unless all_reversed
      post(period)
      reversed.employee.ytd_totals_for(period.pay_date.year).add_payroll_item!(reversed)
      company_ytd = CompanyYtdTotal.find_or_create_by!(company: company, year: period.pay_date.year)
      [ reversed, remaining ].compact.each { |row| company_ytd.add_payroll_item!(row) }
      ReversePaycheckService.call(payroll_item: reversed, actor: actor, reason: "Practice reversal")
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: period, actor: actor, reason: "Practice void")

      entry = result(period)
      expect(entry.status).to eq(:ready)
      kinds = all_reversed ? %i[payday paycheck_reversal] : %i[payday paycheck_reversal payroll_void]
      expect(entry.journals.map(&:kind)).to eq(kinds)
      unless all_reversed
        void = entry.journals.last
        expect(void).to have_attributes(debit_cents: 10_000, credit_cents: 10_000)
        expect(void.lines.map { |line| line.source_ids.fetch(:payroll_item_id) }.uniq).to eq([ remaining.id ])
      end
    end
  end

  it "refuses overwritten checks, changed dates, label repairs and unresolved payroll corrections" do
    replaced = run_for
    item = paycheck(replaced, check_number: "401")
    post(replaced)
    item.check_events.create!(event_type: "replaced", check_number: "401", user: actor)

    dated = run_for(14)
    paycheck(dated)
    post(dated)
    AuditLog.record!(user: actor, company_id: company.id, action: "correct_committed_pay_date", record_type: "PayPeriod", record_id: dated.id)

    pending = run_for(28, rollback_review_required: true)
    paycheck(pending)
    post(pending)

    repaired = run_for(42)
    repaired_item = paycheck(repaired)
    post(repaired)
    AuditLog.record!(user: actor, company_id: company.id, action: PaycheckLabelRepair::ACTION, record_type: "PayrollItem", record_id: repaired_item.id)

    expect(result(repaired)).to have_attributes(status: :refused, reason: /repair overwrote/)
    expect(result(replaced)).to have_attributes(status: :refused, reason: /overwrote/)
    expect(result(dated)).to have_attributes(status: :refused, reason: /pay date was changed/)
    expect(result(pending)).to have_attributes(status: :refused, reason: /pending payroll correction/)
  end

  it "refuses imported history, missing postings and a void without reversal evidence" do
    history = run_for
    batch = create(:historical_import_batch, company: company)
    history.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
    unposted = run_for(14)
    paycheck(unposted)
    voided = run_for(28)
    paycheck(voided, withholding_tax: 20, total_deductions: 20, net_pay: 80)
    post(voided)
    voided.update!(correction_status: "voided", voided_at: Time.current)

    expect(result(history)).to have_attributes(status: :refused, reason: /imported/)
    expect(result(unposted)).to have_attributes(status: :refused, reason: /posting is missing/)
    expect(result(voided)).to have_attributes(status: :refused, reason: /void does not match/)
  end

  it "balances varied saved cents or refuses a one-cent difference without a partial entry" do
    random = Random.new(173)
    period = run_for
    items = Array.new(12) do
      gross = random.rand(5_000..60_000).to_d / 100
      withheld = random.rand(1_000..3_000).to_d / 100
      paycheck(period, earnings: { "regular" => gross }, gross_pay: gross,
        withholding_tax: withheld, total_deductions: withheld, net_pay: gross - withheld)
    end
    post(period)
    entry = result(period)
    expect(entry.status).to eq(:ready)
    expect(entry.journals.first.debit_cents).to eq(entry.journals.first.credit_cents)

    items.each do |item|
      correct = item.net_pay
      item.update_columns(net_pay: correct + 0.01.to_d)
      expect(result(period)).to have_attributes(status: :refused, journals: [], reason: /take-home pay/)
      item.update_columns(net_pay: correct)
    end
  end

  it "counts the three outcomes and explains what stopped each run" do
    ready = run_for
    paycheck(ready)
    post(ready)

    choices = run_for(14)
    unlinked = paycheck(choices, net_pay: 90, loan_deduction: 10, loan_payment: 10, total_deductions: 10)
    post(choices)

    refused = run_for(28)
    paycheck(refused)

    summary = reader.summary
    expect(summary.fetch(:counts)).to eq(ready: 1, needs_choices: 1, refused: 1)
    expect(summary.fetch(:refusal_reasons)).to eq("The original payroll liability posting is missing or cannot be verified." => 1)
    expect(summary.fetch(:open_choices)).to eq(
      "loan:loan_deduction:#{unlinked.id}" => { question: "Is this a company advance or owed to a lender?", run_count: 1 }
    )
  end

  it "does not read another company, another firm, a viewer, or an employee" do
    period = run_for
    paycheck(period)
    post(period)
    sibling = create(:company, organization: company.organization)
    other_company_run = create(:pay_period, :committed, company: sibling)
    staff = create(:user, company: company, role: "accountant")
    outsider = create(:user, role: "admin")
    viewer = create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer")
    employee = create(:user, company: company, role: "employee")

    scoped_staff = described_class.new(user: staff, company_id: company.id)
    RlsSpecContext.strict do
      expect(result(period, scoped_staff).status).to eq(:ready)
    end
    crossed = result(other_company_run, described_class.new(user: actor, company_id: company.id))
    expect(crossed).to have_attributes(status: :refused, pay_period_id: nil, journals: [])
    [ [ staff, sibling.id ], [ outsider, company.id ], [ viewer, company.id ], [ employee, company.id ] ].each do |user, id|
      denied = described_class.new(user: user, company_id: id)
      expect(result(period, denied)).to eq(crossed)
      expect { denied.summary }.to raise_error(described_class::Refusal, crossed.reason)
    end
  end

  it "uses a fixed number of queries as paychecks increase and issues no write or row lock" do
    small = run_for
    large = run_for(14)
    [ [ small, 1 ], [ large, 8 ] ].each do |period, count|
      count.times { paycheck(period, withholding_tax: 10, total_deductions: 10, net_pay: 90) }
      post(period)
    end
    reader
    counts = [ small, large ].map do |period|
      statements = sql_during { expect(result(period).status).to eq(:ready) }
      expect(statements.grep(/\b(?:INSERT INTO|UPDATE|DELETE FROM|FOR SHARE)\b/i)).to be_empty
      statements.grep(/\bSELECT\b/i).size
    end
    expect(counts.last).to eq(counts.first)
  end

  it "does not run during actual payroll commit" do
    ensure_verified_test_tax_years(2026)
    period = create(:pay_period, :calculated, company: company, start_date: Date.new(2026, 1, 1),
      end_date: Date.new(2026, 1, 7), pay_date: Date.new(2026, 1, 8))
    employee = create(:employee, company: company)
    item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 15, hours_worked: 40)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    service = PayPeriodLifecycleService.new(pay_period: period, actor: actor)
    expect(described_class).not_to receive(:new)

    service.approve!
    service.commit!

    expect(period.reload).to be_committed
    expect(period.payroll_liability_postings.count).to eq(1)
    expect(item.reload.net_pay).to be_positive
  end
end
