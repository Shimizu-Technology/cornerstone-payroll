# frozen_string_literal: true

require "rails_helper"

# The net-pay floor caps a named loan repayment to the pay that is left. An
# expired field assignment linked to the same loan leaves a $0 field entry that
# carries the loan's ID; capping must not copy that $0 onto the loan's row.
RSpec.describe "Net-pay floor with a named loan and an expired linked field" do
  let!(:tax_table) { create(:tax_table) }
  let(:company) { create(:company) }
  let(:period) { create(:pay_period, company: company) }
  let(:field) do
    create(:payroll_field_definition, company: company, name: "Company Advance", kind: "deduction", category: "loan",
      tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100)
  end
  let(:loan_type) { DeductionType.create!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan") }

  def tracked_loan!(employee, balance: 1_000)
    loan = EmployeeLoan.create!(employee: employee, company: company, name: "Truck loan", original_amount: balance,
      current_balance: balance, opening_balance: balance, balance_as_of: period.pay_date, payment_amount: 100,
      first_deduction_date: period.pay_date, status: "active")
    # A hybrid loan: its field schedule has ended, and a legacy deduction
    # added to the loan later keeps it due on this pay date.
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 100,
      active: true, start_date: period.pay_date - 60, end_date: period.pay_date - 1)
    loan.update!(deduction_type: loan_type)
    employee.employee_deductions.create!(deduction_type: loan_type, amount: 100, active: true)
    loan
  end

  def manual_field_entry!(item)
    item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name, kind: field.kind,
      tax_treatment: field.tax_treatment, category: field.category, reporting_group: field.reporting_group,
      amount: 100, employee_paid: true, active: true, source: "manual")
  end

  def override!(item, loan, amount)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { "mode" => "override", "amount" => amount } })
    item.save!
  end

  def loan_rows(item, loan)
    item.payroll_item_deductions.reload.select { |row| row.employee_loan_id == loan.id }.map(&:amount).map(&:to_d)
  end

  def taxes(item)
    %i[withholding_tax social_security_tax medicare_tax additional_withholding].sum { |field| item.public_send(field).to_d }
  end

  {
    "contractor" => [ -> { create(:employee, :contractor, company: company, first_name: "Reed", last_name: "Sample") },
      { employment_type: "contractor", salary_override: 120 } ],
    "W-2 employee" => [ -> { create(:employee, company: company, first_name: "Riley", last_name: "Cruz") },
      { hours_worked: 8 } ]
  }.each do |kind, (build_employee, pay)|
    context "on a #{kind} paycheck" do
      let(:employee) { instance_exec(&build_employee) }
      let(:item) { create(:payroll_item, employee: employee, company: company, pay_period: period, **pay) }

      # Contractor paychecks post a named repayment row once #1134 lands; until
      # then main withholds nothing for the override, so there is no row to cap.
      before do
        if kind == "contractor" && !ContractorPayrollCalculator.private_method_defined?(:apply_contractor_named_loan_repayments!)
          skip "needs contractor named loan repayments (#1134)"
        end
      end

      it "caps an override above the available pay to that pay instead of wiping it" do
        loan = tracked_loan!(employee)
        manual_field_entry!(item)
        override!(item, loan, 200)

        item.calculate!
        item.reload

        expect(item.gross_pay.to_d).to eq(120)
        available = 120.to_d - taxes(item)
        expect(available).to be_positive
        expect(loan_rows(item, loan)).to eq([ available ])
        expect(item.loan_payment.to_d).to eq(available)
        expect(item.net_pay.to_d).to eq(0)
        expect(item.payroll_item_field_entries.find_by(payroll_field_definition: field).amount.to_d).to eq(0)
      end

      it "leaves an override that fits the available pay unchanged" do
        loan = tracked_loan!(employee)
        manual_field_entry!(item)
        override!(item, loan, 50)

        item.calculate!
        item.reload

        expect(loan_rows(item, loan)).to eq([ 50.to_d ])
        expect(item.net_pay.to_d).to eq(120.to_d - taxes(item) - 50)
      end

      it "caps an independent field deduction first and leaves the loan row whole" do
        loan = tracked_loan!(employee)
        manual_field_entry!(item)
        uniform = create(:payroll_field_definition, company: company, name: "Uniform", kind: "deduction", category: "other",
          tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 30)
        item.payroll_item_field_entries.create!(payroll_field_definition: uniform, label: uniform.name, kind: uniform.kind,
          tax_treatment: uniform.tax_treatment, category: uniform.category, reporting_group: uniform.reporting_group,
          amount: 30, employee_paid: true, active: true, source: "manual")
        override!(item, loan, 100)

        item.calculate!
        item.reload

        available = 120.to_d - taxes(item)
        expect(loan_rows(item, loan)).to eq([ 100.to_d ])
        uniform_rows = item.payroll_item_deductions.reject(&:employee_loan_id).map(&:amount).map(&:to_d)
        expect(uniform_rows).to eq([ available - 100 ])
        expect(item.net_pay.to_d).to eq(0)
      end

      it "caps an override above the loan balance to the balance, then to the available pay" do
        loan = tracked_loan!(employee, balance: 90)
        manual_field_entry!(item)
        override!(item, loan, 200)

        item.calculate!
        item.reload

        expected = [ 90.to_d, 120.to_d - taxes(item) ].min
        expect(loan_rows(item, loan)).to eq([ expected ])
        expect(item.net_pay.to_d).to eq(120.to_d - taxes(item) - expected)
      end
    end
  end
end
