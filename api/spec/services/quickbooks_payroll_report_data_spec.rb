# frozen_string_literal: true

require "rails_helper"

RSpec.describe QuickbooksPayrollReportData do
  it "exports direct and named loan deductions as separate entries" do
    company = create(:company)
    employee = create(:employee, company: company)
    pay_period = create(:pay_period, :committed, company: company)
    item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company,
      loan_deduction: BigDecimal("300.00"), loan_payment: BigDecimal("550.00"))
    field = PayrollFieldDefinition.create!(company: company, name: "Loan - Devon Holbrook",
      kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
    item.payroll_item_field_entries.create!(payroll_field_definition: field,
      label: field.name, kind: "deduction", tax_treatment: "post_tax_deduction",
      category: "loan", amount: BigDecimal("250"), source: "employee_default")

    entries = described_class.new(pay_period).deduction_contribution_entries_for_item(item)

    expect(entries).to include(have_attributes(description: "Loan", employee_amount: BigDecimal("300.00")))
    expect(entries).to include(have_attributes(description: "Loan - Devon Holbrook", employee_amount: BigDecimal("250")))
  end

  describe "an employer match saved both on the paycheck and as its own row" do
    let(:company) { create(:company) }
    let(:pay_period) { create(:pay_period, :committed, company: company) }
    let(:match_type) { company.deduction_types.create!(name: "401(k) Employer Match", category: "employer_contribution", sub_category: "retirement") }
    let(:item) do
      create(:payroll_item, pay_period: pay_period, employee: create(:employee, company: company), company: company,
        gross_pay: 1_000, employer_social_security_tax: 62, employer_medicare_tax: 14.50, employer_retirement_match: 50).tap do |saved|
        saved.payroll_item_deductions.create!(deduction_type: match_type, label: match_type.name, category: match_type.category, amount: 50)
      end
    end

    def listed_contributions(data)
      data.deduction_contribution_entries_for_item(item).sum(0.to_d) { |entry| entry.company_amount.to_d }
    end

    it "lists and counts a match that is its own assignment, so the parts add up to the total" do
      item.update_columns(calculation_context_snapshot: { "employee_deductions" => [ { "deduction_type" => { "id" => match_type.id } } ] })
      item.reload
      data = described_class.new(pay_period)

      expect(listed_contributions(data)).to eq(100)
      expect(data.total_payroll_cost(item)).to eq(BigDecimal("1176.50"))
    end

    it "adds up the listed parts when an old match row's history is unclear, and stops outside reports" do
      item.reload
      data = described_class.new(pay_period)

      expect(listed_contributions(data)).to eq(50)
      expect(data.total_payroll_cost(item)).to eq(BigDecimal("1126.50"))
      expect { described_class.new(pay_period, for_reporting: false).total_payroll_cost(item) }
        .to raise_error(PayrollComponentMirrors::AmbiguousHistoryError)
    end
  end

  it "uses explicit payroll field reporting groups for 401(k) retirement sections" do
    company = create(:company)
    employee = create(:employee, company: company)
    pay_period = create(:pay_period, :committed, company: company)
    payroll_item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company)
    field = PayrollFieldDefinition.create!(
      company: company,
      name: "Owner 401(k)",
      kind: "deduction",
      tax_treatment: "pre_tax_deduction",
      category: "retirement",
      reporting_group: PayrollReportingGroups::GROUP_401K_PRE_TAX,
      amount_type: "fixed"
    )
    payroll_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Owner 401(k)",
      kind: "deduction",
      tax_treatment: "pre_tax_deduction",
      category: "retirement",
      reporting_group: field.reporting_group,
      amount: 100.00,
      source: "manual"
    )

    row = described_class.new(pay_period).retirement_rows.find { |candidate| candidate.employee_name == described_class.new(pay_period).qb_employee_name(employee) }

    expect(row.group).to eq(PayrollReportingGroups::GROUP_401K_PRE_TAX)
    expect(row.employee_amount).to eq(100.00)
  end

  it "keeps Roth 401(k) deductions in after-tax columns without reducing adjusted gross" do
    company = create(:company)
    employee = create(:employee, company: company)
    pay_period = create(:pay_period, :committed, company: company)
    payroll_item = create(
      :payroll_item,
      pay_period: pay_period,
      employee: employee,
      company: company,
      gross_pay: 1_000.00,
      net_pay: 900.00
    )
    field = PayrollFieldDefinition.create!(
      company: company,
      name: "Roth 401(k)",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "retirement",
      reporting_group: PayrollReportingGroups::GROUP_401K_AFTER_TAX,
      amount_type: "fixed"
    )
    payroll_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Roth 401(k)",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "retirement",
      reporting_group: field.reporting_group,
      amount: 100.00,
      source: "manual"
    )

    data = described_class.new(pay_period)
    entry = data.deduction_contribution_entries.find { |candidate| candidate.reporting_group == PayrollReportingGroups::GROUP_401K_AFTER_TAX }

    expect(data.employee_adjusted_gross(payroll_item)).to eq(1_000.00)
    expect(data.pre_tax_retirement_deduction_lines_for(payroll_item)).to be_empty
    expect(data.employee_after_tax_total(payroll_item)).to eq(100.00)
    expect(entry.description).to eq("Roth 401(k)")
    expect(entry.type).to eq("Roth 401(k)")
  end

  it "does not double count employer-contribution payroll field entries mirrored as deductions" do
    company = create(:company)
    employee = create(:employee, company: company)
    pay_period = create(:pay_period, :committed, company: company)
    payroll_item = create(
      :payroll_item,
      pay_period: pay_period,
      employee: employee,
      company: company,
      gross_pay: 1_000.00,
      net_pay: 1_000.00
    )
    field = PayrollFieldDefinition.create!(
      company: company,
      name: "Roth 401(k) Match",
      kind: "employer_contribution",
      tax_treatment: "employer_contribution",
      category: "retirement",
      reporting_group: PayrollReportingGroups::GROUP_401K_AFTER_TAX,
      amount_type: "fixed"
    )
    payroll_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Roth 401(k) Match",
      kind: "employer_contribution",
      tax_treatment: "employer_contribution",
      category: "retirement",
      reporting_group: field.reporting_group,
      amount: 50.00,
      source: "manual"
    )
    deduction_type = DeductionType.create!(
      company: company,
      name: "Roth 401(k) Match",
      category: "employer_contribution",
      sub_category: "retirement",
      reporting_group: field.reporting_group
    )
    payroll_item.payroll_item_deductions.create!(
      deduction_type: deduction_type,
      amount: 50.00,
      category: "employer_contribution",
      label: "Roth 401(k) Match",
      reporting_group: field.reporting_group
    )

    mirror_entry = payroll_item.payroll_item_field_entries.sole
    PayrollComponentMirrors.record!(mirror_entry, payroll_item.payroll_item_deductions.sole)
    mirror_entry.save!

    data = described_class.new(pay_period)
    entry = data.aggregate_deduction_contribution_rows.find { |candidate| candidate.reporting_group == PayrollReportingGroups::GROUP_401K_AFTER_TAX }
    retirement_row = data.retirement_rows.find { |candidate| candidate.group == PayrollReportingGroups::GROUP_401K_AFTER_TAX }

    expect(entry.company_amount).to eq(50.00)
    expect(data.employer_contribution_total(payroll_item)).to eq(50.00)
    expect(data.total_payroll_cost(payroll_item)).to eq(1_050.00)
    expect(retirement_row.company_amount).to eq(50.00)
  end

  it "does not classify an arbitrary payroll field as 401(k) without retirement context or report group" do
    company = create(:company)
    employee = create(:employee, company: company)
    pay_period = create(:pay_period, :committed, company: company)
    payroll_item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company)
    field = PayrollFieldDefinition.create!(
      company: company,
      name: "Uniform Repayment",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "other",
      amount_type: "fixed"
    )
    payroll_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Uniform Repayment",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "other",
      amount: 25.00,
      source: "manual"
    )

    data = described_class.new(pay_period)
    entry = data.deduction_contribution_entries.find { |candidate| candidate.description == "Uniform Repayment" }

    expect(entry.reporting_group).to be_nil
    expect(data.retirement_rows).to be_empty
  end

  describe "snapshotted payroll adjustments" do
    let(:company) { create(:company) }
    let(:employee) { create(:employee, company: company) }
    let(:pay_period) { create(:pay_period, :committed, company: company) }
    let!(:payroll_item) do
      create(
        :payroll_item,
        company: company,
        employee: employee,
        pay_period: pay_period,
        gross_pay: 1_100,
        total_deductions: 180,
        net_pay: 920,
        payroll_adjustments: [
          { "label" => "Shift premium", "amount" => 100, "treatment" => "taxable_addition" },
          { "label" => "Mileage", "amount" => 20, "treatment" => "non_taxable_addition" },
          { "label" => "Medical premium", "amount" => 30, "treatment" => "pre_tax_deduction" },
          { "label" => "Employee loan", "amount" => 50, "treatment" => "post_tax_deduction" }
        ],
        custom_columns_data: {
          PayrollItem::PAYROLL_ADJUSTMENTS_SOURCE_KEY => PayrollItem::MANUAL_ADJUSTMENTS_SOURCE,
          "payroll_adjustments_overridden" => true
        }
      )
    end

    subject(:report) { described_class.new(pay_period) }

    it "discloses every applied adjustment exactly once in its accounting bucket" do
      expect(report.earnings_lines_for(payroll_item).count { |line| line.label == "Shift premium" && line.amount == 100 }).to eq(1)
      expect(report.other_pay_lines_for(payroll_item).count { |line| line.label == "Mileage" && line.amount == 20 }).to eq(1)
      expect(report.pre_tax_retirement_deduction_lines_for(payroll_item).count { |line| line.label == "Medical premium" && line.amount == 30 }).to eq(1)
      expect(report.after_tax_deduction_lines_for(payroll_item).count { |line| line.label == "Employee loan" && line.amount == 50 }).to eq(1)
    end

    it "reconciles disclosure totals with the payroll item treatment totals" do
      disclosure = PayrollAdjustmentDisclosure.new([ payroll_item ])

      expect(disclosure.treatment_totals).to eq(
        "taxable_addition" => payroll_item.taxable_payroll_adjustments_total,
        "non_taxable_addition" => payroll_item.non_taxable_payroll_adjustments_total,
        "pre_tax_deduction" => payroll_item.pre_tax_payroll_adjustments_total,
        "post_tax_deduction" => payroll_item.post_tax_payroll_adjustments_total
      )
    end

    it "identifies manual deductions in the deductions and contributions report" do
      entry = report.deduction_contribution_entries_for_item(payroll_item).find do |row|
        row.description == "Employee loan"
      end

      expect(entry).to have_attributes(
        type: "Manual pay-period adjustment",
        source: "manual",
        bucket: "post_tax",
        employee_amount: 50.0
      )
    end

    it "labels an unmarked legacy adjustment in the accounting report" do
      legacy_employee = create(:employee, company: company)
      legacy_item = create(
        :payroll_item,
        company: company,
        employee: legacy_employee,
        pay_period: pay_period,
        payroll_adjustments: [
          { "label" => "Legacy loan", "amount" => 15, "treatment" => "post_tax_deduction" }
        ]
      )

      entry = report.deduction_contribution_entries_for_item(legacy_item).find do |row|
        row.description == "Legacy loan"
      end

      expect(entry).to have_attributes(
        type: "Payroll adjustment (legacy snapshot)",
        source: "legacy_snapshot",
        employee_amount: 15.0
      )
    end
  end
end
