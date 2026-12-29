# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe InstallmentLoanReportPdfGenerator do
  it "passes the requested as_of_date to the installment loan report builder" do
    company = build_stubbed(:company)
    as_of_date = Date.new(2026, 3, 1)
    builder = instance_double(InstallmentLoanReportBuilder, loans: [])

    expect(InstallmentLoanReportBuilder).to receive(:new)
      .with(company, as_of_date: as_of_date, pay_period_scope: nil)
      .and_return(builder)

    bytes = described_class.new(company, as_of_date: as_of_date).generate
    reader = PDF::Reader.new(StringIO.new(bytes))
    expect(reader.page_count).to eq(1)
    expect(reader.pages.first.text).to include("No employee loans found.", "Employee Installment Loan Report", "Mar 01, 2026", "CONFIDENTIAL")
  end
  it "renders a populated transaction table using balances and transactions as of the requested date" do
    company = create(:company)
    employee = create(:employee, company: company)
    loan = EmployeeLoan.create!(company: company, employee: employee, name: "Synthetic Tool Advance",
      original_amount: 200, current_balance: 75, payment_amount: 25,
      start_date: Date.new(2026, 1, 1), status: "active")
    [ [ "addition", 200, 0, 200, Date.new(2026, 1, 1) ],
      [ "payment", 50, 200, 150, Date.new(2026, 2, 1) ],
      [ "payment", 75, 150, 75, Date.new(2026, 4, 1) ] ].each do |type, amount, before, after, date|
      loan.loan_transactions.create!(transaction_type: type, amount: amount,
        balance_before: before, balance_after: after, transaction_date: date)
    end
    bytes = described_class.new(company, as_of_date: Date.new(2026, 3, 1)).generate
    reader = PDF::Reader.new(StringIO.new(bytes))
    text = reader.pages.map(&:text).join(" ").gsub(/\s+/, " ")
    expect(text).to include(employee.full_name, "Synthetic Tool Advance", "Balance as of 03/01/2026: $150.00")
    expect(text).to include("01/01/2026", "02/01/2026", "Beginning Balance", "Ending Balance", "$200.00", "$150.00", "CONFIDENTIAL")
    expect(text).not_to include("04/01/2026", "No employee loans found.")
  end

  it "shows a voided payroll's loan payment as reversed so the Payments column nets to what was repaid" do
    company = create(:company)
    employee = create(:employee, company: company)
    loan = EmployeeLoan.create!(company: company, employee: employee, name: "Synthetic Press Loan",
      original_amount: 100, current_balance: 75, payment_amount: 25,
      start_date: Date.new(2026, 1, 1), status: "active")
    loan.loan_transactions.create!(transaction_type: "addition", amount: 100,
      balance_before: 0, balance_after: 100, transaction_date: Date.new(2026, 1, 1))
    loan.loan_transactions.create!(transaction_type: "payment", amount: 25,
      balance_before: 100, balance_after: 75, transaction_date: Date.new(2026, 1, 15))
    voided = loan.loan_transactions.create!(transaction_type: "payment", amount: 25, source: "payroll",
      balance_before: 75, balance_after: 50, transaction_date: Date.new(2026, 1, 31))
    loan.loan_transactions.create!(transaction_type: "adjustment", amount: 25, source: "payroll", reverses_transaction: voided,
      balance_before: 50, balance_after: 75, transaction_date: Date.new(2026, 2, 2), notes: "Payroll void: synthetic")

    bytes = described_class.new(company, as_of_date: Date.new(2026, 3, 1)).generate
    text = PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join(" ").gsub(/\s+/, " ")
    expect(text).to include("02/02/2026", "$25.00 reversed", "Balance as of 03/01/2026: $75.00")
    expect(text).to include("Reversed: a payroll payment added back to the loan when its payroll was voided.")
    expect(text.scan("($25.00)").size).to eq(2)
  end

  it "shows a manual payoff as paid before the undo and adds back the exact amount on the undo date" do
    company = create(:company)
    employee = create(:employee, company: company)
    actor = create(:user, company: company, role: "admin")
    payoff_date = PayrollBusinessClock.today - 2
    loan = EmployeeLoan.create!(company: company, employee: employee, name: "Sample equipment loan",
      original_amount: 120.37, current_balance: 120.37, payment_amount: 25, start_date: payoff_date - 1)
    loan.mark_paid_off!(date: payoff_date)
    loan.undo_paid_off!(status: "active", actor: actor, reason: "Wrong loan selected")

    before = described_class.new(company, as_of_date: payoff_date + 1).generate
    before_text = PDF::Reader.new(StringIO.new(before)).pages.map(&:text).join(" ").gsub(/\s+/, " ")
    expect(before_text).to include("($120.37)", "Status: Paid off (#{payoff_date.strftime('%m/%d/%Y')})")
    expect(before_text).not_to include("payoff undone")

    after = described_class.new(company).generate
    after_text = PDF::Reader.new(StringIO.new(after)).pages.map(&:text).join(" ").gsub(/\s+/, " ")
    expect(after_text).to include("($120.37)", "$120.37 payoff undone", "Status: Active")
  end
end
