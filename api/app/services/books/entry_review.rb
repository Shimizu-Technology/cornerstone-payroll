# frozen_string_literal: true

module Books
  # Display data for the accounting entries page. The journal and sign-off
  # services still decide whether an entry can be booked.
  module EntryReview
    # What Employee#display_name reads. Nothing else about a person is loaded.
    NAME_COLUMNS = %i[first_name middle_name last_name business_name employment_type].freeze

    module_function

    def summary(entry, names, exports: {})
      reason = entry.missing.find { |item| item[:key].nil? }&.fetch(:message)
      status = if entry.status == "not_ready"
        reason ? "refused" : "needs_accounts"
      else
        entry.status
      end
      export_info = entry.signed ? exports[entry.signed.id] : nil
      {
        kind: entry.kind, source_id: entry.source_id, date: entry.date, status: status, reason: reason, person: voided_person(entry.kind, entry_lines(entry), names),
        debit_cents: entry.debit_cents, signed_by: entry.signed&.signed_by_name, signed_at: entry.signed&.created_at&.iso8601,
        **(export_info ? export_info.slice(:journal_number, :export_status) : {})
      }
    end

    # Names by employee ID, for the lines about to be shown. Looked up each time
    # the page is read and never saved: a signed copy holds only the ID.
    def names(company, line_sets)
      ids = line_sets.flat_map { |lines| employee_ids(lines) }.uniq
      return {} if ids.empty?

      Employee.where(company_id: company.id, id: ids).select(:id, *NAME_COLUMNS).to_h { |employee| [ employee.id, employee.display_name ] }
    end

    def employee_ids(lines)
      lines.to_a.filter_map { |line| line.dig("source_ids", "employee_id") }.uniq
    end

    def entry_lines(entry)
      entry.lines || entry.signed&.lines
    end

    def voided_person(kind, lines, names)
      names[employee_ids(lines).first] if kind == "paycheck_reversal"
    end

    def setup(company, entries, names)
      keys = entries.flat_map { |entry| entry.missing.pluck(:key) }.compact.uniq
      keys += keys.grep(/\Acategory:[^:]+\z/).flat_map { |key| [ "#{key}:debit", "#{key}:credit" ] }
      current = BooksAccountChoice.current.where(company: company, choice_key: keys.uniq).index_by(&:choice_key)
      labels = ChoiceLabels.new(company, keys)
      entries.map do |entry|
        {
          kind: entry.kind, source_id: entry.source_id,
          items: setup_items(entry, current, labels, names)
        }
      end
    end

    def setup_items(entry, current, labels, names)
      return [] if entry.lines.nil?

      by_key = entry.lines.group_by { |line| line_choice_key(line, current) }
      entry.missing.reject { |item| item[:key].nil? }.group_by { |item| item[:key] }.filter_map do |key, items|
        choice = current[key]
        account_ids = choice ? [ choice.account_id, choice.expense_account_id ].compact : [ nil ]
        lines = by_key.fetch(key, []).select { |line| account_ids.include?(line.dig("account", "id")) }
        next if lines.empty?

        line = lines.first
        group, suggestion, type, likely_type = describe(line["category"], key)
        {
          key: key, label: labels.label(key, fallback: line["description"]),
          group: group, suggestion: suggestion, new_account_type: type, suggested_type: type || likely_type,
          overpaid: (overpaid(lines, names) if key.end_with?("negative_net_pay")),
          messages: choice ? items.pluck(:message).uniq : [], expected_id: choice&.id,
          amounts: lines.group_by { |row| row["side"] }.transform_values { |rows| rows.sum { |row| row["amount_cents"] } },
          treatments: items.first[:treatments].index_with { |treatment| ChoiceRules::TREATMENTS[treatment] }
        }
      end
    end

    def line_choice_key(line, current)
      return line["choice_key"] if line["choice_key"]

      key = ChoiceRules.category_key(line["category"])
      side_key = ChoiceRules.category_key(line["category"], line["side"])
      current.key?(side_key) ? side_key : key
    end

    # Take-home pay below zero is money to get back from these people.
    def overpaid(lines, names)
      people = employee_ids(lines)
      { people: people.size, person: (names[people.first] if people.one?), cents: lines.sum { |line| line["amount_cents"] } }
    end

    def display_entry(entry, names, exports: {})
      lines = display_lines(entry[:lines])
      entry.merge(lines: lines, accounts: by_account(lines, names), signed: display_copy(entry[:signed], names, exports: exports))
    end

    def display_copy(copy, names, exports: {})
      return unless copy

      lines = display_lines(copy[:lines])
      export_info = exports[copy[:id]]
      copy.merge(lines: lines, accounts: by_account(lines, names), person: voided_person(copy[:kind], lines, names),
        **(export_info || {}))
    end

    # One row for each account, both sides shown and never netted, with the lines
    # behind it. Debits come first, then the client's own account numbers.
    def by_account(lines, names)
      lines&.group_by { |line| line.dig("account", "id") }&.map do |_id, rows|
        {
          account: rows.first["account"], debit_cents: side_cents(rows, "debit"), credit_cents: side_cents(rows, "credit"),
          lines: rows.map { |line| line.slice("description", "side", "amount_cents").merge("person" => names[line.dig("source_ids", "employee_id")]) }
        }
      end&.sort_by do |row|
        number, name = row[:account]&.values_at("number", "name")
        [ row[:account] ? 0 : 1, row[:debit_cents].zero? ? 1 : 0, number ? 0 : 1, number.to_s.rjust(50, "0"), name.to_s.downcase ]
      end
    end

    def side_cents(rows, side)
      rows.sum { |row| row["side"] == side ? row["amount_cents"] : 0 }
    end

    def display_lines(lines)
      lines&.map do |line|
        category = line["category"]
        next line if line["choice_key"] || !ChoiceRules::CATEGORIES.include?(category)

        label = ChoiceRules.label(category)
        source = line["label"]
        short_label = category.sub(/\A(?:wages|contractor)_/, "").humanize
        description = if source.blank? || [ short_label, "#{short_label} pay", label ].any? { |name| source.casecmp?(name) }
          label
        else
          "#{label} · #{source}"
        end
        line.merge("description" => description)
      end
    end

    # Group, suggested account name, its type when the item decides it, and
    # otherwise the type it most likely is.
    def describe(category, key)
      case category
      when "contractor_net_pay", "net_pay"
        if key.end_with?("negative_net_pay")
          return [ "Take-home pay", key.start_with?("contractor:") ? "Contractor advances" : "Employee advances", "asset" ]
        end

        [ "Take-home pay", "Take-home pay payable", "liability" ]
      when /\Acontractor_/ then [ "Wages", "Contract labor", "expense" ]
      when /\Awages_/ then [ "Wages", "Wages expense", "expense" ]
      when "tips_in_paycheck" then [ "Wages", "Tips payable", "liability" ]
      when /retirement/ then [ "401(k) and benefits", *expense_or_payable(category, "401(k) expense", "401(k) payable") ]
      when /\A(?:social_security|medicare)_employer/ then [ "Employer taxes", *expense_or_payable(category, "Employer payroll tax expense", "Payroll taxes payable") ]
      when /(?:tax_withheld|social_security_employee|medicare_employee)/ then [ "Taxes withheld", "Payroll taxes payable", "liability" ]
      when /insurance|benefit|contribution/ then [ "401(k) and benefits", "Benefits payable", nil, "liability" ]
      when "untaxed_pay" then [ "Untaxed pay to people", "Reimbursements" ]
      when "garnishment" then [ "Loans and other deductions", "Garnishments payable", "liability" ]
      when "child_support" then [ "Loans and other deductions", "Child support payable", "liability" ]
      else
        return [ "Loans and other deductions" ] if ChoiceRules.treatments_for(key) == ChoiceRules::LOAN

        [ "Loans and other deductions", "Payroll deductions payable", nil, "liability" ]
      end
    end

    def expense_or_payable(category, expense, payable)
      category.end_with?("_expense") ? [ expense, "expense" ] : [ payable, "liability" ]
    end
  end
end
