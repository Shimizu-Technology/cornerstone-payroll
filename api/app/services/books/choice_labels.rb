# frozen_string_literal: true

module Books
  # What the page calls each account choice. The name comes from the choice's
  # key and the payroll set-up the key points to, so a payday's question and the
  # Accounts tab say the same thing. One query for each kind of record, however
  # many keys there are. Only for showing: a name can be a person's court order,
  # so never save or log one.
  class ChoiceLabels
    EARNING_SOURCE = /(?:custom_earnings|payroll_adjustments|unlinked):\d+|payroll_field:(?:snapshot:)?\d+:[a-z_]+/
    PAID_TO_SOMEONE = /(?:#{PayrollLiabilityPostingService::FIELD_CATEGORY_MAP.keys.join("|")}):[[:alnum:] ]+/
    # Keys that end with the label as it was typed, colons and all.
    TYPED = /\A(?:
      earning:(?:#{EARNING_SOURCE})(?:\+(?:#{EARNING_SOURCE}))*|untaxed_earning:payroll_field:\d+:[a-z_]+|
      custom_deductions:\d+|payroll_adjustments:\d+:[a-z_]+|employer_contribution:payroll_field:snapshot:\d+:[a-z_]+:[[:alnum:]\x20]+|
      payroll_field:snapshot:\d+:[a-z_]+:(?:#{PAID_TO_SOMEONE}|[a-z_]+)
    ):(?<label>.+)\z/mx
    DEFINED = /\A(?:employer_contribution:)?(?<source>payroll_field|deduction_type):(?<id>\d+):/
    PAYEE = /\A(?:payroll_field:snapshot|payroll_field|deduction_type):\d+:[a-z_]+:(?<category>garnishment|child_support):(?<payee>[[:alnum:] ]+)(?::|\z)/
    LOAN = /\Aloan:(?<id>\d+)\z/
    UNTAXED = /\Auntaxed_earning:(?<id>\d+)\z/
    # Payroll's own name for the deduction type it makes from a payroll field.
    MADE_FROM_FIELD = /\APayroll Field(?:: (?<label>.+) \([^()]+\)| [^:]+: (?<other>.+))\z/
    # What payroll records when nobody entered a payee.
    NO_PAYEE = PayrollLiabilityPostingService::FIELD_CATEGORY_MAP.values.map(&:last).freeze

    def initialize(company, keys)
      @company = company
      @keys = keys.map { |key| bare(key) }
    end

    # fallback: what the payday's own line says, for a key that lost its label.
    def label(key, fallback: nil)
      base = bare(key)
      return category_label(base) if base.start_with?("category:")
      return key == base ? "Pay to get back" : "Contractor pay to get back" if base == "negative_net_pay"

      [ name(base) || fallback || general(base), payee(base) ].compact.uniq(&:downcase).join(" · ")
    end

    private

    def bare(key)
      key.delete_prefix("contractor:")
    end

    def category_label(key)
      _, category, side = key.split(":")
      [ ChoiceRules.label(category), side&.capitalize ].compact.join(" · ")
    end

    def name(key)
      case key
      when "tips_in_paycheck" then "Tips paid in paychecks"
      when /\Ainsurance:/ then "Insurance withheld"
      when /\Aloan:loan_/ then "Loan deduction"
      when LOAN then loans[$~[:id].to_i]
      when UNTAXED then untaxed[$~[:id].to_i]
      when DEFINED then ($~[:source] == "payroll_field" ? fields : deduction_types)[$~[:id].to_i]
      when /:#{ChoiceRules::DIGEST}\z/ then nil
      when TYPED then $~[:label]
      end.presence
    end

    def general(key)
      case key
      when /\Auntaxed_earning:/ then "Reimbursement or untaxed pay"
      when /\Aloan:/ then "Loan repayment"
      when /\Aearning:/ then "Other wages"
      when /\Aemployer_contribution:/ then "Employer contribution"
      else "Other deduction"
      end
    end

    # The key keeps a payee as letters and digits only. Show it as payroll has it.
    def payee(key)
      payees[$~[:payee]] if key.match(PAYEE)
    end

    def payees
      @payees ||= begin
        categories = @keys.filter_map { |key| key[PAYEE, :category] }.uniq
        categories.empty? ? {} : PayrollLiabilityEntry.where(company_id: @company.id, category: categories).where.not(authority: NO_PAYEE)
          .group(:authority).maximum(:id).sort_by(&:last).to_h { |authority, _| [ PayrollJournal::Paycheck.payee_key(authority), authority ] }
      end
    end

    def loans
      @loans ||= names(EmployeeLoan.where(company_id: @company.id), ids(LOAN))
    end

    def fields
      @fields ||= names(PayrollFieldDefinition.where(company_id: @company.id), ids(DEFINED, source: "payroll_field"))
    end

    def deduction_types
      @deduction_types ||= names(DeductionType.where(company_id: @company.id), ids(DEFINED, source: "deduction_type"))
        .transform_values { |name| (made = name.match(MADE_FROM_FIELD)) ? made.captures.compact.first : name }
    end

    def untaxed
      @untaxed ||= names(PayrollItemEarning.joins(:payroll_item).where(payroll_items: { company_id: @company.id }), ids(UNTAXED), :label)
    end

    def ids(pattern, source: nil)
      @keys.filter_map { |key| key.match(pattern) }.select { |match| source.nil? || match[:source] == source }.map { |match| match[:id].to_i }.uniq
    end

    def names(scope, ids, column = :name)
      ids.empty? ? {} : scope.where(id: ids).pluck(:id, column).to_h
    end
  end
end
