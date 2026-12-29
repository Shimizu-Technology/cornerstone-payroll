# frozen_string_literal: true

class InstallmentLoanReportBuilder
  attr_reader :company, :as_of_date

  def initialize(company, as_of_date: nil, pay_period_scope: nil)
    @pay_period_scope = pay_period_scope
    @company = company
    @as_of_date = as_of_date || PayrollBusinessClock.today
  end

  def loans
    loans = company.employee_loans
      .where(tracking_mode: "balance_tracked")
      .includes(:employee, loan_transactions: :pay_period)
      .order("employees.last_name ASC, employees.first_name ASC, employee_loans.name ASC").to_a
    zero_payoff_dates = EmployeeLoan.undone_zero_payoff_dates(company: company, loan_ids: loans.map(&:id), as_of_date: as_of_date)
    loans.map { |loan| loan_snapshot(loan, zero_payoff_dates[loan.id]) }
  end

  private

  def loan_snapshot(loan, zero_payoff_date)
    all_transactions = loan.loan_transactions.chronological.to_a
    if @pay_period_scope
      allowed_ids = @pay_period_scope.where(company_id: company.id).pluck(:id)
      # Replay from the ledger's opening state: the first recorded entry, not the
      # earliest-dated one, since additions can be backdated.
      balance = all_transactions.min_by(&:id)&.balance_before || loan.opening_balance
      all_transactions = all_transactions.filter_map do |txn|
        next unless txn.pay_period_id.nil? || allowed_ids.include?(txn.pay_period_id)

        visible = txn.dup
        visible.balance_before = balance
        balance += txn.balance_after - txn.balance_before
        visible.balance_after = balance
        visible
      end
    end
    transactions = all_transactions.select { |txn| txn.transaction_date <= as_of_date }
    balance = balance_as_of(loan, all_transactions, transactions)
    status = zero_payoff_date ? "paid_off" : status_as_of(loan, transactions)

    {
      loan: loan,
      employee: loan.employee,
      transactions: transactions,
      balance_as_of: zero_payoff_date ? 0.to_d : balance,
      status_as_of: status,
      paid_off_date_as_of: paid_off_date_as_of(loan, transactions, status, zero_payoff_date)
    }
  end

  def paid_off_date_as_of(loan, transactions, status, zero_payoff_date)
    return unless status == "paid_off"

    transaction = transactions.last
    return zero_payoff_date if zero_payoff_date
    return transaction.transaction_date if transaction&.balance_after&.zero?

    loan.paid_off_date
  end

  def balance_as_of(loan, all_transactions, transactions)
    return transactions.last.balance_after if transactions.any?
    return BigDecimal("0") if loan.start_date.present? && loan.start_date > as_of_date
    return all_transactions.first.balance_before if all_transactions.any?

    @pay_period_scope ? loan.opening_balance : loan.current_balance
  end

  def status_as_of(loan, transactions)
    return "paid_off" if transactions.any? && transactions.last.balance_after.to_d.zero?
    return "active" if @pay_period_scope && loan.status == "paid_off"
    return "active" if loan.paid_off_date.present? && loan.paid_off_date > as_of_date

    loan.status
  end
end
