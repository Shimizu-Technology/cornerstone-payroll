# frozen_string_literal: true

module Books
  # Checks a payday's entry against three other records of the same payroll:
  # the register's totals, the posted taxes and contributions, and the loan
  # records. Built from the payroll PayrollJournal already loaded; reads only
  # loan_transactions. Every amount is in cents.
  class TieOuts
    Check = Data.define(:key, :label, :payroll_cents, :entry_cents) do
      def ties?
        payroll_cents == entry_cents
      end

      def as_json(*)
        to_h.merge(ties: ties?)
      end
    end

    def initialize(period, journals)
      @items = period.payroll_items.to_a
      @postings = period.payroll_liability_postings.to_a
      @journals = journals
      @lines = journals.find { |journal| journal.kind == :payday }.lines
    end

    def call
      { tips: tips, register: register, liabilities: liabilities, loans: @journals.to_h { |journal| [ [ journal.kind, journal.source_id ], loans(journal) ] } }
    end

    private

    def tips
      { reported_cents: total(:reported_tips), already_paid_cents: total(:tips_paid_out), in_paychecks_cents: net_debits { |line| line.category == "tips_in_paycheck" } }
    end

    # Tips already paid are in the register's gross and its deductions, but
    # never move through this entry.
    def register
      already_paid = total(:tips_paid_out)
      earnings = net_debits { |line| line.category == "tips_in_paycheck" || earning?(line) }
      net = -net_debits { |line| net_pay?(line) }
      withheld = -net_debits { |line| !line.category.in?(%w[tips_in_paycheck untaxed_pay]) && !earning?(line) && !net_pay?(line) && !employer?(line) }
      [
        Check.new("gross_pay", "Gross pay", total(:gross_pay), earnings + already_paid),
        Check.new("total_deductions", "Deductions", total(:total_deductions), withheld + already_paid),
        Check.new("net_pay", "Take-home pay", total(:net_pay), net)
      ]
    end

    def liabilities
      posted = @postings.find { |posting| posting.posting_type == "commit" }.entries
      owed = @lines.select { |line| line.source_ids[:liability_entry_id] && !line.category.end_with?("_expense") }
        .group_by { |line| line.source_ids[:liability_entry_id] }
      posted.group_by(&:category).sort.map do |category, entries|
        entry_cents = entries.sum { |entry| -debits(owed.fetch(entry.id, [])) }
        Check.new(category, ChoiceRules.label(category), entries.sum { |entry| cents(entry.amount) }, entry_cents)
      end
    end

    # Loan lines against the loan records, from both sides: every line that
    # names a loan, and every payment payroll recorded (for a void, every
    # reversal of one), even one with no line.
    def loans(journal)
      payday = journal.kind == :payday
      lines = journal.lines.select { |line| line.source_ids[:employee_loan_id] }
        .group_by { |line| line.source_ids.values_at(:employee_loan_id, :payroll_item_id) }
      item_ids = payday ? @items.map(&:id) : journal.lines.map { |line| line.source_ids[:payroll_item_id] }.uniq
      records = loan_records.select { |record| payday ? record.transaction_type == "payment" : record.reverses_transaction_id }
        .select { |record| item_ids.include?(record.payroll_item_id) }
        .group_by { |record| [ record.employee_loan_id, record.payroll_item_id ] }
      (lines.keys | records.keys).map do |key|
        rows = lines.fetch(key, [])
        recorded = records.fetch(key, [])
        Check.new("loan:#{key.join(":")}", rows.first&.label || recorded.first.loan_name, recorded.sum { |record| cents(record.amount) }, debits(rows).abs)
      end
    end

    def loan_records
      @loan_records ||= LoanTransaction.joins(:employee_loan).where(payroll_item_id: @items.map(&:id), source: "payroll").order(:id)
        .select("loan_transactions.*", "employee_loans.name AS loan_name").to_a
    end

    def earning?(line)
      line.category.start_with?("wages_") || (line.category.start_with?("contractor_") && !net_pay?(line))
    end

    def net_pay?(line)
      line.category.in?(%w[net_pay contractor_net_pay])
    end

    def employer?(line)
      line.category.match?(/_employer(?:_expense)?\z/) || line.choice&.key.to_s.match?(/\A(?:contractor:)?employer_contribution:/)
    end

    def net_debits(&)
      debits(@lines.select(&))
    end

    def debits(lines)
      lines.sum { |line| line.side == :debit ? line.amount_cents : -line.amount_cents }
    end

    def total(field)
      @items.sum { |item| cents(item.public_send(field)) }
    end

    def cents(amount)
      (amount.to_d * 100).to_i
    end
  end
end
