# frozen_string_literal: true

module Books
  class PayrollJournal
    class Paycheck
      POSTING = PayrollLiabilityPostingService
      EMPLOYEE_TAX_AND_RETIREMENT_FIELDS = POSTING::CORE_COMPONENTS.values.map(&:first).excluding(:insurance_payment).freeze

      DEDUCTION_QUESTION = "Which account should this deduction go to? Use the one for whoever it's owed to."

      EarningSource = Data.define(:key, :kind, :label)

      # A payee as a key holds it. Spacing, capitals and punctuation don't count,
      # so retyping the same name doesn't ask the question again. A blank payee
      # is posted under a fixed name, such as "Garnishment payee".
      def self.payee_key(authority)
        authority.unicode_normalize(:nfkc).downcase.gsub(/['’.]/, "").gsub(/[^[:alnum:]]+/, " ").strip.presence || "unnamed"
      end

      # loan_payments: what payroll recorded on the loan records for this paycheck.
      def initialize(item, date, entries, loan_payments)
        @item = item
        @date = date
        @entries = entries.index_by(&:component_key)
        @loan_payments = loan_payments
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
              sources = earning_sources(row)
              decision = choice("earning:#{sources.map(&:key).uniq.sort.join("+").presence || "unlinked:#{@item.employee_id}"}:#{row.label}", earning_question(sources))
            end
          end
          add(category, :debit, row.amount, label: row.label, choice: decision, source_ids: { earning_id: row.id })
        end
        untaxed.each do |row|
          decision = choice(untaxed_earning_key(row), "Is this an existing reimbursement claim or a new expense?")
          add("untaxed_pay", :debit, row.amount, label: row.label, choice: decision, source_ids: { earning_id: row.id })
        end
        add("tips_in_paycheck", :debit, sum_rows(tips) - paid_tips,
          choice: choice("tips_in_paycheck", "Which account holds the tips paid through this paycheck?"),
          source_ids: { earning_ids: tips.map(&:id), payroll_item_fields: %w[reported_tips tips_paid_out] })
      end

      # Where an "other" earning came from: a typed amount, an adjustment or a
      # payroll field. Payroll writes a row per source under the source's exact
      # label, and a paycheck can't hold two rows with one exact label, so
      # "Stipend" and "stipend" are told apart here. If one row ever covers two
      # sources with one label, it keeps one combined key, and its question
      # says so. Without a field definition only a typed label names the source,
      # so the key carries the person and the answer covers only them.
      def earning_sources(row)
        exact, others = other_earnings.partition { |source| source.label == row.label }
        return exact if exact.any?

        taken = @item.payroll_item_earnings.map(&:label)
        others.select { |source| source.label.strip.casecmp?(row.label.strip) && taken.exclude?(source.label) }
      end

      def other_earnings
        @other_earnings ||= begin
          typed = Array(@item.custom_earnings).select { |entry| entry.is_a?(Hash) && entry["amount"].to_f.nonzero? }.map do |entry|
            EarningSource.new(key: "custom_earnings:#{@item.employee_id}", kind: "an earning typed on the paycheck", label: entry["label"].presence || "Other Earning")
          end
          adjusted = adjustments("taxable_addition").reject { |entry| decimal(entry["amount"]).zero? }.map do |entry|
            EarningSource.new(key: "payroll_adjustments:#{@item.employee_id}", kind: "a payroll adjustment", label: entry["label"])
          end
          fields = @fields.select { |field| field.taxable_addition? && field.amount.nonzero? }.map do |field|
            identity = field.payroll_field_definition_id || "snapshot:#{@item.employee_id}"
            EarningSource.new(key: "payroll_field:#{identity}:#{field.category}", kind: "a payroll field", label: field.label)
          end
          typed + adjusted + fields
        end
      end

      # A payroll field the office set up, such as a phone allowance, keeps one
      # answer from payday to payday. Anything typed for one paycheck asks each
      # time: the last mileage payback may have settled a claim already in the
      # books while this one is a new expense.
      def untaxed_earning_key(row)
        fields = @fields.select { |field| field.non_taxable_addition? && field.amount.nonzero? && field.label == row.label }
        field = fields.first if row.category == "non_taxable" && fields.one? && fields.first.amount == row.amount
        return "untaxed_earning:#{row.id}" unless field&.payroll_field_definition_id

        "untaxed_earning:payroll_field:#{field.payroll_field_definition_id}:#{field.category}:#{row.label}"
      end

      def earning_question(sources)
        return "Which account should this earning use?" unless sources.map(&:key).uniq.many?

        kinds = sources.map(&:kind).uniq
        "This one amount covers #{kinds.many? ? kinds.to_sentence : "more than one payroll field"} with the same name. Which account should it use?"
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
          # A field or deduction type can change category or payee later, and
          # deleted fields keep only their label, which can mean something else
          # for another person, so the key carries them all.
          if identity == "payroll_field"
            field = @fields.find { |saved_field| saved_field.id == row.to_i }
            deleted = definition == "snapshot"
            definition = [ definition, (@item.employee_id if deleted), field.category, payee(entry), (field.label if deleted) ].compact.join(":")
          else
            type = @deductions.find { |saved_row| saved_row.id == row.to_i }.deduction_type
            definition = "#{definition}:#{type.sub_category || 'other'}:#{payee(entry)}"
          end
          decision = choice("employer_contribution:#{identity}:#{definition}", "Which expense and payable accounts should this employer contribution use?")
          liability_lines(entry, employer: true, choice: decision, source_ids: { source_key => row.to_i })
        end
      end

      def itemized_deductions
        loan_total = 0.to_d
        direct_insurance = 0.to_d
        chosen = @deductions.select { |row| row.pre_tax? || row.post_tax? }
        recorded = recorded_loans(chosen)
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
          record_deduction(kind, row.amount, field: field, row: row, loan_id: loan_id || recorded[row.id])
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

      # A deduction can be calculated before its loan is set up. Finalizing then
      # finds the loan and records the payment, so the payment says which loan
      # the row is for. Nothing links the two, so match on the amount and the
      # loan's deduction type, or on an amount only one of each has. A payment
      # can be less than its row, capped at the loan's balance. So a type with
      # both a row and a payment left over never matches on the amount alone:
      # either could be taken for another loan's. A payment left without a row
      # stops the entry (TieOuts).
      def recorded_loans(rows)
        unnamed, named = rows.partition { |row| row.employee_loan_id.nil? && field_loan(row).nil? }
        taken = named.map { |row| row.employee_loan_id || field_loan(row) }
        payments = @loan_payments.reject { |payment| taken.include?(payment.loan_id) }
        unnamed = unnamed.select { |row| row.deduction_type.loan? }
        found = {}
        unnamed.each do |row|
          payment = payments.find { |saved| saved.amount == row.amount && saved.deduction_type_id == row.deduction_type_id }
          found[row.id] = payments.delete(payment).loan_id if payment
        end
        unnamed = unnamed.reject { |row| found.key?(row.id) }
        unsettled = unnamed.map(&:deduction_type_id) & payments.map(&:deduction_type_id)
        payments = payments.reject { |payment| unsettled.include?(payment.deduction_type_id) }
        unnamed.reject { |row| unsettled.include?(row.deduction_type_id) }.group_by(&:amount).each do |saved, same|
          matches = payments.select { |payment| payment.amount == saved }
          found[same.first.id] = matches.first.loan_id if same.one? && matches.one?
        end
        found
      end

      def field_loan(row)
        field = @mirrors[row.deduction_type_id]
        QuickbooksPayrollReportData.field_entry_employee_loan_id(field) if field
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
        # The treatment, category and payee are part of the key: a field or
        # deduction type can change any of them. Only some categories are
        # posted, and only the posting saves a payee. A deleted field keeps
        # only its label, which can mean something else for another person.
        paid_to = payee(entry) if category
        identity = if field&.payroll_field_definition_id
          [ "payroll_field", field.payroll_field_definition_id, field.tax_treatment, field.category, paid_to ]
        elsif field
          [ "payroll_field:snapshot", @item.employee_id, field.tax_treatment, field.category, paid_to, field.label ]
        else
          [ "deduction_type", row.deduction_type_id, row.category, kind || "other", paid_to ]
        end.compact.join(":")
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

      # Who the posting says this is owed to.
      def payee(entry)
        self.class.payee_key(entry.authority) if entry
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
        Choice.new(key: ChoiceRules.bounded_key(key), question: question)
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
