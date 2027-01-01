# frozen_string_literal: true

module Books
  # Display data for the accounting entries page. The journal and sign-off
  # services still decide whether an entry can be booked.
  module EntryReview
    module_function

    def summary(entry)
      reason = entry.missing.find { |item| item[:key].nil? }&.fetch(:message)
      status = if entry.status == "not_ready"
        reason ? "refused" : "needs_accounts"
      else
        entry.status
      end
      {
        kind: entry.kind, source_id: entry.source_id, date: entry.date, status: status, reason: reason,
        debit_cents: entry.debit_cents, signed_by: entry.signed&.signed_by_name, signed_at: entry.signed&.created_at&.iso8601
      }
    end

    def setup(company, entries)
      keys = entries.flat_map { |entry| entry.missing.pluck(:key) }.compact.uniq
      current = BooksAccountChoice.current.where(company: company, choice_key: keys).index_by(&:choice_key)
      entries.map do |entry|
        {
          kind: entry.kind, source_id: entry.source_id,
          items: setup_items(entry, current)
        }
      end
    end

    def setup_items(entry, current)
      return [] if entry.lines.nil?

      by_key = entry.lines.group_by { |line| line["choice_key"] || ChoiceRules.category_key(line["category"]) }
      entry.missing.filter_map do |item|
        key = item[:key]
        next unless key

        base_key, side = split_key(key)
        lines = by_key.fetch(base_key, [])
        lines = lines.select { |line| line["side"] == side } if side
        lines = lines.select { |line| line.dig("account", "id") == current[key]&.account_id }
        next if lines.empty?

        line = lines.first
        group, suggestion, type = describe(line["category"], key)
        {
          key: key, label: (key.start_with?("category:") ? ChoiceRules.label(line["category"]) : line["description"]),
          group: group, suggestion: suggestion, new_account_type: type,
          message: (item[:message] if current.key?(key)), expected_id: current[key]&.id,
          amounts: lines.group_by { |row| row["side"] }.transform_values { |rows| rows.sum { |row| row["amount_cents"] } },
          treatments: item[:treatments].to_h { |treatment| [ treatment, ChoiceRules::TREATMENTS[treatment] ] }
        }
      end
    end

    def split_key(key)
      if (match = key.match(/\A(category:[a-z0-9_]+):(debit|credit)\z/))
        [ match[1], match[2] ]
      else
        [ key, nil ]
      end
    end

    def describe(category, key)
      case category
      when /\A(?:contractor_)?net_pay\z/ then [ "Take-home pay", "Take-home pay payable", ("liability" unless key.include?("negative_net_pay")) ]
      when /\A(?:wages|contractor)_/ then [ "Wages", "Wages expense", "expense" ]
      when "tips_in_paycheck" then [ "Wages", "Tips payable", "liability" ]
      when /retirement/ then [ "401(k) and benefits", *expense_or_payable(category, "401(k) expense", "401(k) payable") ]
      when /\A(?:social_security|medicare)_employer/ then [ "Employer taxes", *expense_or_payable(category, "Employer payroll tax expense", "Payroll taxes payable") ]
      when /(?:tax_withheld|social_security_employee|medicare_employee)/ then [ "Taxes withheld", "Payroll taxes payable", "liability" ]
      when /insurance|benefit|contribution/ then [ "401(k) and benefits", "Benefits payable" ]
      when "untaxed_pay" then [ "Loans and other deductions", "Reimbursements" ]
      else [ "Loans and other deductions", ("Payroll deductions payable" unless ChoiceRules.treatments_for(key) == ChoiceRules::LOAN) ]
      end
    end

    def expense_or_payable(category, expense, payable)
      category.end_with?("_expense") ? [ expense, "expense" ] : [ payable, "liability" ]
    end

    # Older choices may outlive the paycheck that first described them.
    # Use plain labels or the typed description when the key still has it.
    def choice_label(key)
      base_key, side = split_key(key)
      if base_key.start_with?("category:")
        [ ChoiceRules.label(base_key.delete_prefix("category:")), side&.capitalize ].compact.join(" · ")
      else
        question_label(base_key.delete_prefix("contractor:"))
      end
    end

    def question_label(key)
      case key
      when "negative_net_pay" then "Take-home pay to recover"
      when "tips_in_paycheck" then "Tips paid in paychecks"
      when /\Auntaxed_earning:/ then "Reimbursement or untaxed pay"
      when /\Aloan:/ then "Loan repayment"
      when /\Ainsurance:/ then "Insurance withheld"
      when /\Aearning:/ then typed_label(key, "Other wages")
      when /\Aemployer_contribution:/ then typed_label(key, "Employer contribution")
      else typed_label(key, "Other deduction")
      end
    end

    def typed_label(key, fallback)
      label = key.split(":").last
      return fallback if key.match?(/:#{ChoiceRules::DIGEST}\z/) || label.blank? || label.match?(/\A[0-9a-z_]+\z/)

      label
    end
  end
end
