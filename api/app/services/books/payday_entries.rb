# frozen_string_literal: true

module Books
  # One payroll's accounting entries (the payday, and any void's reversing
  # entry) with the client's accounts and answers applied, and what each still
  # needs before a person can sign it.
  #
  # Two steps, so a signer never holds a lock while payroll is read: #payroll
  # reads the saved payroll once, #resolve applies accounts to it.
  class PaydayEntries
    PAYROLL_CHANGED = "Payroll changed after this was signed"
    # What makes a void's line the same as one in the payday.
    LINE_KEY = %w[category label side amount_cents source_ids choice_key].freeze

    Payroll = Data.define(:result, :tie_outs)
    Entry = Data.define(:kind, :source_id, :date, :lines, :missing, :debit_cents, :credit_cents, :payroll_fingerprint, :loans, :ties, :signed) do
      # Lines are nil when payroll no longer makes this entry at all. Payroll's
      # other records can change while the lines stay the same, so a signed entry
      # also stops counting while a tie-out fails, and a signed reversal while it
      # can't reverse the signed payday.
      def payroll_changed?
        !signed.nil? && (signed.payroll_fingerprint != payroll_fingerprint || !ties)
      end

      def status
        return payroll_changed? ? "payroll_changed" : "signed" if signed

        missing.empty? ? "ready" : "not_ready"
      end

      def fingerprint
        Fingerprint.of(kind: kind, source_id: source_id, date: date, debit_cents: debit_cents, credit_cents: credit_cents, lines: lines) if lines
      end
    end

    def initialize(user:, company:)
      @user = user
      @company = company
    end

    def payroll(pay_period_id)
      tie_outs = nil
      result = PayrollJournal.new(user: @user, company_id: @company.id).call(pay_period_id: pay_period_id) do |period, journal|
        tie_outs = TieOuts.new(period, journal.journals).call unless journal.status == :refused
      end
      Payroll.new(result: result, tie_outs: tie_outs)
    end

    def resolve(payroll)
      journals = payroll.result.journals
      signed = open_signed(payroll.result.pay_period_id)
      payday_lines = nil
      entries = journals.map do |journal|
        key = [ journal.kind.to_s, journal.source_id ]
        copy = signed.delete(key)
        entry = build(payroll, journal, copy, payday_lines)
        payday_lines = signed_lines(entry) if journal.kind == :payday
        entry
      end
      entries + signed.values.map { |copy| gone(copy) }
    end

    # A signed copy's entry, as payroll stands now.
    def current(copy)
      resolve(payroll(copy.pay_period_id)).find { |entry| entry.signed&.id == copy.id } || gone(copy)
    end

    # Closed copies, newest first, for the payroll's history.
    def withdrawn(pay_period_id)
      BooksSignedEntry.where(company_id: @company.id, pay_period_id: pay_period_id).joins(:event).includes(:event).order(id: :desc)
        .select(&:withdrawn?)
    end

    def self.json(payroll, entries, withdrawn)
      tie_outs = payroll.tie_outs || {}
      {
        pay_period_id: payroll.result.pay_period_id, refused_reason: payroll.result.reason,
        tips: tie_outs[:tips], register: tie_outs[:register], liabilities: tie_outs[:liabilities],
        entries: entries.map { |entry| entry_json(entry) },
        withdrawn: withdrawn.map { |copy| SignOff.json(copy, lines: false) }
      }
    end

    def self.entry_json(entry)
      {
        kind: entry.kind, source_id: entry.source_id, date: entry.date, status: entry.status, fingerprint: entry.fingerprint,
        message: (PAYROLL_CHANGED if entry.payroll_changed?), missing: entry.missing, lines: entry.lines,
        debit_cents: entry.debit_cents, credit_cents: entry.credit_cents, loans: entry.loans,
        signed: (SignOff.json(entry.signed) if entry.signed)
      }
    end

    private

    def open_signed(pay_period_id)
      BooksSignedEntry.where(company_id: @company.id, pay_period_id: pay_period_id).standing.includes(:event)
        .order(:id).index_by { |copy| [ copy.kind, copy.source_id ] }
    end

    def build(payroll, journal, copy, payday_lines)
      reversal = journal.kind != :payday
      loans = payroll.tie_outs.fetch(:loans).fetch([ journal.kind, journal.source_id ])
      problem = reversal_problem(payday_lines, journal) if reversal
      missing = []
      lines = journal.lines.map do |line|
        mirrored = payday_lines[line_key(line)]&.first if reversal && payday_lines
        account = mirrored ? mirrored.slice("treatment", "account") : current_account(payroll, line, reversal, missing)
        { "category" => line.category, "description" => line.label || ChoiceRules.label(line.category), "label" => line.label,
          "side" => line.side.to_s, "amount_cents" => line.amount_cents, "source_ids" => line.source_ids.as_json,
          "choice_key" => line.choice&.key }.merge(account)
      end
      # The payday comes first, and it already asks for the same accounts.
      problem ? missing = [ note(problem) ] : missing.uniq!
      untied = tie_problems(reversal ? [] : payroll.tie_outs.values_at(:register, :liabilities).flatten, loans)
      missing.concat(untied)
      missing << note("This payroll has no amounts to book.") if lines.empty?
      Entry.new(kind: journal.kind.to_s, source_id: journal.source_id, date: journal.date.iso8601, lines: lines, missing: missing,
        debit_cents: journal.debit_cents, credit_cents: journal.credit_cents, payroll_fingerprint: Fingerprint.payroll(journal),
        loans: loans, ties: problem.nil? && untied.empty?, signed: copy)
    end

    def gone(copy)
      Entry.new(kind: copy.kind, source_id: copy.source_id, date: copy.entry_date.iso8601, lines: nil, missing: [],
        debit_cents: nil, credit_cents: nil, payroll_fingerprint: nil, loans: [], ties: false, signed: copy)
    end

    # A void reverses the accounts that were signed, not today's answers.
    def signed_lines(payday)
      return if payday.signed.nil?
      return {} if payday.payroll_changed?

      payday.signed.lines.group_by { |line| line.values_at(*LINE_KEY) }
    end

    def line_key(line)
      [ line.category, line.label, flip(line.side).to_s, line.amount_cents, line.source_ids.except(:reversal_posting_id).as_json, line.choice&.key ]
    end

    def reversal_problem(payday_lines, journal)
      return "Sign the payday entry first, so this reverses the same accounts." if payday_lines.nil?

      signed = journal.lines.map { |line| payday_lines[line_key(line)] }
      return "Withdraw the payday entry and sign it again first. #{PAYROLL_CHANGED}." unless signed.all?

      if signed.any? { |same| same.map { |line| line.values_at("treatment", "account") }.uniq.many? }
        "Withdraw the payday entry and sign it again first. Two of its lines look the same but use different accounts, " \
          "so this can't tell which one to reverse."
      end
    end

    def current_account(payroll, line, reversal, missing)
      if line.choice
        choice = choices(payroll)[line.choice.key]
        unless choice
          missing << { key: line.choice.key, message: [ line.label, line.choice.question ].compact.join(": "),
                       treatments: ChoiceRules.treatments_for(line.choice.key) }
          return { "treatment" => nil, "account" => nil }
        end
        expense = choice.expense_account && line.category.end_with?("_expense")
        account = expense ? choice.expense_account : choice.account
        key = line.choice.key
      else
        side = reversal ? flip(line.side) : line.side
        key = ChoiceRules.category_key(line.category)
        choice = choices(payroll)[ChoiceRules.category_key(line.category, side)] || choices(payroll)[key]
        unless choice
          missing << { key: key, message: "Choose an account for #{ChoiceRules.label(line.category)}.", treatments: ChoiceRules::ACCOUNT }
          return { "treatment" => nil, "account" => nil }
        end
        key = choice.choice_key
        account = choice.account
      end
      # An account can be retired or given another type after it was chosen.
      types = expense ? ChoiceRules::EXPENSE : ChoiceRules::TREATMENTS.fetch(choice.treatment)
      problem = if account.retired?
        "#{account.name} is retired."
      elsif types&.exclude?(account.account_type)
        "#{account.name} is now of type #{account.account_type}, and this needs #{types.join(" or ")}."
      end
      if problem
        missing << { key: key, message: "#{problem} Choose another account for #{line.label || ChoiceRules.label(line.category)}.",
                     treatments: ChoiceRules.treatments_for(key) }
      end
      { "treatment" => choice.treatment,
        "account" => { "id" => account.id, "name" => account.name, "number" => account.number, "type" => account.account_type } }
    end

    def choices(payroll)
      @choices ||= begin
        lines = payroll.result.journals.flat_map(&:lines)
        categories = lines.map(&:category).uniq
        keys = lines.filter_map { |line| line.choice&.key }.uniq +
          categories.flat_map { |category| [ nil, :debit, :credit ].map { |side| ChoiceRules.category_key(category, side) } }
        BooksAccountChoice.current.where(company_id: @company.id, choice_key: keys).includes(:account, :expense_account).index_by(&:choice_key)
      end
    end

    def tie_problems(checks, loans)
      checks.reject(&:ties?).map { |check| note("#{check.label} in this entry doesn't match the payroll record.") } +
        loans.reject(&:ties?).map do |check|
          note(check.entry_cents.zero? ? "#{check.label}: payroll recorded a loan payment that isn't in this entry." :
            "#{check.label}: the amount in this entry doesn't match the loan record.")
        end
    end

    def note(message)
      { key: nil, message: message, treatments: [] }
    end

    def flip(side)
      side == :debit ? :credit : :debit
    end
  end
end
