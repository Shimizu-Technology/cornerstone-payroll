# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollCalculator do
  let!(:tax_table) { create(:tax_table) }
  let(:company) { create(:company) }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, company: company, department: department) }
  let(:pay_period) { create(:pay_period, company: company, pay_date: Date.new(2024, 1, 19)) }
  let(:payroll_item) { create(:payroll_item, employee: employee, pay_period: pay_period) }

  describe "pre-tax payroll field posting" do
    let(:attributes) do
      { payroll_item: payroll_item, label: "Medical Premium", kind: "deduction",
        tax_treatment: "pre_tax_deduction", category: "insurance", amount: 10,
        source: "manual", employee_paid: true, active: true }
    end
    let(:mirror_name) { "Payroll Field: Medical Premium (Pre Tax)" }

    it "raises before creating a mirror for a saved entry without a legacy definition" do
      persist_legacy_configuration(PayrollItemFieldEntry, **attributes)

      expect { described_class.for(employee, payroll_item.reload).calculate }
        .to raise_error(ArgumentError, /Medical Premium: Only retirement deductions/)
      expect(company.deduction_types.exists?(name: mirror_name)).to be(false)
      expect(payroll_item.payroll_item_deductions).to be_empty
    end

    it "reuses a legacy mirror for an entry whose definition was removed" do
      persist_legacy_configuration(PayrollItemFieldEntry, **attributes)
      mirror = persist_legacy_configuration(DeductionType, company: company, name: mirror_name,
        category: "pre_tax", sub_category: "insurance")

      expect { described_class.for(employee, payroll_item.reload).calculate }.not_to change(DeductionType, :count)
      expect(payroll_item.payroll_item_deductions.find { |row| row.deduction_type_id == mirror.id }).to have_attributes(amount: 10)
    end

    it "posts a legacy pre-tax benefit and reuses its mirror with the same payroll amounts" do
      field = persist_legacy_configuration(PayrollFieldDefinition, company: company,
        name: "Medical Premium", kind: "deduction", tax_treatment: "pre_tax_deduction",
        category: "insurance", active: true)
      payroll_item.payroll_item_field_entries.create!(**attributes, payroll_field_definition: field)

      described_class.for(employee, payroll_item.reload).calculate
      payroll_item.save!

      mirror = company.deduction_types.find_by!(name: mirror_name)
      expect(mirror).to have_attributes(category: "pre_tax", sub_category: "insurance")
      expect(payroll_item.payroll_item_deductions.find_by!(deduction_type_id: mirror.id)).to have_attributes(amount: 10)
      totals = payroll_item.attributes.slice("fit_taxable_wages", "withholding_tax", "social_security_tax",
        "medicare_tax", "total_deductions", "net_pay")

      expect { described_class.for(employee, payroll_item.reload).calculate }.not_to change(DeductionType, :count)
      expect(payroll_item.attributes.slice(*totals.keys)).to eq(totals)
    end
  end

  it "calculates identical payroll amounts before reading wage warnings and after recording a review" do
    pay_period.update!(pay_date: pay_period.end_date + 8.days)
    payroll_item.update!(pay_rate: 9.24, reported_tips: 100)
    calculate_totals = lambda do
      payroll_item.reload
      described_class.for(employee, payroll_item).calculate
      payroll_item.attributes.slice(*%w[
        gross_pay net_pay withholding_tax social_security_tax medicare_tax employer_social_security_tax
        employer_medicare_tax total_deductions
      ])
    end
    before_review = calculate_totals.call

    warnings = PayrollWageWarnings.new(pay_period)
    late_payday, minimum_wage = warnings.warnings
    expect(late_payday.fetch(:code)).to eq("late_payday")
    expect(minimum_wage.fetch(:code)).to eq("minimum_wage")
    expect(calculate_totals.call).to eq(before_review)

    reviews = [ late_payday, minimum_wage ].map do |warning|
      AuditLog.record!(actor: AuditActor.system_job("Synthetic review"), company_id: company.id,
        action: PayrollWageWarnings::REVIEW_ACTION, record_type: "pay_periods", record_id: pay_period.id,
        metadata: { warning_key: warning.fetch(:key), reason: "Record verified" })
    end
    expect(warnings.warnings(audit_logs: reviews)).to all(include(review: include(reason: "Record verified")))
    expect(calculate_totals.call).to eq(before_review)
  end

  describe "effective-dated W-4 elections" do
    let(:base_attributes) do
      {
        company: company,
        employee: employee,
        allowances: 0,
        additional_withholding: 0,
        w4_dependent_credit: 0,
        w4_step2_multiple_jobs: false,
        w4_step4a_other_income: 0,
        w4_step4b_deductions: 0,
        w4_form_version: 2020,
        source: "staff",
        reason: "Signed W-4"
      }
    end

    it "uses the election effective on the pay date and snapshots that version" do
      first = EmployeeW4Election.create!(
        **base_attributes,
        effective_on: Date.new(2024, 1, 1),
        w4_signed_on: Date.new(2023, 12, 20),
        w4_source_reference: "Signed source W4.pdf",
        filing_status: "single"
      )
      EmployeeW4Election.create!(
        **base_attributes,
        effective_on: Date.new(2024, 2, 1),
        filing_status: "married"
      )

      calculator = described_class.new(employee, payroll_item)

      expect(calculator.send(:employee_value, :filing_status)).to eq("single")
      calculator.send(:capture_calculation_context!)
      expect(payroll_item.calculation_context_snapshot.dig("employee", "filing_status")).to eq("single")
      expect(calculator.send(:employee_w4_snapshot).dig("w4", "election_id")).to eq(first.id)
      expect(calculator.send(:employee_w4_snapshot).dig("w4", "signed_on")).to eq("2023-12-20")
      expect(calculator.send(:employee_w4_snapshot).dig("w4", "source_reference")).to eq("Signed source W4.pdf")
      expect(payroll_item.calculation_context_snapshot.dig("employee", "w4_signed_on")).to eq("2023-12-20")
    end
    it "uses an effective election without a signature date when the association is loaded" do
      election = EmployeeW4Election.create!(
        **base_attributes.merge(additional_withholding: 15, reason: "Recorded W-4"),
        effective_on: Date.new(2024, 1, 1), w4_signed_on: nil, filing_status: "single"
      )
      employee.employee_w4_elections.load

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.additional_withholding).to eq(15)
      expect(payroll_item.tax_rule_snapshot.fetch("w4")).to include("election_id" => election.id, "signed_on" => nil)
    end

    context "when a June 1 election was signed June 10" do
      let(:pay_period) { create(:pay_period, company: company, pay_date: Date.new(2024, 6, 5)) }
      let!(:later_election) do
        election = EmployeeW4Election.create!(
          **base_attributes.merge(additional_withholding: 100),
          effective_on: Date.new(2024, 6, 10), w4_signed_on: Date.new(2024, 6, 10),
          filing_status: "married"
        )
        # Reproduce a record and its cache as saved before the date validation.
        without_w4_election_guard { election.update_columns(effective_on: Date.new(2024, 6, 1)) }
        employee.update_columns(election.profile_attributes)
        election
      end

      it "uses the earlier signed election for the June 5 paycheck" do
        earlier = EmployeeW4Election.create!(
          **base_attributes.merge(additional_withholding: 10),
          effective_on: Date.new(2024, 5, 1), w4_signed_on: Date.new(2024, 5, 1),
          filing_status: "single"
        )
        employee.employee_w4_elections.load

        described_class.for(employee, payroll_item).calculate

        expect(payroll_item.additional_withholding).to eq(10)
        expect(payroll_item.tax_rule_snapshot.dig("w4", "election_id")).to eq(earlier.id)
      end

      it "uses and snapshots default withholding when the only election was signed later" do
        described_class.for(employee, payroll_item).calculate

        expect(payroll_item.additional_withholding).to eq(0)
        expect(payroll_item.tax_rule_snapshot.fetch("w4")).to include(
          "election_id" => nil, "filing_status_entered" => "single", "signed_on" => nil
        )
        expect(payroll_item.calculation_context_snapshot.fetch("employee")).to include(
          "filing_status" => "single", "additional_withholding" => 0, "w4_signed_on" => nil
        )
      end
    end
  end

  describe "#find_or_create_employer_deduction_type" do
    it "reloads the existing deduction type when a concurrent create collides" do
      calculator = described_class.new(employee, payroll_item)
      label = "401(k) Employer Match"
      existing = DeductionType.create!(
        company: company,
        name: label,
        category: "employer_contribution",
        sub_category: "retirement",
        active: true
      )

      relation = company.deduction_types
      allow(payroll_item).to receive(:company).and_return(company)
      allow(company).to receive(:deduction_types).and_return(relation)
      allow(relation).to receive(:find_by).with(name: label, category: "employer_contribution").and_return(nil, existing)
      allow(relation).to receive(:find_by).with(name: label, category: "pre_tax", sub_category: "retirement").and_return(nil)
      allow(relation).to receive(:create!)
        .with(name: label, category: "employer_contribution", sub_category: "retirement")
        .and_raise(ActiveRecord::RecordNotUnique.new("duplicate key value"))

      result = calculator.send(:find_or_create_employer_deduction_type, label, sub_category: "retirement")

      expect(result).to eq(existing)
    end

    it "repairs a legacy pre-tax employer match deduction type" do
      calculator = described_class.new(employee, payroll_item)
      legacy = DeductionType.create!(
        company: company,
        name: "Roth 401(k) Employer Match",
        category: "pre_tax",
        sub_category: "retirement",
        active: true
      )

      result = calculator.send(:find_or_create_employer_deduction_type, legacy.name, sub_category: "retirement")

      expect(result.reload.category).to eq("employer_contribution")
    end

    it "does not mutate a same-name deduction type that is already assigned to employees" do
      calculator = described_class.new(employee, payroll_item)
      conflicting = DeductionType.create!(
        company: company,
        name: "401(k) Employer Match",
        category: "pre_tax",
        sub_category: "retirement",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: conflicting,
        amount: 10.00,
        is_percentage: false,
        active: true
      )

      expect {
        calculator.send(:find_or_create_employer_deduction_type, conflicting.name, sub_category: "retirement")
      }.to raise_error(ActiveRecord::RecordInvalid)

      expect(conflicting.reload.category).to eq("pre_tax")
    end
  end

  describe "#calculate" do
    let(:employee) do
      create(
        :employee,
        company: company,
        department: department,
        pay_rate: 10.0,
        additional_withholding: 15.0
      )
    end

    let(:payroll_item) do
      create(
        :payroll_item,
        employee: employee,
        pay_period: pay_period,
        pay_rate: 10.0,
        hours_worked: 100,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        reported_tips: 0,
        bonus: 0
      )
    end

    it "applies a one-time FIT adjustment on top of the normal W-4 calculation" do
      calculator = described_class.for(employee, payroll_item)

      calculator.calculate
      base_fit = payroll_item.withholding_tax

      payroll_item.withholding_tax_adjustment = -15.0
      calculator.calculate

      expect(payroll_item.withholding_tax).to eq(base_fit - 15.0)
    end

    it "does not use stored pay_rate as base pay for variable salary employees without an override" do
      variable_employee = create(
        :employee,
        company: company,
        department: department,
        employment_type: "salary",
        salary_type: "variable",
        pay_rate: 120_000.00,
        pay_frequency: "biweekly"
      )
      variable_item = create(
        :payroll_item,
        employee: variable_employee,
        pay_period: pay_period,
        employment_type: "salary",
        pay_rate: variable_employee.pay_rate,
        salary_override: nil,
        reported_tips: 331.93
      )

      described_class.for(variable_employee, variable_item).calculate

      expect(variable_item.gross_pay).to eq(331.93)
    end

    it "keeps legacy direct insurance deductions when an imported loan deduction is present" do
      payroll_item.import_source = "mosa_revel"
      payroll_item.loan_deduction = 200.0
      payroll_item.loan_payment = 200.0
      payroll_item.insurance_payment = 75.0
      payroll_item.withholding_tax = 10.0
      payroll_item.social_security_tax = 20.0
      payroll_item.medicare_tax = 5.0
      payroll_item.retirement_payment = 0.0
      payroll_item.roth_retirement_payment = 0.0
      payroll_item.payroll_item_deductions.clear

      described_class.new(employee, payroll_item).send(:calculate_totals)

      expect(payroll_item.total_deductions).to eq(310.0)
    end

    it "adds an imported direct loan to a separate itemized loan deduction" do
      loan_type = DeductionType.create!(
        company: company,
        name: "Loan",
        category: "post_tax",
        sub_category: "loan",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: loan_type,
        amount: BigDecimal("40"),
        is_percentage: false,
        active: true
      )
      payroll_item.import_source = "mosa_revel"
      payroll_item.loan_deduction = BigDecimal("200")

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.loan_payment).to eq(BigDecimal("240"))
      expect(payroll_item.total_deductions.to_d).to be >= BigDecimal("240")
      expect(payroll_item.payroll_item_deductions.find { |deduction| deduction.deduction_type&.loan? }.amount).to eq(BigDecimal("40"))
    end

    it "reduces a loan linked to an assigned payroll field when payroll is committed" do
      loan = EmployeeLoan.create!(
        employee: employee,
        company: company,
        name: "Verified balance",
        balance_as_of: pay_period.pay_date,
        original_amount: 500,
        current_balance: 500,
        payment_amount: 50,
        status: "active"
      )
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Employee loan payment",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "fixed",
        default_amount: 50
      )
      EmployeePayrollField.create!(
        employee: employee,
        employee_loan: loan,
        payroll_field_definition: field,
        amount: 50
      )

      calculator = described_class.for(employee, payroll_item)
      calculator.calculate
      payroll_item.save!
      calculator.apply_loan_payments!

      expect(loan.reload.current_balance).to eq(450)
      expect(loan.loan_transactions.payments.last).to have_attributes(
        amount: 50,
        payroll_item_id: payroll_item.id,
        source: "payroll"
      )
    end

    it "adds a manual paycheck loan deduction to a separately configured loan deduction" do
      loan_type = DeductionType.create!(
        company: company,
        name: "Manual loan test",
        category: "post_tax",
        sub_category: "loan",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: loan_type,
        amount: BigDecimal("40"),
        is_percentage: false,
        active: true
      )
      payroll_item.import_source = nil
      payroll_item.loan_deduction = BigDecimal("50")

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.loan_payment).to eq(BigDecimal("90"))
      expect(payroll_item.payroll_item_deductions.find { |deduction| deduction.deduction_type&.loan? }.amount).to eq(BigDecimal("40"))
      expect(payroll_item.total_deductions).to be >= BigDecimal("90")
    end

    it "applies recurring payroll adjustments according to their tax treatment" do
      payroll_item.payroll_adjustments = [
        { "label" => "Taxable Bonus", "amount" => 100.0, "treatment" => "taxable_addition", "active" => true },
        { "label" => "Mileage", "amount" => 25.0, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Approved Pre-Tax", "amount" => 40.0, "treatment" => "pre_tax_deduction", "active" => true },
        { "label" => "Rent Repayment", "amount" => 30.0, "treatment" => "post_tax_deduction", "active" => true }
      ]

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.gross_pay).to eq(1_100.0)
      expect(payroll_item.total_additions).to eq(125.0)
      expect(payroll_item.total_deductions).to be >= 70.0
      expect(payroll_item.payroll_item_earnings.map(&:label)).to include("Taxable Bonus", "Mileage")
    end

    it "ignores destroyed and pending-removal payroll fields in the loaded association" do
      entries = payroll_item.payroll_item_field_entries.load
      deduction = entries.create!(label: "Removed deduction", amount: BigDecimal("35.00"),
        kind: "deduction", tax_treatment: "post_tax_deduction", category: "other", source: "manual",
        employee_paid: true, metadata: { "uncapped_amount" => "35.00" })
      bonus = entries.create!(label: "Removed bonus", amount: BigDecimal("25.00"),
        kind: "addition", tax_treatment: "taxable_addition", category: "other", source: "manual",
        employee_paid: true)
      deduction.destroy!
      bonus.mark_for_destruction

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.gross_pay).to eq(BigDecimal("1000.00"))
      expect(payroll_item.payroll_item_earnings.map(&:label)).not_to include("Removed bonus")
      expect(payroll_item.payroll_item_deductions.map(&:label)).not_to include("Removed deduction")
    end

    it "snapshots assigned payroll fields into the payroll item and applies their tax treatment" do
      taxable_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Client Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "fixed",
        default_amount: 100.0
      )
      deduction_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Auto Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "fixed",
        default_amount: 75.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: taxable_field, amount: 125.0)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: deduction_field, amount: 80.0)

      described_class.for(employee, payroll_item).calculate

      entries = payroll_item.payroll_item_field_entries.map { |entry| [ entry.label, entry.amount.to_f ] }.to_h
      expect(entries).to include("Client Bonus" => 125.0, "Auto Loan" => 80.0)
      expect(payroll_item.gross_pay).to eq(1_125.0)
      expect(payroll_item.total_deductions.to_f).to be >= 80.0
      expect(payroll_item.payroll_item_earnings.map(&:label)).to include("Client Bonus")
    end

    it "applies employee-only and client-wide same-name fields once each on recalculation" do
      client_field = PayrollFieldDefinition.create!(
        company: company, name: "Loan", kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan"
      )
      personal_field = PayrollFieldDefinition.create!(
        company: company, owner_employee: employee, name: "Loan", kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan"
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: client_field, amount: 12)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: personal_field, amount: 7)

      2.times { described_class.for(employee, payroll_item).calculate }

      entries = payroll_item.payroll_item_field_entries.select(&:active?)
      expect(entries.map { |entry| [ entry.payroll_field_definition_id, entry.amount.to_f ] })
        .to contain_exactly([ client_field.id, 12.0 ], [ personal_field.id, 7.0 ])
      expect(payroll_item.post_tax_payroll_field_entries_total.to_f).to eq(19.0)
    end

    it "does not compound percentage-based taxable additions across recalculations" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Commission Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "percentage",
        default_percentage: 10.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, percentage: 10.0)

      3.times { described_class.for(employee, payroll_item).calculate }

      entry = payroll_item.payroll_item_field_entries.find { |candidate| candidate.label == "Commission Bonus" }
      expect(entry.amount.to_f).to eq(100.0)
      expect(payroll_item.gross_pay.to_f).to eq(1_100.0)
    end

    it "calculates percentage non-taxable additions against gross after taxable field additions" do
      taxable_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Commission Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "percentage",
        default_percentage: 10.0
      )
      non_taxable_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Mileage Allowance",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "reimbursement",
        amount_type: "percentage",
        default_percentage: 10.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: taxable_field, percentage: 10.0)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: non_taxable_field, percentage: 10.0)

      described_class.for(employee, payroll_item).calculate

      entries = payroll_item.payroll_item_field_entries.index_by(&:label)
      expect(entries["Commission Bonus"].amount.to_f).to eq(100.0)
      expect(entries["Mileage Allowance"].amount.to_f).to eq(110.0)
      expect(payroll_item.gross_pay.to_f).to eq(1_100.0)
    end

    it "calculates percentage deductions against gross after taxable field additions" do
      bonus_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Commission Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "percentage",
        default_percentage: 10.0
      )
      deduction_field = PayrollFieldDefinition.create!(
        company: company,
        name: "401(k)",
        kind: "deduction",
        tax_treatment: "pre_tax_deduction",
        category: "retirement",
        amount_type: "percentage",
        default_percentage: 10.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: bonus_field, percentage: 10.0)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: deduction_field, percentage: 10.0)

      described_class.for(employee, payroll_item).calculate

      entries = payroll_item.payroll_item_field_entries.index_by(&:label)
      expect(entries["Commission Bonus"].amount.to_f).to eq(100.0)
      expect(entries["401(k)"].amount.to_f).to eq(110.0)
      expect(payroll_item.gross_pay.to_f).to eq(1_100.0)
    end

    it "records salary and hourly payroll field deductions as itemized deduction rows" do
      pre_tax_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Field 401(k)",
        kind: "deduction",
        tax_treatment: "pre_tax_deduction",
        category: "retirement",
        amount_type: "fixed",
        default_amount: 40.0
      )
      post_tax_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Field Rent",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount_type: "fixed",
        default_amount: 25.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: pre_tax_field, amount: 40.0)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: post_tax_field, amount: 25.0)

      described_class.for(employee, payroll_item).calculate

      deductions = payroll_item.payroll_item_deductions.reject(&:employer_contribution?)
      expect(deductions.map(&:label)).to include("Field 401(k)", "Field Rent")
      expect(deductions.find { |deduction| deduction.label == "Field 401(k)" }.category).to eq("pre_tax")
      expect(deductions.find { |deduction| deduction.label == "Field Rent" }.category).to eq("post_tax")
      expect(deductions.sum { |deduction| deduction.label.in?([ "Field 401(k)", "Field Rent" ]) ? deduction.amount.to_f : 0.0 }).to eq(65.0)
    end

    it "recomputes default percentage payroll fields when pay changes before manual override" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "401(k)",
        kind: "deduction",
        tax_treatment: "pre_tax_deduction",
        category: "retirement",
        amount_type: "percentage",
        default_percentage: 5.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, percentage: 5.0)

      described_class.for(employee, payroll_item).calculate
      expect(payroll_item.payroll_item_field_entries.find { |entry| entry.label == "401(k)" }.amount.to_f).to eq(50.0)

      payroll_item.hours_worked = 80
      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.payroll_item_field_entries.find { |entry| entry.label == "401(k)" }.amount.to_f).to eq(40.0)
    end

    it "deactivates stale default field entries when an assignment is removed" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Stale Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "fixed",
        default_amount: 100.0
      )
      assignment = EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, amount: 100.0)

      described_class.for(employee, payroll_item).calculate
      entry = payroll_item.payroll_item_field_entries.find { |candidate| candidate.label == "Stale Bonus" }
      assignment.update!(active: false)

      described_class.for(employee, payroll_item).calculate

      expect(entry).not_to be_active
      expect(payroll_item.gross_pay.to_f).to eq(1_000.0)
    end

    it "preserves manually overridden field entries when the backing assignment is removed" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Manual Rent",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount_type: "fixed",
        default_amount: 100.0
      )
      assignment = EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, amount: 100.0)

      described_class.for(employee, payroll_item).calculate
      entry = payroll_item.payroll_item_field_entries.find { |candidate| candidate.label == "Manual Rent" }
      entry.assign_attributes(source: "manual", amount: 150.0)
      assignment.update!(active: false)

      described_class.for(employee, payroll_item).calculate

      expect(entry).to be_active
      expect(entry.amount.to_f).to eq(150.0)
      expect(payroll_item.total_deductions.to_f).to be >= 150.0
    end

    it "keeps a manually overridden loan field alongside a separate MoSa direct loan" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Manual Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "fixed",
        default_amount: BigDecimal("100")
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, amount: BigDecimal("100"))

      described_class.for(employee, payroll_item).calculate
      entry = payroll_item.payroll_item_field_entries.find { |candidate| candidate.label == "Manual Loan" }
      entry.assign_attributes(source: "manual", amount: BigDecimal("150"))
      payroll_item.import_source = "mosa_revel"
      payroll_item.loan_deduction = BigDecimal("200")

      described_class.for(employee, payroll_item).calculate

      expect(entry).to be_active
      expect(entry.amount.to_d).to eq(BigDecimal("150"))
      expect(payroll_item.loan_payment.to_d).to eq(BigDecimal("350"))
      expect(payroll_item.post_tax_payroll_field_entries_total).to eq(BigDecimal("150"))
    end

    it "adds newly assigned default payroll fields after another field was manually overridden" do
      rent_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Manual Rent",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount_type: "fixed",
        default_amount: 25.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: rent_field, amount: 25.0)

      described_class.for(employee, payroll_item).calculate
      rent_entry = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Manual Rent" }
      rent_entry.assign_attributes(source: "manual", amount: 30.0)

      phone_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Phone Allowance",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "phone",
        amount_type: "fixed",
        default_amount: 20.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: phone_field, amount: 20.0)

      described_class.for(employee, payroll_item).calculate

      phone_entry = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Phone Allowance" }
      expect(rent_entry.amount.to_f).to eq(30.0)
      expect(phone_entry).to be_present
      expect(phone_entry.amount.to_f).to eq(20.0)
      expect(phone_entry.source).to eq("employee_default")
    end

    it "refreshes untouched percentage fields after a different field is manually overridden" do
      fixed_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Manual Rent",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount_type: "fixed",
        default_amount: 25.0
      )
      percent_field = PayrollFieldDefinition.create!(
        company: company,
        name: "401(k)",
        kind: "deduction",
        tax_treatment: "pre_tax_deduction",
        category: "retirement",
        amount_type: "percentage",
        default_percentage: 10.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: fixed_field, amount: 25.0)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: percent_field, percentage: 10.0)

      described_class.for(employee, payroll_item).calculate
      fixed_entry = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Manual Rent" }
      fixed_entry.assign_attributes(source: "manual", amount: 30.0)

      payroll_item.hours_worked = 80
      described_class.for(employee, payroll_item).calculate

      percent_entry = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "401(k)" }
      expect(fixed_entry.amount.to_f).to eq(30.0)
      expect(percent_entry.amount.to_f).to eq(80.0)
    end

    it "restores manually overridden payroll field deductions after an insufficient-pay cap" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Manual Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "manual"
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, amount: 2_000.0)
      payroll_item.payroll_item_field_entries.build(
        payroll_field_definition: field,
        label: "Manual Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount: 2_000.0,
        source: "manual",
        employee_paid: true,
        active: true
      )

      described_class.for(employee, payroll_item).calculate
      capped_amount = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Manual Loan" }.amount.to_f
      expect(capped_amount).to be < 2_000.0

      payroll_item.hours_worked = 300
      described_class.for(employee, payroll_item).calculate

      restored = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Manual Loan" }
      expect(restored.amount.to_f).to eq(2_000.0)
      expect(restored.metadata).not_to have_key("uncapped_amount")
    end

    it "saves zero retirement contributions without claiming an available-pay reduction" do
      described_class.for(employee, payroll_item).calculate
      payroll_item.save!

      snapshot = payroll_item.reload.retirement_rule_snapshot
      expect(snapshot.fetch("requested").values.sum(&:to_d)).to eq(0)
      expect(snapshot.fetch("applied").values.sum(&:to_d)).to eq(0)
      expect(snapshot.fetch("explanations")).not_to include(/enough available pay/)
      expect(payroll_item.gross_pay).to eq(1_000)
      expect(payroll_item.retirement_payment).to eq(0)
      expect(payroll_item.roth_retirement_payment).to eq(0)
      expect(payroll_item.ytd_retirement).to eq(0)
      expect(payroll_item.ytd_roth_retirement).to eq(0)
      expect(payroll_item.net_pay).to eq(payroll_item.gross_pay - payroll_item.total_deductions)
    end

    it "updates retirement evidence when insufficient pay reduces the calculated election" do
      employee.employee_retirement_elections.create!(
        company: company,
        effective_on: pay_period.pay_date,
        participating: true,
        traditional_contribution_type: "fixed",
        traditional_amount: 2_000,
        source: "staff",
        reason: "Signed election"
      )

      described_class.for(employee, payroll_item).calculate

      applied = payroll_item.retirement_rule_snapshot.dig("applied", "traditional").to_d
      expect(applied).to eq(payroll_item.retirement_payment)
      expect(applied).to be < 2_000
      expect(payroll_item.retirement_rule_snapshot.fetch("explanations")).to include(/enough available pay/)
    end

    it "reconciles final pre-tax wages, matching, itemizations and snapshots after an available-pay reduction" do
      employee.update!(additional_withholding: 0, retirement_rate: 0)
      employee.employee_retirement_elections.create!(company: company, effective_on: pay_period.pay_date,
        participating: true, traditional_contribution_type: "fixed", traditional_amount: 1_000,
        employer_match_mode: "employee_deferral_percentage", employer_match_rate: 1,
        source: "staff", reason: "Synthetic signed election")
      employee.employee_retirement_year_inputs.create!(company: company, tax_year: pay_period.pay_date.year,
        eligible_compensation_before_system: 10_000, opening_balances_verified: true,
        source_reference: "Synthetic certified opening compensation", reason: "Verified test evidence")
      payroll_item.update!(withholding_tax_override: 47.50)
      described_class.for(employee, payroll_item).calculate
      expect(payroll_item.retirement_payment).to eq(876)
      expect(payroll_item.fit_taxable_wages).to eq(124)
      expect(payroll_item.employer_retirement_match).to eq(876)
      row = payroll_item.payroll_item_deductions.find(&:employer_contribution?)
      expect(row.amount).to eq(876)
      expect(payroll_item.retirement_rule_snapshot.dig("employer_match", "traditional")).to eq("876.0")
      expect(payroll_item.retirement_rule_snapshot["sources"].first["applied"]).to eq("876.0")
      expect(payroll_item.social_security_tax).to eq(62)
      expect(payroll_item.medicare_tax).to eq(14.50)
      expect(payroll_item.total_deductions).to eq(1_000)
      expect(payroll_item.net_pay).to eq(0)
    end

    it "recomputes actual withholding after pre-tax reductions while preserving already-paid tips" do
      employee.update!(additional_withholding: 0)
      employee.employee_retirement_elections.create!(company: company, effective_on: pay_period.pay_date,
        participating: true, traditional_contribution_type: "fixed", traditional_amount: 2_000,
        source: "staff", reason: "Synthetic signed election")
      payroll_item.update!(hours_worked: 40, reported_tips: 1_600, tips_paid_out: 1_600)
      calculator = described_class.for(employee, payroll_item)
      calculator.calculate
      expect(payroll_item.retirement_payment).to be_between(0, 247)
      expect(payroll_item.fit_taxable_wages).to eq(2_000 - payroll_item.retirement_payment)
      expected = calculator.send(:tax_calculator).calculate(gross_pay: 2_000, withholding_gross: payroll_item.fit_taxable_wages,
        reported_tips: 1_600, ytd_gross: 0, ytd_ss_tax: 0, ytd_ss_taxable_wages: 0, ytd_medicare_wages: 0)
      expect(payroll_item.withholding_tax).to eq(expected[:withholding])
      expect(payroll_item.withholding_tax).to be > 0
      expect(payroll_item.social_security_tax + payroll_item.medicare_tax).to eq(153)
      expect(payroll_item.tips_paid_out).to eq(1_600)
      expect(payroll_item.total_deductions).to eq(2_000)
      expect(payroll_item.net_pay).to eq(0)
    end

    it "recalculates withholding from final itemized pre-tax deductions without counting the field twice" do
      employee.update!(additional_withholding: 0)
      field = PayrollFieldDefinition.create!(company: company, name: "Synthetic 401(k)", kind: "deduction",
        tax_treatment: "pre_tax_deduction", category: "retirement", amount_type: "fixed", default_amount: 1_000,
        reporting_group: "401k_pre_tax")
      employee.employee_payroll_fields.create!(payroll_field_definition: field, amount: 1_000, active: true)
      payroll_item.update!(withholding_tax_override: 47.50)
      described_class.for(employee, payroll_item).calculate
      expect(PayrollRetirementTotals.for_item(payroll_item)[:retirement]).to eq(876)
      expect(payroll_item.fit_taxable_wages).to eq(124)
      expect(payroll_item.retirement_payment).to eq(0)
      expect(payroll_item.payroll_item_deductions.select(&:pre_tax?).sum(&:amount)).to eq(876)
      expect(payroll_item.total_deductions).to eq(1_000)
    end

    it "preserves a standalone same-name employer contribution through rows, reports, snapshots and payable liabilities" do
      employee.update!(additional_withholding: 0)
      type = company.deduction_types.create!(name: "401(k) Employer Match", category: "employer_contribution",
        sub_category: "retirement", reporting_group: "401k_pre_tax", active: true)
      employee.employee_deductions.create!(deduction_type: type, amount: 100, is_percentage: false, active: true)
      PayrollCalculator.for(employee, payroll_item).calculate
      payroll_item.save!
      row = payroll_item.payroll_item_deductions.find { |deduction| deduction.deduction_type_id == type.id }
      expect(payroll_item.employer_retirement_match).to eq(0)
      expect(row.amount).to eq(100)
      expect(payroll_item.retirement_rule_snapshot.dig("annual_additions", "current_employer")).to eq("100.0")
      expect(PayrollRetirementTotals.additions_for_item(payroll_item.reload)[:employer]).to eq(100)
      pay_period.update!(status: "committed", committed_at: Time.current)
      actor = create(:user, company: company, organization: company.organization)
      posting = PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: actor)
      expect(posting.entries.where(category: %w[retirement_employer roth_retirement_employer]).sum(:amount)).to eq(100)
    end

    it "preserves an opposite-bucket flexible contribution using the inactive built-in match label" do
      employee.update!(additional_withholding: 0)
      verify_synthetic_retirement_plan!(employee, pay_period.pay_date)
      field = create(:payroll_field_definition, company: company, name: "401(k) Employer Match",
        kind: "employer_contribution", tax_treatment: "employer_contribution", category: "retirement",
        reporting_group: "401k_after_tax", default_amount: 75)
      employee.employee_payroll_fields.create!(payroll_field_definition: field, amount: 75, active: true)
      PayrollCalculator.for(employee, payroll_item).calculate
      payroll_item.save!
      row = payroll_item.payroll_item_deductions.find(&:employer_contribution?)
      expect(row).to have_attributes(amount: 75.to_d, reporting_group: "401k_after_tax")
      expect(payroll_item.employer_retirement_match).to eq(0)
      expect(payroll_item.employer_roth_retirement_match).to eq(0)
      expect(payroll_item.retirement_rule_snapshot.dig("annual_additions", "current_employer")).to eq("75.0")
      expect(PayrollRetirementTotals.additions_for_item(payroll_item.reload)[:employer]).to eq(75)
      pay_period.update!(status: "committed", committed_at: Time.current)
      actor = create(:user, company: company, organization: company.organization)
      posting = PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: actor)
      expect(posting.entries.where(category: %w[retirement_employer roth_retirement_employer]).sum(:amount)).to eq(75)
    end

    it "deducts a MoSa direct loan and an independently assigned loan field" do
      loan_field = PayrollFieldDefinition.create!(
        company: company,
        name: "MoSa Auto Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "fixed",
        default_amount: BigDecimal("75")
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: loan_field, amount: BigDecimal("75"))
      payroll_item.import_source = "mosa_revel"
      payroll_item.loan_deduction = BigDecimal("200")

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.payroll_item_field_entries.map(&:label)).to include("MoSa Auto Loan")
      expect(payroll_item.loan_payment).to eq(BigDecimal("275"))
    end

    it "charges a separate $250 loan field in addition to a $300.00 direct loan" do
      loan_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan - Devon Holbrook",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "fixed",
        default_amount: BigDecimal("250")
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: loan_field, amount: BigDecimal("250"))

      described_class.for(employee, payroll_item).calculate
      without_direct_loan = payroll_item.net_pay.to_d

      payroll_item.loan_deduction = BigDecimal("300.00")
      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Loan - Devon Holbrook" }).to be_active
      expect(payroll_item.payroll_item_deductions.find { |deduction| deduction.label == "Loan - Devon Holbrook" }.amount).to eq(BigDecimal("250"))
      expect(payroll_item.loan_payment).to eq(BigDecimal("550.00"))
      expect(payroll_item.net_pay.to_d).to eq(without_direct_loan - BigDecimal("300.00"))
    end

    it "keeps a legacy $250 installment separate from a direct loan deduction" do
      payroll_item.payroll_adjustments = [
        { "label" => "Loan - Installment", "amount" => BigDecimal("250"),
          "treatment" => "post_tax_deduction", "active" => true }
      ]

      described_class.for(employee, payroll_item).calculate
      without_direct_loan = payroll_item.net_pay.to_d

      payroll_item.loan_deduction = BigDecimal("300.00")
      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.post_tax_payroll_adjustments_total).to eq(BigDecimal("250"))
      expect(payroll_item.loan_payment).to eq(BigDecimal("300.00"))
      expect(payroll_item.net_pay.to_d).to eq(without_direct_loan - BigDecimal("300.00"))
    end

    it "keeps the direct and named loan totals consistent when deductions are capped by available pay" do
      loan_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Separate loan installment",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "fixed",
        default_amount: BigDecimal("250")
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: loan_field, amount: BigDecimal("250"))
      payroll_item.loan_deduction = BigDecimal("2000")

      described_class.for(employee, payroll_item).calculate

      named_amount = payroll_item.payroll_item_deductions
        .select { |deduction| deduction.deduction_type&.loan? }
        .sum(0.to_d) { |deduction| deduction.amount.to_d }
      expect(payroll_item.loan_payment.to_d).to eq(payroll_item.loan_deduction.to_d + named_amount)
      expect(payroll_item.total_deductions.to_d).to be <= payroll_item.gross_pay.to_d
      expect(payroll_item.net_pay.to_d).to eq(BigDecimal("0"))
    end

    it "restores a manual direct loan after zero pay and a second partial-pay cap" do
      payroll_item.hours_worked = 0
      payroll_item.loan_deduction = 2_000
      described_class.for(employee, payroll_item).calculate
      payroll_item.save!
      expect(payroll_item.reload.loan_deduction).to eq(0)
      expect(payroll_item.requested_loan_deduction).to eq(2_000)

      payroll_item.hours_worked = 1
      described_class.for(employee, payroll_item).calculate
      payroll_item.save!
      expect(payroll_item.reload.loan_deduction).to be_between(0, 2_000).exclusive
      expect(payroll_item.net_pay).to eq(0)
      expect(payroll_item.requested_loan_deduction).to eq(2_000)

      payroll_item.hours_worked = 200
      payroll_item.pay_rate = 35
      described_class.for(employee, payroll_item).calculate
      expect(payroll_item.loan_deduction).to eq(2_000)
      expect(payroll_item.net_pay).to be_positive
    end

    it "preserves benefit sub-category for employer contribution payroll fields" do
      contribution_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Employer Wellness",
        kind: "employer_contribution",
        tax_treatment: "employer_contribution",
        category: "benefit",
        amount_type: "fixed",
        default_amount: 45.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: contribution_field, amount: 45.0)

      described_class.for(employee, payroll_item).calculate

      deduction = payroll_item.payroll_item_deductions.find { |item_deduction| item_deduction.label == "Employer Wellness" }
      expect(deduction.deduction_type.sub_category).to eq("benefit")
    end

    it "records employer contribution payroll fields separately from employee deductions" do
      contribution_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Employer Health",
        kind: "employer_contribution",
        tax_treatment: "employer_contribution",
        category: "insurance",
        amount_type: "fixed",
        default_amount: 50.0
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: contribution_field, amount: 60.0)

      described_class.for(employee, payroll_item).calculate

      contribution = payroll_item.payroll_item_field_entries.find { |entry| entry.label == "Employer Health" }
      expect(contribution).to be_employer_contribution
      deduction = payroll_item.payroll_item_deductions.find { |item_deduction| item_deduction.label == "Employer Health" }
      expect(deduction.deduction_type.sub_category).to eq("insurance")
      expect(payroll_item.payroll_item_deductions.select(&:employer_contribution?).map(&:label)).to include("Employer Health")
    end

    it "floors adjusted FIT at zero when the adjustment would make it negative" do
      payroll_item.withholding_tax_adjustment = -10_000

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.withholding_tax).to eq(0)
    end

    it "still honors a final FIT override when one is provided" do
      payroll_item.withholding_tax_adjustment = -15.0
      payroll_item.withholding_tax_override = 12.34

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.withholding_tax).to eq(12.34)
    end

    it "lets a payroll item override the employee's W-4 Step 4(c) amount for one pay period" do
      employee.employee_w4_elections.create!(
        **EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(additional_withholding: 12.50),
        company: company, effective_on: pay_period.pay_date, source: "staff", reason: "Synthetic W-4"
      )
      payroll_item.additional_withholding_override = 0

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.additional_withholding).to eq(0)
      expect(payroll_item.tax_rule_snapshot.dig("w4", "step4c_extra_withholding")).to eq(0.0)
      expect(payroll_item.tax_rule_snapshot.dig("w4", "step4c_configured_extra_withholding")).to eq(12.5)
      expect(payroll_item.tax_rule_snapshot.dig("w4", "step4c_override")).to eq(0.0)
    end

    it "does not let extra W-4 withholding create a negative normal paycheck" do
      employee.update!(additional_withholding: 66.0)
      payroll_item.update!(
        hours_worked: 0,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        custom_earnings: []
      )

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.gross_pay).to eq(0.0)
      expect(payroll_item.additional_withholding).to eq(0.0)
      expect(payroll_item.total_deductions).to eq(0.0)
      expect(payroll_item.net_pay).to eq(0.0)
    end

    it "reapplies W-4 extra withholding when hours arrive after a zero-pay calculation" do
      employee.employee_w4_elections.create!(
        **EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(additional_withholding: 66.0),
        company: company, effective_on: pay_period.pay_date, source: "staff", reason: "Synthetic W-4"
      )
      payroll_item.update!(
        hours_worked: 0,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        custom_earnings: []
      )

      described_class.for(employee, payroll_item).calculate
      payroll_item.save!
      expect(payroll_item.reload.additional_withholding).to eq(0.0)

      payroll_item.update!(hours_worked: 10)
      described_class.for(employee.reload, payroll_item.reload).calculate

      expect(payroll_item.additional_withholding).to eq(66.0)
      expect(payroll_item.total_deductions).to be >= 66.0
      expect(payroll_item.net_pay).to be >= 0.0
    end

    it "blocks rather than reducing mandatory withholding when cash is insufficient" do
      payroll_item.update!(
        hours_worked: 1,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        withholding_tax_override: 250.0,
        custom_deductions: [
          { "label" => "Cash Advance", "amount" => 75.0 }
        ]
      )

      expect { described_class.for(employee, payroll_item).calculate }.to raise_error(ArgumentError, /Mandatory taxes/)
      expect(payroll_item.withholding_tax).to eq(250)
      expect(payroll_item.custom_deductions_total).to eq(0)
    end

    it "removes itemized deduction rows that are capped to zero on recalculation" do
      employee.update!(additional_withholding: 0)
      deduction_type = DeductionType.create!(
        company: company,
        name: "Cash Advance",
        category: "post_tax",
        sub_category: "other",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: deduction_type,
        amount: 75.0,
        is_percentage: false,
        active: true
      )
      payroll_item.update!(
        hours_worked: 1,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        withholding_tax_override: 9.23,
        custom_deductions: []
      )

      payroll_item.calculate!
      expect(payroll_item.reload.payroll_item_deductions).to be_empty
      expect(payroll_item.loan_payment).to eq(0.0)
      expect(payroll_item.insurance_payment).to eq(0.0)

      payroll_item.calculate!
      expect(payroll_item.reload.payroll_item_deductions).to be_empty
      expect(payroll_item.loan_payment).to eq(0.0)
      expect(payroll_item.insurance_payment).to eq(0.0)
    end

    it "zeros loan and insurance mirrors when capped itemized deductions are removed" do
      employee.update!(additional_withholding: 0)
      loan_type = DeductionType.create!(
        company: company,
        name: "Employee Loan",
        category: "post_tax",
        sub_category: "loan",
        active: true
      )
      insurance_type = DeductionType.create!(
        company: company,
        name: "Medical Insurance",
        category: "post_tax",
        sub_category: "insurance",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: loan_type,
        amount: 75.0,
        is_percentage: false,
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: insurance_type,
        amount: 75.0,
        is_percentage: false,
        active: true
      )
      payroll_item.update!(
        hours_worked: 1,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        withholding_tax_override: 9.23,
        custom_deductions: []
      )

      payroll_item.calculate!

      expect(payroll_item.reload.payroll_item_deductions).to be_empty
      expect(payroll_item.loan_payment).to eq(0.0)
      expect(payroll_item.insurance_payment).to eq(0.0)
      expect(payroll_item.total_deductions).to eq(payroll_item.gross_pay)
      expect(payroll_item.net_pay).to eq(0.0)
    end

    it "does not use employer contribution records to absorb employee deduction excess" do
      employee.update!(
        additional_withholding: 0,
        employer_retirement_match_rate: 0.5
      )
      loan_type = DeductionType.create!(
        company: company,
        name: "Employee Loan",
        category: "post_tax",
        sub_category: "loan",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: loan_type,
        amount: 75.0,
        is_percentage: false,
        active: true
      )
      payroll_item.update!(
        hours_worked: 10,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        withholding_tax_override: 92.35,
        custom_deductions: []
      )

      payroll_item.calculate!

      employer_match = payroll_item.payroll_item_deductions.find(&:employer_contribution?)
      expect(employer_match.amount).to eq(50.0)
      expect(payroll_item.loan_payment).to eq(0.0)
      expect(payroll_item.withholding_tax).to eq(92.35)
      expect(payroll_item.total_deductions).to eq(payroll_item.gross_pay)
      expect(payroll_item.net_pay).to eq(0.0)
    end

    it "preserves import-sourced loan mirrors when there are no itemized deductions" do
      employee.update!(additional_withholding: 0)
      payroll_item.update!(
        hours_worked: 10,
        overtime_hours: 0,
        holiday_hours: 0,
        pto_hours: 0,
        bonus: 0,
        reported_tips: 0,
        withholding_tax_override: 62.35,
        loan_deduction: 30.0,
        loan_payment: 30.0,
        import_source: "mosa_revel",
        custom_deductions: []
      )

      payroll_item.calculate!

      expect(payroll_item.reload.payroll_item_deductions).to be_empty
      expect(payroll_item.loan_payment).to eq(30.0)
      expect(payroll_item.withholding_tax).to eq(62.35)
      expect(payroll_item.total_deductions).to eq(payroll_item.gross_pay)
      expect(payroll_item.net_pay).to eq(0.0)
    end

    it "promotes tips paid out into reported tips before calculating taxable gross" do
      payroll_item.reported_tips = 0.0
      payroll_item.tips_paid_out = 50.0

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.reported_tips).to eq(50.0)
      expect(payroll_item.gross_pay).to eq(1050.0)
      expect(payroll_item.total_additions).to eq(50.0)
      expect(payroll_item.total_deductions).to eq(
        payroll_item.withholding_tax +
        payroll_item.additional_withholding +
        payroll_item.social_security_tax +
        payroll_item.medicare_tax +
        50.0
      )
      expect(payroll_item.net_pay).to eq(payroll_item.gross_pay - payroll_item.total_deductions)
    end

    it "does not double-count tips paid out when reported tips already include them" do
      payroll_item.reported_tips = 80.0
      payroll_item.tips_paid_out = 50.0

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.reported_tips).to eq(80.0)
      expect(payroll_item.gross_pay).to eq(1080.0)
    end

    it "treats custom deductions as post-tax check reductions" do
      payroll_item.custom_deductions = [
        { "label" => "Cash Advance", "amount" => 75.0 }
      ]

      described_class.for(employee, payroll_item).calculate

      expect(payroll_item.gross_pay).to eq(1000.0)
      expect(payroll_item.total_deductions).to eq(
        payroll_item.withholding_tax +
        payroll_item.additional_withholding +
        payroll_item.social_security_tax +
        payroll_item.medicare_tax +
        75.0
      )
      expect(payroll_item.net_pay).to eq(payroll_item.gross_pay - payroll_item.total_deductions)
    end
  end
end
