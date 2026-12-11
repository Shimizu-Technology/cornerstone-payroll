# frozen_string_literal: true

require "rails_helper"

# Issue #1119. The net-pay floor cuts itemized deductions before the direct
# worksheet loan amount. When it cuts an every-payday loan to $0 on a paycheck
# that also has a direct loan_deduction, the loan's row is gone. The commit
# guard must read that as a floor cut, not as a due payment the direct amount
# silently replaced.
RSpec.describe "Net-pay floor cuts a named loan to $0 next to a direct loan amount" do
  let!(:tax_table) { create(:tax_table) }
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:employee) { create(:employee, company: company, first_name: "Riley", last_name: "Cruz") }
  let(:period) { create(:pay_period, company: company) }
  let(:item) { create(:payroll_item, employee: employee, company: company, pay_period: period, hours_worked: 8) }
  let(:loan_type) { DeductionType.create!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan") }
  let(:loan) do
    EmployeeLoan.create!(employee: employee, company: company, name: "Truck loan", original_amount: 500,
      current_balance: 500, opening_balance: 500, balance_as_of: period.pay_date, payment_amount: 50,
      first_deduction_date: period.pay_date, status: "active")
  end

  def recurring_deduction!
    loan.update!(deduction_type: loan_type)
    employee.employee_deductions.create!(deduction_type: loan_type, amount: 50, active: true)
  end

  def linked_field!
    field = create(:payroll_field_definition, company: company, name: "Truck loan field", kind: "deduction", category: "loan",
      tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 50, show_in_payroll_grid: true)
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 50, active: true)
  end

  def named_override!
    recurring_deduction!
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { "mode" => "override", "amount" => 50 } })
    item.save!
  end

  def loan_rows(payroll_item)
    payroll_item.payroll_item_deductions.reload.select { |row| row.employee_loan_id == loan.id }
  end

  def commit!(pay_period)
    pay_period.update!(status: "approved")
    PayPeriodLifecycleService.new(pay_period: pay_period, actor: actor).commit!
  end

  {
    "a recurring loan deduction" => :recurring_deduction!,
    "a payroll field linked to the loan" => :linked_field!,
    "a worksheet loan override" => :named_override!
  }.each do |source, setup|
    context "with #{source}" do
      before do
        send(setup)
        item.update!(loan_deduction: 150)
        item.calculate!
        item.reload
      end

      it "records the floor cut with its reason and commits without moving the loan balance" do
        expect(item.gross_pay.to_d).to eq(120)
        expect(item.net_pay.to_d).to eq(0)
        expect(loan_rows(item)).to be_empty
        expect(item.loan_deduction.to_d).to be_between(1, 149)
        expect(item.floor_capped_loan_payments).to eq(
          loan.id.to_s => { "requested" => "50.0", "reason" => PayrollItem::NET_PAY_FLOOR_REASON }
        )
        expect(item.deduction_review_warnings).to include(
          "Truck loan: $50.00 was not deducted because pay was too low. The loan balance is unchanged."
        )

        expect { commit!(period) }.not_to raise_error
        expect(period.reload).to be_committed
        expect(loan.reload.current_balance).to eq(500)
        expect(loan.loan_transactions).to be_empty
      end

      it "resumes the normal deduction on the next payroll" do
        commit!(period)
        next_period = create(:pay_period, company: company, start_date: period.end_date + 1,
          end_date: period.end_date + 14, pay_date: period.pay_date + 14)
        next_item = create(:payroll_item, employee: employee, company: company, pay_period: next_period, hours_worked: 80)
        next_item.calculate!

        expect(loan_rows(next_item).map(&:amount)).to eq([ 50 ])
        expect(next_item.floor_capped_loan_payments).to be_empty
        commit!(next_period)
        expect(loan.reload.current_balance).to eq(450)
        expect(loan.loan_transactions.payments.sum(:amount)).to eq(50)
      end

      it "voids the floor-cut payroll without touching the loan" do
        commit!(period)
        PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
          pay_period: period.reload, actor: actor, reason: "Payroll correction required")

        expect(period.reload.correction_status).to eq("voided")
        expect(loan.reload.current_balance).to eq(500)
        expect(loan.loan_transactions).to be_empty
      end
    end
  end

  it "clears the floor cut when a recalculation has enough pay" do
    recurring_deduction!
    item.update!(loan_deduction: 150)
    item.calculate!
    expect(item.reload.floor_capped_loan_payments).to be_present

    item.update!(hours_worked: 80)
    item.calculate!
    item.reload
    expect(item.floor_capped_loan_payments).to be_empty
    expect(loan_rows(item).map(&:amount)).to eq([ 50 ])
    expect(item.deduction_review_warnings).to be_empty
  end

  it "still blocks a saved direct amount that replaced a due loan without a floor cut" do
    recurring_deduction!
    item.update!(loan_deduction: 150)
    item.calculate!
    item.update!(custom_columns_data: item.custom_columns_data.except(PayrollItem::FLOOR_CAPPED_LOANS_KEY))

    expect { PayrollCalculator.for(employee, item.reload).apply_loan_payments! }
      .to raise_error(ArgumentError, /named deduction for Truck loan is missing/)
    expect(loan.reload.current_balance).to eq(500)
  end

  it "refuses a stale floor-cut entry on a check that has net pay" do
    recurring_deduction!
    item.update!(loan_deduction: 150)
    item.calculate!
    item.update_columns(net_pay: 10)

    expect(item.reload.floor_capped_loan?(loan.id)).to be(false)
    expect { PayrollCalculator.for(employee, item).apply_loan_payments! }
      .to raise_error(ArgumentError, /named deduction for Truck loan is missing/)
  end

  it "refuses an entry without the floor reason or a positive requested amount" do
    item.update_columns(net_pay: 0)
    [
      { "requested" => "50.0", "reason" => "manual" },
      { "requested" => "0", "reason" => PayrollItem::NET_PAY_FLOOR_REASON },
      { "requested" => "abc", "reason" => PayrollItem::NET_PAY_FLOOR_REASON },
      "50.0"
    ].each do |entry|
      item.custom_columns_data = { PayrollItem::FLOOR_CAPPED_LOANS_KEY => { loan.id.to_s => entry } }
      expect(item.floor_capped_loan?(loan.id)).to be(false)
    end
  end

  it "writes no floor-cut record when the floor cuts a loan only partway" do
    recurring_deduction!
    item.update!(loan_deduction: 80)
    item.calculate!
    item.reload

    expect(loan_rows(item).sole.amount).to be_between(1, 49)
    expect(item.floor_capped_loan_payments).to be_empty
    commit!(period)
    expect(loan.reload.current_balance).to eq(500 - loan_rows(item).sole.amount)
  end

  it "commits a worksheet override to $0 through the explicit skip, with no floor-cut record or warning" do
    recurring_deduction!
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { "mode" => "override", "amount" => 0 } })
    item.loan_deduction = 150
    item.save!
    item.calculate!
    item.reload

    expect(loan_rows(item)).to be_empty
    expect(item.floor_capped_loan_payments).to be_empty
    expect(item.deduction_review_warnings.grep(/Truck loan/)).to be_empty
    expect { commit!(period) }.not_to raise_error
    expect(loan.reload.current_balance).to eq(500)
  end

  it "leaves out the balance note for a recurring deduction with no balance" do
    no_balance = EmployeeLoan.create!(employee: employee, company: company, name: "Truck loan", tracking_mode: "recurring_no_balance",
      payment_amount: 50, first_deduction_date: period.pay_date, status: "active", deduction_type: loan_type)
    employee.employee_deductions.create!(deduction_type: loan_type, amount: 50, active: true)
    item.update!(loan_deduction: 150)
    item.calculate!

    expect(item.reload.floor_capped_loan_payments.keys).to eq([ no_balance.id.to_s ])
    expect(item.deduction_review_warnings).to include("Truck loan: $50.00 was not deducted because pay was too low.")
    expect { commit!(period) }.not_to raise_error
    expect(no_balance.loan_transactions).to be_empty
  end

  context "on a contractor paycheck with a linked loan payroll field" do
    let(:employee) { create(:employee, :contractor, company: company, first_name: "Reed", last_name: "Sample") }
    let(:item) do
      create(:payroll_item, employee: employee, company: company, pay_period: period, employment_type: "contractor",
        salary_override: 120)
    end

    it "records the floor cut, commits, and clears it once pay covers the loan" do
      linked_field!
      item.update!(loan_deduction: 150)
      item.calculate!
      item.reload

      expect(item.net_pay.to_d).to eq(0)
      expect(loan_rows(item)).to be_empty
      expect(item.floor_capped_loan_payments.keys).to eq([ loan.id.to_s ])

      item.update!(salary_override: 500)
      item.calculate!
      item.reload
      expect(item.floor_capped_loan_payments).to be_empty
      expect(loan_rows(item).map(&:amount)).to eq([ 50 ])

      item.update!(salary_override: 120)
      item.calculate!
      expect { commit!(period) }.not_to raise_error
      expect(loan.reload.current_balance).to eq(500)
    end
  end
end
