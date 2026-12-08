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

  def reversal!(original, payment_entry, amount: original.amount)
    transaction = loan.loan_transactions.create!(transaction_type: "adjustment", source: "payroll", amount: amount,
      balance_before: loan.current_balance, balance_after: loan.current_balance + amount,
      transaction_date: Date.new(2024, 3, 2), reverses_transaction: original)
    loan.update!(current_balance: loan.current_balance + amount)
    described_class.append!(loan, entry_type: "payment_reversal", amount: amount, loan_transaction: transaction,
      reverses_entry: payment_entry)
  end

  # A row written straight to the table, skipping the model, inside a savepoint.
  def raw_entry!(**columns)
    values = { company_id: loan.company_id, employee_loan_id: loan.id, created_at: Time.current }.merge(columns)
    connection = ActiveRecord::Base.connection
    connection.execute("INSERT INTO employee_loan_schedule_entries (#{values.keys.join(', ')}) " \
      "VALUES (#{values.values.map { |value| connection.quote(value) }.join(', ')})")
  end

  # The insert trigger refuses a reversal of a different amount; with it off
  # (inside a savepoint that rolls back), the ledger's own invariant check is
  # the second line of defense.
  def without_link_trigger
    connection = ActiveRecord::Base.connection
    ActiveRecord::Base.transaction(requires_new: true) do
      connection.execute("ALTER TABLE employee_loan_schedule_entries DISABLE TRIGGER employee_loan_schedule_entries_links")
      yield
      raise ActiveRecord::Rollback
    end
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

    original, entry = payment!(150.to_d, pay_period: feb)
    expect(described_class.owed(loan)).to eq(50)
    reversal!(original, entry)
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

    original, entry = payment!(130.to_d, pay_period: jan)
    expect(described_class.carried_from(loan)).to eq([
      { pay_date: Date.new(2023, 12, 29), amount: 70.to_d },
      { pay_date: Date.new(2024, 1, 31), amount: 100.to_d }
    ])

    waiver!(70.to_d)
    expect(described_class.carried_from(loan)).to eq([ { pay_date: Date.new(2024, 1, 31), amount: 100.to_d } ])

    reversal!(original, entry)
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

  it "leaves out a reversal of a left-out run's payment, so a commit never sees a reversal without its payment" do
    jan = period_on(Date.new(2024, 1, 31))
    feb = period_on(Date.new(2024, 2, 29))
    due_entry!(loan, pay_period: jan)
    original, entry = payment!(40.to_d, pay_period: feb)
    reversal!(original, entry)

    expect(described_class.owed(loan, excluding_pay_period_id: feb.id)).to eq(100)
    expect(described_class.carried_from(loan, excluding_pay_period_id: feb.id))
      .to eq([ { pay_date: Date.new(2024, 1, 31), amount: 100.to_d } ])
  end

  # A waiver with no run, recorded after the left-out run, applied to that
  # run's due: the leftover credit isn't carried, and both readers agree.
  it "stops an excluded owed at zero when a later waiver covered the left-out run's due" do
    jan = period_on(Date.new(2024, 1, 31))
    due_entry!(loan, pay_period: jan)
    waiver!(40.to_d)
    expect(described_class.owed(loan)).to eq(60)
    expect(described_class.carried_from(loan)).to eq([ { pay_date: Date.new(2024, 1, 31), amount: 60.to_d } ])

    expect(described_class.owed(loan, excluding_pay_period_id: jan.id)).to eq(0)
    expect(described_class.carried_from(loan, excluding_pay_period_id: jan.id)).to eq([])
  end

  it "refuses an entry that would make owed negative and rolls it back" do
    expect { waiver!(10.to_d) }.to raise_error(described_class::InvariantViolation, /below \$0.00/)
    expect(loan.schedule_entries.count).to eq(0)
  end

  # B1: a caller that rescues the violation inside its own transaction must
  # not keep the refused row.
  it "rolls the refused entry back even when the caller rescues inside its own transaction" do
    EmployeeLoan.transaction do
      expect { waiver!(10.to_d) }.to raise_error(described_class::InvariantViolation)
      expect(loan.schedule_entries.count).to eq(0)
    end
    expect(loan.schedule_entries.count).to eq(0)
    expect(described_class.carried_from(loan)).to eq([])
  end

  # B2: due 100, payment 40, payment reversal 100. Owed would be 160, more than
  # was ever due, and carried_from would raise for this loan forever.
  describe "a reversal bigger than what it reverses" do
    let!(:jan) { period_on(Date.new(2024, 1, 31)) }

    before { due_entry!(loan, pay_period: jan) }

    it "is refused on append, leaving the ledger readable" do
      original, entry = payment!(40.to_d, pay_period: jan)
      expect { reversal!(original, entry, amount: 100.to_d) }
        .to raise_error(ActiveRecord::RecordInvalid, /full payment amount/)
      expect(loan.schedule_entries.where(entry_type: "payment_reversal")).to be_empty
      expect(described_class.carried_from(loan)).to eq([ { pay_date: Date.new(2024, 1, 31), amount: 60.to_d } ])
    end

    it "breaks the ledger invariants even when the row skips the model" do
      original, entry = payment!(40.to_d, pay_period: jan)
      reversal = loan.loan_transactions.create!(transaction_type: "adjustment", source: "payroll", amount: 40,
        balance_before: loan.current_balance, balance_after: loan.current_balance + 40,
        transaction_date: Date.new(2024, 3, 2), reverses_transaction: original)
      row = { entry_type: "payment_reversal", amount: 100, loan_transaction_id: reversal.id, reverses_entry_id: entry.id }
      expect { ActiveRecord::Base.transaction(requires_new: true) { raw_entry!(**row) } }
        .to raise_error(ActiveRecord::StatementInvalid, /loan_schedule_entries_reversal_target/)
      without_link_trigger do
        raw_entry!(**row)
        expect { described_class.check_invariants!(loan.reload) }
          .to raise_error(described_class::InvariantViolation, /more payments reversed than were recorded/)
      end
      expect(described_class.carried_from(loan)).to eq([ { pay_date: Date.new(2024, 1, 31), amount: 60.to_d } ])
    end

    it "also holds for waivers" do
      waiver = waiver!(30.to_d)
      row = { entry_type: "waiver_reversal", amount: 50, reason: "Waived by mistake", recorded_by_id: actor.id,
        reverses_entry_id: waiver.id }
      expect { ActiveRecord::Base.transaction(requires_new: true) { raw_entry!(**row) } }
        .to raise_error(ActiveRecord::StatementInvalid, /loan_schedule_entries_reversal_target/)
      without_link_trigger do
        raw_entry!(**row)
        expect { described_class.check_invariants!(loan.reload) }
          .to raise_error(described_class::InvariantViolation, /more waivers reversed than were recorded/)
      end
    end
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
