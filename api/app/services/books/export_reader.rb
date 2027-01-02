# frozen_string_literal: true

module Books
  # Reads stored signed entries for QuickBooks file writers.
  #
  # Every amount, side, date and account comes directly from BooksSignedEntry's
  # saved lines — never re-derived from payroll. Person and payee names are
  # looked up fresh in bounded batch queries only when a receivable or payable
  # line needs a Name in QuickBooks.
  class ExportReader
    AR_AP_ACCOUNT = /\b(?:accounts?\s+(?:receivable|payable)|a\/[rp])\b/i
    POSSIBLE_PAYABLE_ACCOUNT = /\b(?:payable|payables|vendor|vendors|bills?)\b/i
    KIND_ORDER = { "payday" => 0, "paycheck_reversal" => 1, "payroll_void" => 2 }.freeze

    ExportLine = Data.define(:account_name, :description, :side, :amount_cents, :name)
    ExportEntry = Data.define(:signed_entry_id, :pay_period_id, :kind, :source_id, :journal_number, :date, :debit_cents, :credit_cents, :lines)

    def self.ar_ap_accounts(entry)
      seen = {}
      entry.lines.each do |line|
        next unless line.account_name.match?(AR_AP_ACCOUNT)

        key = line.account_name.downcase
        seen[key] ||= line.account_name
      end
      seen.values
    end

    def initialize(company:)
      @company = company
    end

    def read(signed_entries)
      ordered = order_entries(signed_entries)
      return [] if ordered.empty?

      line_sets = ordered.map(&:lines)
      names = EntryReview.names(@company, line_sets)
      authorities = liability_authorities(line_sets)
      periods = pay_periods(ordered)

      ordered.map { |copy| build_entry(copy, names:, authorities:, period: periods[copy.pay_period_id]) }
    end

    # Bounded pre-download diagnostics for the export page: missing Name
    # explanations (since BooksAccount only stores asset/liability/equity/
    # income/expense, not QuickBooks A/P or A/R subtype) and Desktop blockers.
    def preflight(signed_entries)
      ordered = order_entries(signed_entries)
      return {} if ordered.empty?

      line_sets = ordered.map(&:lines)
      names = EntryReview.names(@company, line_sets)
      authorities = liability_authorities(line_sets)
      periods = pay_periods(ordered)

      ordered.each_with_object({}) do |copy, out|
        entry = build_entry(copy, names:, authorities:, period: periods[copy.pay_period_id])
        out[copy.id] = {
          missing_name_warnings: missing_name_warnings_for(copy, names:, authorities:),
          desktop_blockers: QuickbooksDesktopIif.blockers_for(entry)
        }
      end
    end

    def order_entries(signed_entries)
      signed_entries.sort_by do |copy|
        [ copy.entry_date, KIND_ORDER.fetch(copy.kind, 9), copy.pay_period_id, copy.source_id, copy.id ]
      end
    end

    private

    def build_entry(copy, names:, authorities:, period:)
      raw_lines = copy.lines
      raise Write::Invalid, "Signed entry #{copy.id} has no saved lines to export." unless raw_lines.is_a?(Array) && raw_lines.size >= 2

      displayed = EntryReview.display_lines(raw_lines)
      raw_debit = 0
      raw_credit = 0

      grouped = {}
      displayed.each do |line|
        side = line["side"].to_s
        amount_cents = line["amount_cents"]
        account_name = line.dig("account", "name").to_s.strip
        unless %w[debit credit].include?(side) && amount_cents.is_a?(Integer) && amount_cents.positive? && account_name.present?
          raise Write::Invalid, "Signed entry #{copy.id} has an incomplete saved line."
        end

        side == "debit" ? raw_debit += amount_cents : raw_credit += amount_cents
        description = line_description(copy, line, period)
        entity_name = line_name(line, account_name, names:, authorities:)
        key = [ account_name, side, description, entity_name ]
        grouped[key] = (grouped[key] || 0) + amount_cents
      end

      unless raw_debit == copy.debit_cents && raw_credit == copy.credit_cents && raw_debit == raw_credit
        raise Write::Invalid, "Signed entry #{copy.id} does not balance to the cent."
      end

      lines = grouped.map do |(account_name, side, description, entity_name), amount_cents|
        ExportLine.new(account_name: account_name, description: description, side: side, amount_cents: amount_cents, name: entity_name)
      end.sort_by do |line|
        [ line.side == "debit" ? 0 : 1, line.account_name.downcase, line.description.downcase, line.name.to_s.downcase ]
      end

      debit_total = lines.sum { |line| line.side == "debit" ? line.amount_cents : 0 }
      credit_total = lines.sum { |line| line.side == "credit" ? line.amount_cents : 0 }
      unless debit_total == copy.debit_cents && credit_total == copy.credit_cents && lines.size >= 2
        raise Write::Invalid, "Exported lines for signed entry #{copy.id} do not tie to the signed totals."
      end

      ExportEntry.new(
        signed_entry_id: copy.id, pay_period_id: copy.pay_period_id, kind: copy.kind, source_id: copy.source_id,
        journal_number: nil, date: copy.entry_date, debit_cents: copy.debit_cents, credit_cents: copy.credit_cents, lines: lines
      )
    end

    def missing_name_warnings_for(copy, names:, authorities:)
      warnings = []
      displayed = EntryReview.display_lines(copy.lines || [])
      displayed.each do |line|
        account_name = line.dig("account", "name").to_s.strip
        account_type = line.dig("account", "type").to_s
        next if account_name.blank?

        entity_name = line_name(line, account_name, names:, authorities:)
        next if entity_name.present?

        category = line["category"].to_s
        treatment = line["treatment"].to_s
        label = line["label"].to_s.strip.presence || line["description"].to_s.strip.presence || ChoiceRules.label(category)

        if account_name.match?(AR_AP_ACCOUNT)
          warnings << "Name is blank on #{account_name} (#{label}) because no payee or person is recorded on that line. QuickBooks requires a Name on Accounts Receivable and Accounts Payable lines."
        elsif %w[garnishment child_support].include?(category) || treatment == "owed_to_lender"
          warnings << "No payee name is saved for #{label} (#{account_name}), so the Name column is blank. If QuickBooks treats #{account_name} as Accounts Payable, QuickBooks will need a Name."
        elsif account_type == "liability" && account_name.match?(POSSIBLE_PAYABLE_ACCOUNT)
          warnings << "Name is blank on #{account_name}: Accounts only tracks liability, not QuickBooks Accounts Payable, so Cornerstone only fills Name automatically when the account name says Accounts Payable or A/P."
        end
      end
      warnings.uniq
    end

    def line_description(copy, line, period)
      base = line["description"].to_s.strip.presence || ChoiceRules.label(line["category"].to_s)
      payday_date = (period&.dig(:pay_date) || copy.entry_date).strftime("%m/%d/%Y")
      run_suffix = case period&.dig(:run_type)
      when "correction" then "correction"
      when "bonus" then "bonus"
      else "payday"
      end

      case copy.kind
      when "payroll_void"
        "Void of #{payday_date} #{run_suffix} — #{base}"
      when "paycheck_reversal"
        "Void of paycheck (#{payday_date} #{run_suffix}) — #{base}"
      else
        "#{base} — #{payday_date} #{run_suffix}"
      end
    end

    def line_name(line, account_name, names:, authorities:)
      category = line["category"].to_s
      treatment = line["treatment"].to_s
      choice_key = line["choice_key"].to_s
      employee_name = names[line.dig("source_ids", "employee_id")]
      payee = authorities[line.dig("source_ids", "liability_entry_id")]
      ar_or_ap = account_name.match?(AR_AP_ACCOUNT)

      if %w[garnishment child_support].include?(category)
        return payee.presence || (ar_or_ap ? (line["label"].to_s.strip.presence || employee_name) : nil)
      end

      if treatment == "owed_to_lender"
        return payee.presence || (ar_or_ap ? employee_name : nil)
      end

      if %w[company_advance reimbursement_claim].include?(treatment) ||
          choice_key.end_with?("negative_net_pay") ||
          category == "contractor_net_pay"
        return employee_name
      end

      return payee.presence || employee_name if ar_or_ap

      nil
    end

    def liability_authorities(line_sets)
      ids = line_sets.flat_map { |lines| Array(lines).filter_map { |line| line.dig("source_ids", "liability_entry_id") } }.uniq
      return {} if ids.empty?

      PayrollLiabilityEntry.where(company_id: @company.id, id: ids)
        .where.not(authority: ChoiceLabels::NO_PAYEE)
        .pluck(:id, :authority)
        .to_h { |id, authority| [ id, authority.to_s.strip.presence ] }
        .compact
    end

    def pay_periods(signed_entries)
      ids = signed_entries.map(&:pay_period_id).uniq
      PayPeriod.where(company_id: @company.id, id: ids)
        .pluck(:id, :pay_date, :run_purpose, :correction_status)
        .to_h do |id, pay_date, purpose, correction|
          [ id, { pay_date: pay_date, run_type: PaydayList.run_type(purpose, correction) } ]
        end
    end
  end
end
