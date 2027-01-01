# frozen_string_literal: true

module Books
  class PayrollJournal
    class Paycheck
      POSTING = PayrollLiabilityPostingService
      EMPLOYEE_TAX_AND_RETIREMENT_FIELDS = POSTING::CORE_COMPONENTS.values.map(&:first).excluding(:insurance_payment).freeze

      DEDUCTION_QUESTION = "Which account should this deduction go to? Use the one for whoever it's owed to."

      def initialize(item, date, entries)
        @item = item
        @date = date
        @entries = entries.index_by(&:component_key)
        @lines = []
        @deductions = item.payroll_item_deductions.sort_by(&:id)
        @fields = item.payroll_item_field_entries.select(&:active?).sort_by(&:id)
      end

      def lines
        validate_components!
        earnings
        net = amount(:net_pay)
        deductions = core_liabilities + itemized_deductions + other_deductions + amount(:tips_paid_out)
        extra_employer_contributions
        reconcile!(deductions, amount(:total_deductions), "deductions")
        reconcile!(amount(:gross_pay) + untaxed_pay - deductions, net, "take-home pay")
        raise Refusal, "A saved liability has no matching paycheck component." if @entries.any?

        recovery = choice("negative_net_pay", "Which account should track the amount to recover or offset?") if net.negative?
        category = @item.contractor? ? "contractor_net_pay" : "net_pay"
        add(category, :credit, net, choice: recovery)
        @lines
      end

      private

      def validate_components!
        unless %i[gross_pay net_pay total_deductions].all? { |field| @item.public_send(field)&.finite? }
          raise Refusal, "Required gross pay, deductions or take-home pay are missing."
        end
        if @item.contractor? && EMPLOYEE_TAX_AND_RETIREMENT_FIELDS.any? { |field| amount(field).nonzero? }
          raise Refusal, "Contractor pay contains employee taxes or built-in retirement amounts."
        end
        unless @deductions.all? { |row| row.deduction_type&.company_id == @item.company_id }
          raise Refusal, "A saved deduction is missing its deduction type."
        end
        @mirrors = PayrollComponentMirrors.resolution(@item)
      end

      def earnings
        rows = @item.payroll_item_earnings.sort_by(&:id)
        untaxed, taxable = rows.partition { |row| row.category.in?(PayrollEarningsRounding::NON_TAXABLE_CATEGORIES) }
        tips, wages = taxable.partition { |row| row.category == "tips" }
        reconcile!(sum_rows(taxable), amount(:gross_pay), "gross pay")
        reconcile!(sum_rows(untaxed), untaxed_pay, "untaxed pay")
        %w[bonus service_charge].zip(%i[bonus service_charge_wages]).each do |category, field|
          reconcile!(sum_rows(wages.select { |row| row.category == category }), amount(field), category.humanize)
        end
        reported_tips = amount(:reported_tips)
        # Older calculations did not save the cash-tips snapshot. A stored
        # zero is an amount and must agree with the register just like any other.
        if !@item.cash_tips_reported.nil? && amount(:cash_tips_reported) != reported_tips
          raise Refusal, "The saved reported tips disagree with the cash-tips snapshot."
        end
        reconcile!(sum_rows(tips), reported_tips, "reported tips") unless @item.contractor?
        paid_tips = amount(:tips_paid_out)
        if @item.contractor? && (reported_tips.nonzero? || paid_tips.nonzero? || tips.any?)
          raise Refusal, "Contractor tips cannot be tied to the saved earnings."
        end
        unless @item.correction_entry?
          raise Refusal, "Tips already paid cannot be negative on this paycheck." if paid_tips.negative?
          raise Refusal, "Tips already paid exceed recorded tips." if paid_tips > sum_rows(tips)
        end

        wages.each do |row|
          decision = nil
          category = @item.contractor? ? "contractor_#{row.category}" : "wages_#{row.category}"
          if row.category == "other"
            if row.label == PayrollEarningsRounding::HISTORICAL_LABEL
              category = @item.contractor? ? "contractor_rounding" : "wages_rounding"
            else
              decision = choice("earning:#{earning_sources(row)}:#{row.label}", "Which account should this earning use?")
            end
          end
          add(category, :debit, row.amount, label: row.label, choice: decision, source_ids: { earning_id: row.id })
        end
        untaxed.each do |row|
          decision = choice("untaxed_earning:#{row.id}", "Is this an existing reimbursement claim or a new expense?")
          add("untaxed_pay", :debit, row.amount, label: row.label, choice: decision, source_ids: { earning_id: row.id })
        end
        add("tips_in_paycheck", :debit, sum_rows(tips) - paid_tips,
          choice: choice("tips_in_paycheck", "Which account holds the tips paid through this paycheck?"),
          source_ids: { earning_ids: tips.map(&:id), payroll_item_fields: %w[reported_tips tips_paid_out] })
      end

      # Where an "other" earning came from. Two with one label can be different
      # things, such as a typed-in amount and a payroll field of some category.
      def earning_sources(row)
        named = ->(label) { label.to_s.strip.casecmp?(row.label.strip) }
        sources = []
        sources << "custom_earnings" if Array(@item.custom_earnings).any? { |entry| entry.is_a?(Hash) && named.call(entry["label"]) }
        sources << "payroll_adjustments" if adjustments("taxable_addition").any? { |entry| named.call(entry["label"]) }
        sources += @fields.select { |field| field.taxable_addition? && named.call(field.label) }.map do |field|
          "payroll_field:#{field.payroll_field_definition_id || 'snapshot'}:#{field.category}"
        end
        sources.uniq.sort.join("+").presence || "unlinked"
      end

      def untaxed_pay
        amount(:non_taxable_pay) +
          @fields.select(&:non_taxable_addition?).sum(0.to_d, &:amount) +
          adjustments("non_taxable_addition").sum(0.to_d) { |row| decimal(row.fetch("amount")) }
      end

      def core_liabilities
        employee_total = 0.to_d
        POSTING::CORE_COMPONENTS.each do |key, (field, category, _)|
          saved = amount(field)
          saved -= amount(:additional_medicare_tax) if key == "medicare_employee"
          saved = PayrollInsuranceComponents.scalar_amount(@item) if field == :insurance_payment
          entry = posting(key, saved, category: category)
          next unless entry
          # Direct insurance rows share this posting. Their own saved rows
          # supply the precise amounts and account choices below.
          if field == :insurance_payment && @deductions.any?
            @insurance_entry = entry
            next
          end

          employer = category.end_with?("_employer")
          decision = choice("insurance:#{@item.employee_id}", "Who receives this insurance deduction? Use the account for what you owe them.") if field == :insurance_payment
          fields = field == :medicare_tax ? %w[medicare_tax additional_medicare_tax] : [ field.to_s ]
          liability_lines(entry, employer: employer, choice: decision, source_ids: { payroll_item_fields: fields })
          employee_total += saved unless employer
        end
        employee_total
      end

      def extra_employer_contributions
        PayrollEmployerContributions.sources(@item).except("employer_retirement_match", "employer_roth_retirement_match").each do |key, saved|
          category = PayrollLegacyEmployerComponents.category_for(@item, key, legacy: false)
          entry = posting(key, saved, category: category)
          identity, definition, row = key.split(":")
          source_key = identity == "payroll_field" ? :payroll_field_entry_id : :deduction_id
          # A field or deduction type can change category later, and deleted
          # fields keep only their label, so the key carries both.
          if identity == "payroll_field"
            field = @fields.find { |saved_field| saved_field.id == row.to_i }
            definition = [ definition, field.category, (field.label if definition == "snapshot") ].compact.join(":")
          else
            type = @deductions.find { |saved_row| saved_row.id == row.to_i }.deduction_type
            definition = "#{definition}:#{type.sub_category || 'other'}"
          end
          decision = choice("employer_contribution:#{identity}:#{definition}", "Which expense and payable accounts should this employer contribution use?")
          liability_lines(entry, employer: true, choice: decision, source_ids: { source_key => row.to_i })
        end
      end

      def itemized_deductions
        loan_total = 0.to_d
        direct_insurance = 0.to_d
        chosen = @deductions.select { |row| row.pre_tax? || row.post_tax? }
        total = chosen.sum(0.to_d) do |row|
          field = @mirrors[row.deduction_type_id]
          reconcile!(field.amount, row.amount, "a mirrored deduction") if field
          kind = field ? field.category : row.deduction_type.sub_category
          field_loan_id = QuickbooksPayrollReportData.field_entry_employee_loan_id(field) if field
          if field_loan_id && row.employee_loan_id && field_loan_id != row.employee_loan_id
            raise Refusal, "A saved loan field and deduction name different loans."
          end
          loan_id = row.employee_loan_id || field_loan_id
          loan_total += row.amount if kind == "loan" || loan_id
          direct_insurance += row.amount if kind == "insurance" && !field
          record_deduction(kind, row.amount, field: field, row: row, loan_id: loan_id)
          row.amount
        end
        reconcile!(direct_insurance, @insurance_entry&.amount.to_d, "itemized insurance")
        # Named loan overrides replace the field deduction and clear its mirror.
        # Any other active field without a matched row cannot prove a withholding.
        @fields.select { |field| field.pre_tax_deduction? || field.post_tax_deduction? }.each do |field|
          next if field.amount.zero? || @mirrors.value?(field)
          next if QuickbooksPayrollReportData.overridden_loan_field_entry?(@item, field, mirrors: @mirrors)

          raise Refusal, "A saved payroll field is missing its matching deduction."
        end

        direct_field = :loan_deduction
        direct = amount(direct_field)
        if @deductions.empty? && direct.zero?
          direct_field = :loan_payment
          direct = amount(direct_field)
        end
        reconcile!(loan_total + direct, amount(:loan_payment), "loan deductions")
        add("loan_deduction", :credit, direct,
          choice: choice("loan:#{direct_field}:#{@item.id}", "Is this a company advance or owed to a lender?"),
          source_ids: { payroll_item_fields: [ direct_field.to_s ] })
        total + direct
      end

      def record_deduction(kind, saved, field:, row:, loan_id:)
        ids = { deduction_id: row.id, deduction_type_id: row.deduction_type_id }
        ids = ids.merge(payroll_field_entry_id: field.id) if field
        key = field ? "payroll_field:#{field.payroll_field_definition_id || 'snapshot'}:#{field.id}" : "deduction_type:#{row.deduction_type_id}:#{row.id}"
        category = if field
          POSTING::FIELD_CATEGORY_MAP.dig(kind, 0)
        elsif %w[retirement garnishment child_support benefit].include?(kind)
          POSTING::FIELD_CATEGORY_MAP.dig(kind, 0)
        end
        entry = posting(key, saved, category: category) if category
        entry ||= @insurance_entry if kind == "insurance" && !field
        # The treatment and category are part of the key: a field or deduction
        # type can change either. A deleted field keeps only its label, which
        # can mean a different payee for another person.
        identity = if field&.payroll_field_definition_id
          "payroll_field:#{field.payroll_field_definition_id}:#{field.tax_treatment}:#{field.category}"
        elsif field
          "payroll_field:snapshot:#{@item.employee_id}:#{field.tax_treatment}:#{field.category}:#{field.label}"
        else
          "deduction_type:#{row.deduction_type_id}:#{row.category}:#{kind || 'other'}"
        end
        question = choice(identity, DEDUCTION_QUESTION)
        if kind == "loan" || loan_id
          question = choice(loan_id ? "loan:#{loan_id}" : identity, "Is this a company advance or owed to a lender?")
          ids = ids.merge(employee_loan_id: loan_id) if loan_id
        end
        add(category || kind || "employee_deduction", :credit, saved, label: row.label, choice: question, source_ids: ids.merge(posting_sources(entry)))
      end

      def other_deductions
        records = [ [ "custom_deductions", Array(@item.custom_deductions) ],
          [ "payroll_adjustments", adjustments("pre_tax_deduction", "post_tax_deduction") ] ]
        records.sum(0.to_d) do |field, rows|
          rows.sum(0.to_d) do |row|
            unless row.is_a?(Hash) && row["label"].present? && row.key?("amount")
              raise Refusal, "A saved deduction is missing its label or amount."
            end
            value = decimal(row.fetch("amount"))
            # Only a typed label names these, so the answer covers one person.
            key = [ field, @item.employee_id, (row["treatment"] if field == "payroll_adjustments"), row.fetch("label") ].compact.join(":")
            decision = choice(key, DEDUCTION_QUESTION)
            add("employee_deduction", :credit, value, label: row.fetch("label"), choice: decision, source_ids: { payroll_item_fields: [ field ] })
            value
          end
        end
      end

      def adjustments(*treatments)
        @adjustments ||= Array(@item.payroll_adjustments).filter_map do |row|
          unless row.is_a?(Hash) && row["label"].present? && PayrollAdjustable::ADJUSTMENT_TREATMENTS.include?(row["treatment"])
            raise Refusal, "A saved payroll adjustment is missing its label or purpose."
          end
          next if row["active"] == false

          value = decimal(row["amount"])
          raise Refusal, "A saved adjustment is not in whole cents." unless value * 100 == (value * 100).to_i

          row
        end
        @adjustments.select { |row| treatments.include?(row["treatment"]) }
      end

      def posting(key, saved, category:)
        entry = @entries.delete(key)
        return if saved.zero? && !entry
        unless entry && entry.amount == saved && entry.category == category
          raise Refusal, "A saved liability does not match its paycheck amount or category."
        end
        entry
      end

      def liability_lines(entry, employer:, choice:, source_ids:)
        ids = source_ids.merge(posting_sources(entry))
        add("#{entry.category}_expense", :debit, entry.amount, label: entry.metadata["label"], choice: choice, source_ids: ids) if employer
        add(entry.category, :credit, entry.amount, label: entry.metadata["label"], choice: choice, source_ids: ids)
      end

      def posting_sources(entry)
        return {} unless entry

        { liability_posting_id: entry.payroll_liability_posting_id, liability_entry_id: entry.id }
      end

      def amount(field)
        value = @item.public_send(field)
        value.nil? ? 0.to_d : decimal(value)
      end

      def sum_rows(rows)
        rows.sum(0.to_d, &:amount)
      end

      def decimal(value)
        amount = BigDecimal(value.to_s, exception: false)
        raise Refusal, "A saved amount is missing or invalid." unless amount&.finite?

        amount
      end

      def reconcile!(actual, expected, label)
        raise Refusal, "Saved component detail does not match #{label} to the cent." unless actual == expected
      end

      def choice(key, question)
        key = "contractor:#{key}" if @item.contractor?
        Choice.new(key: key, question: question)
      end

      def add(category, side, amount, label: nil, choice: nil, source_ids: {})
        cents = decimal(amount) * 100
        return if cents.zero?
        raise Refusal, "A saved amount is not in whole cents." unless cents == cents.to_i

        side = side == :credit ? :debit : :credit if cents.negative?
        @lines << Line.new(category: category, label: label, side: side, amount_cents: cents.abs.to_i, date: @date,
          source_ids: { payroll_item_id: @item.id, employee_id: @item.employee_id }.merge(source_ids), choice: choice)
      end
    end
  end
end
