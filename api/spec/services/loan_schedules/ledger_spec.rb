# frozen_string_literal: true

require "rails_helper"

RSpec.describe LoanSchedules::Ledger do
  let!(:company) { create(:company) }
  let!(:actor) { create(:user, company: company) }
  let!(:employee) { create(:employee, company: company) }
  let!(:loan) { scheduled_loan!(employee, actor: actor, current_balance: 500) }

  def period_on(pay_date)
    create(:pay_period, company: company, start_date: pay_date - 14, end_date: pay_date - 5, pay_date: pay_date)
  end

  def payment!(amount, pay_period: nil)
    transaction = loan.loan_transactions.create!(transaction_type: "payment", source: pay_period ? "payroll" : "manual",
      amount: amount, balance_before: loan.current_balance, balance_after: loan.current_balance - amount,
      transaction_date: Date.new(2024, 3, 1), pay_period: pay_period)
    loan.update!(current_balance: loan.current_balance - amount)
    [ transaction, described_class.append!(loan, entry_type: "payment", amount: amount, loan_transaction: transaction, pay_period: pay_period) ]
  end

  def reversal!(original)
    transaction = loan.loan_transactions.create!(transaction_type: "adjustment", source: "payroll", amount: original.amount,
      balance_before: loan.current_balance, balance_after: loan.current_balance + original.amount,
      transaction_date: Date.new(2024, 3, 2), reverses_transaction: original)
    loan.update!(current_balance: loan.current_balance + original.amount)
    described_class.append!(loan, entry_type: "payment_reversal", amount: original.amount, loan_transaction: transaction)
  end

  def waiver!(amount)
    described_class.append!(loan, entry_type: "waiver", amount: amount, reason: "Approved hardship waiver", recorded_by: actor)
  end

  it "derives owed from dues, payments, reversals and waivers" do
    jan = period_on(Date.new(2024, 1, 31))
    feb = period_on(Date.new(2024, 2, 29))
    due_entry!(loan, pay_period: jan)
    due_entry!(loan, pay_period: feb)
    expect(described_class.owed(loan)).to eq(200)

    original, = payment!(150.to_d, pay_period: feb)
    expect(described_class.owed(loan)).to eq(50)
    reversal!(original)
    expect(described_class.owed(loan)).to eq(200)
    waiver!(60.to_d)
    expect(described_class.owed(loan)).to eq(140)
  end

  it "lists carried amounts oldest first by the payday they belonged to" do
    nov = period_on(Date.new(2023, 11, 30))
    dec = period_on(Date.new(2023, 12, 29))
    jan = period_on(Date.new(2024, 1, 31))
    due_entry!(loan, pay_period: jan)
    due_entry!(loan, pay_period: nov)
    due_entry!(loan, pay_period: dec)
    expect(described_class.carried_from(loan)).to eq([
      { pay_date: Date.new(2023, 11, 30), amount: 100.to_d },
      { pay_date: Date.new(2023, 12, 29), amount: 100.to_d },
      { pay_date: Date.new(2024, 1, 31), amount: 100.to_d }
    ])

    original, = payment!(130.to_d, pay_period: jan)
    expect(described_class.carried_from(loan)).to eq([
      { pay_date: Date.new(2023, 12, 29), amount: 70.to_d },
      { pay_date: Date.new(2024, 1, 31), amount: 100.to_d }
    ])

    waiver!(70.to_d)
    expect(described_class.carried_from(loan)).to eq([ { pay_date: Date.new(2024, 1, 31), amount: 100.to_d } ])

    reversal!(original)
    expect(described_class.carried_from(loan)).to eq([
      { pay_date: Date.new(2023, 11, 30), amount: 30.to_d },
      { pay_date: Date.new(2023, 12, 29), amount: 100.to_d },
      { pay_date: Date.new(2024, 1, 31), amount: 100.to_d }
    ])
    expect(described_class.carried_from(loan).sum { |row| row[:amount] }).to eq(described_class.owed(loan))
  end

  # R2-B1: during a commit, the run being committed and its own entries are left out.
  it "leaves out entries written by the run being committed" do
    jan = period_on(Date.new(2024, 1, 31))
    feb = period_on(Date.new(2024, 2, 29))
    due_entry!(loan, pay_period: jan)
    due_entry!(loan, pay_period: feb)
    payment!(50.to_d, pay_period: feb)

    expect(described_class.owed(loan, excluding_pay_period_id: feb.id)).to eq(100)
    expect(described_class.carried_from(loan, excluding_pay_period_id: feb.id))
      .to eq([ { pay_date: Date.new(2024, 1, 31), amount: 100.to_d } ])
  end

  it "refuses an entry that would make owed negative and rolls it back" do
    expect { waiver!(10.to_d) }.to raise_error(described_class::InvariantViolation, /below \$0.00/)
    expect(loan.schedule_entries.count).to eq(0)
  end

  it "refuses a due that would carry more than a balance-tracked loan's balance" do
    loan.update!(current_balance: 150)
    jan = period_on(Date.new(2024, 1, 31))
    feb = period_on(Date.new(2024, 2, 29))
    due_entry!(loan, pay_period: jan)
    expect { due_entry!(loan, pay_period: feb) }.to raise_error(described_class::InvariantViolation, /more than the balance \$150.00/)
    expect(loan.schedule_entries.count).to eq(1)
    expect(described_class.owed(loan)).to eq(100)
  end

  it "doesn't cap owed by a balance for a recurring deduction" do
    recurring = scheduled_loan!(employee, name: "Uniform deduction", tracking_mode: "recurring_no_balance",
      original_amount: nil, current_balance: nil, opening_balance: nil, balance_as_of: nil)
    3.times { |index| due_entry!(recurring, pay_period: period_on(Date.new(2024, 1 + index, 28))) }
    expect(described_class.owed(recurring)).to eq(300)
  end
end
