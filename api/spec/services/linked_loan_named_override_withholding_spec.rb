# frozen_string_literal: true

require "rails_helper"

# A worksheet amount (named_loan_payments) for a loan linked to a payroll field
# suppresses the field's mirror and is withheld once, as the loan's own row,
# on W-2 and contractor paychecks alike. An explicit $0 skips the loan, and no
# override withholds the field's default. PayrollLoanConfigurationGuard reads
# an explicit $0 in the linked manual field the same way, so a direct amount
# beside it is not refused.
RSpec.describe "Named override on a field-linked every-payday loan" do
  let!(:tax_table) { create(:tax_table) }
  let(:company) { create(:company) }
  let(:admin) { create(:user, company: company, role: "admin") }
  let(:period) { create(:pay_period, company: company) }
  let(:field) do
    create(:payroll_field_definition, company: company, name: "Company Advance", kind: "deduction", category: "loan",
      tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100)
  end

  def loan_for!(employee)
    loan = EmployeeLoan.create!(employee: employee, company: company, name: "Truck loan", original_amount: 1_000,
      current_balance: 1_000, opening_balance: 1_000, balance_as_of: period.pay_date, payment_amount: 100,
      first_deduction_date: period.pay_date, status: "active")
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 100, active: true)
    loan
  end

  def override!(item, loan, amount)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { "mode" => "override", "amount" => amount } })
    item.save!
  end

  def calculate!(item)
    item.calculate!
    item.reload
  end

  def commit!(item)
    period.update!(status: "approved")
    PayPeriodLifecycleService.new(pay_period: period.reload, actor: admin).commit!
    item.reload
  end

  def loan_rows(item, loan)
    item.payroll_item_deductions.reload.select { |row| row.employee_loan_id == loan.id }.map { |row| [ row.label, row.amount.to_d ] }
  end

  def expect_withheld!(item, loan, rows:, loan_payment:)
    expect(loan_rows(item, loan)).to eq(rows)
    expect(item.loan_payment.to_d).to eq(loan_payment.to_d)
    net = item.net_pay.to_d
    commit!(item)
    expect(item.net_pay.to_d).to eq(net)
    expect(loan.reload.current_balance.to_d).to eq(1_000 - loan_payment.to_d)
    expect(loan.loan_transactions.where(payroll_item_id: item.id).sum(:amount).abs.to_d).to eq(loan_payment.to_d)
  end

  {
    "contractor" => [ -> { create(:employee, :contractor, company: company, first_name: "Reed", last_name: "Sample") }, { employment_type: "contractor", salary_override: 2_000 } ],
    "W-2 employee" => [ -> { create(:employee, company: company, first_name: "Riley", last_name: "Cruz") }, { hours_worked: 80 } ]
  }.each do |kind, (build_employee, pay)|
    context "on a #{kind} paycheck" do
      let(:employee) { instance_exec(&build_employee) }
      let(:item) { create(:payroll_item, employee: employee, company: company, pay_period: period, **pay) }
      let!(:loan) { loan_for!(employee) }

      it "withholds an override set before the first calculation once, as the loan's row" do
        override!(item, loan, 40)
        calculate!(item)

        expect_withheld!(item, loan, rows: [ [ "Truck loan", 40.to_d ] ], loan_payment: 40)
      end

      it "withholds an override set after a default calculation once, and moves the balance by it" do
        calculate!(item)
        expect(loan_rows(item, loan)).to eq([ [ "Company Advance", 100.to_d ] ])

        override!(item, loan, 40)
        calculate!(item)

        expect_withheld!(item, loan, rows: [ [ "Truck loan", 40.to_d ] ], loan_payment: 40)
      end

      it "skips the loan for an explicit $0 override" do
        calculate!(item)
        override!(item, loan, 0)
        calculate!(item)

        expect_withheld!(item, loan, rows: [], loan_payment: 0)
      end

      it "withholds the field's default without an override" do
        calculate!(item)

        expect_withheld!(item, loan, rows: [ [ "Company Advance", 100.to_d ] ], loan_payment: 100)
      end

      it "accepts an explicit $0 in the linked manual field beside a direct amount" do
        item.update!(loan_deduction: 25)
        item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name, kind: field.kind,
          tax_treatment: field.tax_treatment, category: field.category, reporting_group: field.reporting_group,
          amount: 0, employee_paid: true, active: true, source: "manual")
        calculate!(item)

        expect(loan_rows(item, loan)).to eq([])
        expect(item.loan_payment.to_d).to eq(25)
        commit!(item)
        expect(loan.reload.current_balance.to_d).to eq(1_000)
      end
    end
  end
end
