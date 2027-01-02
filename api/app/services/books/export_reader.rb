# frozen_string_literal: true

module Books
  # Reads stored signed entries for QuickBooks file writers.
  #
  # Every amount, side, date and account comes directly from BooksSignedEntry's
  # saved lines — never re-derived from payroll. Person and payee names are
  # looked up fresh in bounded batch queries only when an entry has a receivable
  # or payable account line that needs a Name in QuickBooks.
  class ExportReader
    AR_AP_ACCOUNT = /\b(?:accounts?\s+(?:receivable|payable)|a\/[rp])\b/i
    KIND_ORDER = { "payday" => 0, "paycheck_reversal" => 1, "payroll_void" => 2 }.freeze
    MAX_NAME_LENGTH = 41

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

    # Deterministic US-ASCII form of a person/business/payee name for the
    # QuickBooks Name column: accents transliterated to plain letters, quotes,
    # tabs and line breaks removed, leading spreadsheet formula characters
    # (=, +, -, @) stripped so the export page and QuickBooks Online CSV show
    # the exact same name, cut to 41 characters.
    def self.plain_name(value, max_length: MAX_NAME_LENGTH)
      text = value.to_s
        .tr("\u2013\u2014", "-")
        .tr("\u2018\u2019", "''")
        .tr("\u201C\u201D\"", "")
        .gsub(/[[:cntrl:]]+/, " ")
      text = ActiveSupport::Inflector.transliterate(text, "") unless text.ascii_only?
      text = text.gsub(/[ \t]+/, " ").strip
      text = text.sub(/\A[=+\-@]+/, "").strip
      return nil if text.empty?

      text[0, max_length].strip.presence
    end

    def self.suffixed_name(base, suffix, max_length: MAX_NAME_LENGTH)
      head_limit = [ max_length - suffix.length, 1 ].max
      "#{base[0, head_limit].rstrip}#{suffix}"
    end

    def initialize(company:)
      @company = company
    end

    def read(signed_entries, periods: nil)
      ordered = order_entries(signed_entries)
      return [] if ordered.empty?

      line_sets = ordered.map(&:lines)
      lookup = export_names_for(line_sets)
      period_map = periods || pay_periods(ordered)

      ordered.map do |copy|
        build_entry(copy, names: lookup[:employees], authorities: lookup[:authorities], period: period_map[copy.pay_period_id])
      end
    end

    # Bounded pre-download diagnostics for the export page: exact Names that
    # will be written to QuickBooks, missing-Name warnings on A/R or A/P
    # accounts, and pre-download Online/Desktop account blockers.
    def preflight(signed_entries, periods: nil)
      ordered = order_entries(signed_entries)
      return {} if ordered.empty?

      line_sets = ordered.map(&:lines)
      lookup = export_names_for(line_sets)
      period_map = periods || pay_periods(ordered)

      ordered.each_with_object({}) do |copy, out|
        period = period_map[copy.pay_period_id]
        entry = build_entry(copy, names: lookup[:employees], authorities: lookup[:authorities], period: period)
        label = Exports.payday_label(copy, period)
        out[copy.id] = {
          quickbooks_names: entry.lines.filter_map(&:name).uniq.sort_by(&:downcase),
          missing_name_warnings: missing_name_warnings_for(copy, lookup: lookup),
          online_blockers: QuickbooksOnlineCsv.blockers_for(entry, label: label),
          desktop_blockers: QuickbooksDesktopIif.blockers_for(entry, label: label)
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

    # Only warn on accounts that are clearly Accounts Receivable or Accounts
    # Payable to vendors/customers. Suggested payroll liability names like
    # "Payroll taxes payable" or "Take-home pay payable" never trigger one.
    def missing_name_warnings_for(copy, lookup:)
      warnings = []
      displayed = EntryReview.display_lines(copy.lines || [])
      displayed.each do |line|
        account_name = line.dig("account", "name").to_s.strip
        next unless account_name.match?(AR_AP_ACCOUNT)

        entity_name = line_name(line, account_name, names: lookup[:employees], authorities: lookup[:authorities])
        next if entity_name.present?

        category = line["category"].to_s
        label = line["label"].to_s.strip.presence || line["description"].to_s.strip.presence || ChoiceRules.label(category)
        employee_id = line.dig("source_ids", "employee_id")
        liability_id = line.dig("source_ids", "liability_entry_id")

        unwritable = lookup[:unwritable_employees].include?(employee_id) ||
          lookup[:unwritable_liabilities].include?(liability_id) ||
          (%w[garnishment child_support].include?(category) && line["label"].to_s.strip.present? && self.class.plain_name(line["label"]).nil?)

        if unwritable
          warnings << "Name is blank on #{account_name} (#{label}) because the saved name can't be written in plain letters. QuickBooks requires a Name on Accounts Receivable and Accounts Payable lines."
        else
          warnings << "Name is blank on #{account_name} (#{label}) because no payee or person is recorded on that line. QuickBooks requires a Name on Accounts Receivable and Accounts Payable lines."
        end
      end
      warnings.uniq
    end

    def line_description(copy, line, period)
      base = line["description"].to_s.strip.presence || ChoiceRules.label(line["category"].to_s)
      pay_date = period&.dig(:pay_date)
      pay_date = Date.iso8601(pay_date) if pay_date.is_a?(String)
      payday_date = (pay_date || copy.entry_date).strftime("%m/%d/%Y")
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

    # Name is filled ONLY on Accounts Receivable or Accounts Payable account
    # lines, and left blank everywhere else so it never blocks a file.
    def line_name(line, account_name, names:, authorities:)
      return nil unless account_name.match?(AR_AP_ACCOUNT)

      category = line["category"].to_s
      treatment = line["treatment"].to_s
      choice_key = line["choice_key"].to_s
      employee_name = names[line.dig("source_ids", "employee_id")]
      payee = authorities[line.dig("source_ids", "liability_entry_id")]

      if %w[garnishment child_support].include?(category)
        return payee.presence || self.class.plain_name(line["label"]) || employee_name
      end

      if treatment == "owed_to_lender"
        return payee.presence || employee_name
      end

      if %w[company_advance reimbursement_claim].include?(treatment) ||
          choice_key.end_with?("negative_net_pay") ||
          category == "contractor_net_pay"
        return employee_name
      end

      return payee.presence if line.dig("source_ids", "liability_entry_id").present?

      payee.presence || employee_name
    end

    # Loads deterministic, plain-ASCII (<= 41 char) export names for all people
    # and payees in the client ONLY when at least one line uses an A/R or A/P
    # account. Within any case-insensitive collision group, the earliest record
    # created (across both people and payees, with record ID tiebreaker) keeps
    # the plain name, and only later records get a fixed record-ID ending so a
    # newer employee never takes a plain name an existing payee already has.
    def export_names_for(line_sets)
      empty = { employees: {}, authorities: {}, unwritable_employees: Set.new, unwritable_liabilities: Set.new }
      has_ar_ap = line_sets.any? do |lines|
        Array(lines).any? { |line| line.dig("account", "name").to_s.match?(AR_AP_ACCOUNT) }
      end
      return empty unless has_ar_ap

      candidates = []
      unwritable_employees = Set.new
      Employee.where(company_id: @company.id)
        .order(:created_at, :id)
        .pluck(:id, :created_at, :first_name, :middle_name, :last_name, :business_name, :employment_type)
        .each do |id, created_at, first_name, middle_name, last_name, business_name, employment_type|
          full_name = [ first_name, middle_name, last_name ].map { |part| part.to_s.strip }.reject(&:empty?).join(" ")
          biz_name = business_name.to_s.strip
          base = if employment_type == "contractor"
            self.class.plain_name(biz_name) || self.class.plain_name(full_name)
          else
            self.class.plain_name(full_name)
          end

          if base.blank?
            unwritable_employees << id if biz_name.present? || full_name.present?
            next
          end

          candidates << { kind: :employee, id: id, created_at: created_at, key: id, base: base, suffix: " ##{id}" }
        end

      # Collapse case and outer-space differences on authority names, keeping the earliest created_at (and lowest ID).
      authority_by_norm = {}
      PayrollLiabilityEntry.where(company_id: @company.id)
        .where.not(authority: [ nil, "", *ChoiceLabels::NO_PAYEE ])
        .order(:created_at, :id)
        .pluck(:id, :created_at, :authority)
        .each do |id, created_at, authority|
          stripped = authority.to_s.strip
          next if stripped.empty?

          norm = stripped.downcase
          authority_by_norm[norm] ||= { id: id, created_at: created_at, raw: stripped }
        end

      authority_by_norm.each do |norm, info|
        base = self.class.plain_name(info[:raw])
        next if base.blank?

        candidates << { kind: :authority, id: info[:id], created_at: info[:created_at], key: norm, base: base, suffix: " #P#{info[:id]}" }
      end

      employee_names = {}
      authority_names = {}
      candidates.group_by { |item| item[:base].downcase }.each_value do |group|
        ordered_group = group.sort_by { |item| [ item[:created_at], item[:kind] == :employee ? 0 : 1, item[:id] ] }
        ordered_group.each_with_index do |item, index|
          resolved = index.zero? ? item[:base] : self.class.suffixed_name(item[:base], item[:suffix])
          assign_export_name(item, resolved, employee_names, authority_names)
        end
      end

      liability_ids = line_sets.flat_map { |lines| Array(lines).filter_map { |line| line.dig("source_ids", "liability_entry_id") } }.uniq
      authorities = {}
      unwritable_liabilities = Set.new
      if liability_ids.any?
        PayrollLiabilityEntry.where(company_id: @company.id, id: liability_ids)
          .where.not(authority: [ nil, "", *ChoiceLabels::NO_PAYEE ])
          .order(:id)
          .pluck(:id, :authority)
          .each do |id, authority|
            stripped = authority.to_s.strip
            next if stripped.empty?

            resolved = authority_names[stripped.downcase] || self.class.plain_name(stripped)
            if resolved.present?
              authorities[id] = resolved
            else
              unwritable_liabilities << id
            end
          end
      end

      {
        employees: employee_names,
        authorities: authorities,
        unwritable_employees: unwritable_employees,
        unwritable_liabilities: unwritable_liabilities
      }
    end

    def assign_export_name(item, resolved, employee_names, authority_names)
      if item[:kind] == :employee
        employee_names[item[:key]] = resolved
      else
        authority_names[item[:key]] = resolved
      end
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
