# frozen_string_literal: true

module Books
  # What may be saved for each choice key. Two kinds of key:
  #
  # - category:<category>, or category:<category>:<debit|credit> when one side
  #   needs its own account. The side is the line's side before any reversal.
  # - the stable keys PayrollJournal puts on a line it can't classify alone.
  #
  # A key names its fixed parts first and a saved label last, so a label can
  # never be read as another key's treatment or category. A payee comes before
  # the label, as letters, digits and spaces only. A key too long to save keeps
  # its fixed parts, and a digest of the whole key replaces the rest.
  module ChoiceRules
    # treatment => account types it may use (nil: any).
    TREATMENTS = {
      "use_account" => nil,
      "company_advance" => %w[asset],
      "owed_to_lender" => %w[liability],
      "reimbursement_claim" => %w[liability asset],
      "new_expense" => %w[expense],
      "employer_contribution" => %w[liability]
    }.freeze
    # An employer contribution's second account.
    EXPENSE = %w[expense].freeze
    LOAN = %w[company_advance owed_to_lender].freeze
    ACCOUNT = %w[use_account].freeze

    # Well inside what PostgreSQL can index (about 2,700 bytes with the other
    # columns), and never more characters than the column holds.
    MAX_KEY_BYTES = 1000
    DIGEST = /sha256:[0-9a-f]{64}/
    # The parts before any payee or label, for every key that can have one.
    FIXED_PARTS = /\A(?:contractor:)?(?:
      earning|untaxed_earning:payroll_field:\d+:[a-z_]+|custom_deductions:\d+|payroll_adjustments:\d+:[a-z_]+|
      employer_contribution:payroll_field:snapshot:\d+:[a-z_]+|employer_contribution:(?:payroll_field|deduction_type):\d+:[a-z_]+|
      payroll_field:snapshot:\d+:[a-z_]+:[a-z_]+|(?:payroll_field|deduction_type):\d+:[a-z_]+:[a-z_]+
    ):/x

    WAGES = (PayrollItemEarning::CATEGORIES - PayrollEarningsRounding::NON_TAXABLE_CATEGORIES - %w[tips other] + %w[rounding]).freeze
    LIABILITIES = PayrollLiabilityPostingService::CORE_COMPONENTS.except("insurance_employee").values.map(&:second).uniq.freeze
    # Every category a line without an open question can have.
    CATEGORIES = [
      *WAGES.map { |category| "wages_#{category}" }, *WAGES.map { |category| "contractor_#{category}" },
      *LIABILITIES, *LIABILITIES.select { |category| category.end_with?("_employer") }.map { |category| "#{category}_expense" },
      "net_pay", "contractor_net_pay"
    ].freeze
    LABELS = {
      "wages_pto" => "Paid time off wages", "wages_rounding" => "Wage rounding", "contractor_rounding" => "Contractor rounding",
      "contractor_contract_fee" => "Contractor fees", "net_pay" => "Take-home pay", "contractor_net_pay" => "Contractor take-home pay",
      "guam_income_tax_withheld" => "Guam income tax withheld",
      "social_security_employee" => "Social Security withheld", "social_security_employer" => "Social Security, employer share owed",
      "social_security_employer_expense" => "Social Security, employer expense",
      "medicare_employee" => "Medicare withheld", "medicare_employer" => "Medicare, employer share owed",
      "medicare_employer_expense" => "Medicare, employer expense", "additional_medicare_employee" => "Additional Medicare withheld",
      "retirement_employee" => "401(k) withheld", "roth_retirement_employee" => "Roth 401(k) withheld",
      "retirement_employer" => "401(k) employer match owed", "retirement_employer_expense" => "401(k) employer match expense",
      "roth_retirement_employer" => "Roth 401(k) employer match owed",
      "roth_retirement_employer_expense" => "Roth 401(k) employer match expense",
      "tips_in_paycheck" => "Tips paid in paychecks", "untaxed_pay" => "Untaxed pay"
    }.freeze

    module_function

    def label(category)
      return LABELS[category] if LABELS.key?(category)

      case category
      when /\Awages_(.+)/ then "#{$1.humanize} wages"
      when /\Acontractor_(.+)/ then "Contractor #{$1.humanize(capitalize: false)}"
      else category.humanize
      end
    end

    def category_key(category, side = nil)
      [ "category", category, side ].compact.join(":")
    end

    # The key to save for a question. Two long labels never share one, and a
    # label typed to look like a digest gets its own.
    def bounded_key(key)
      return key if key.bytesize <= MAX_KEY_BYTES && !key.match?(/:#{DIGEST}\z/)

      "#{key[FIXED_PARTS]}sha256:#{Digest::SHA256.hexdigest(key)}"
    end

    # The treatments a key may be answered with, or nil for a key payroll never makes.
    def treatments_for(key)
      case key.to_s.delete_prefix("contractor:")
      when /\Acategory:([a-z0-9_]+)(?::(?:debit|credit))?\z/
        ACCOUNT if CATEGORIES.include?($1) && !key.start_with?("contractor:")
      when "negative_net_pay", "tips_in_paycheck", /\Ainsurance:\d+\z/, /\Aearning:.+:.+\z/m, /\Acustom_deductions:\d+:.+\z/m,
          /\Apayroll_adjustments:\d+:(?:pre_tax_deduction|post_tax_deduction):.+\z/m
        ACCOUNT
      when /\Auntaxed_earning:(?:\d+|payroll_field:\d+:[a-z_]+:.+)\z/m then %w[reimbursement_claim new_expense]
      when /\Aloan:(?:loan_deduction:|loan_payment:)?\d+\z/ then LOAN
      when /\A(?:payroll_field|deduction_type):\d+:[a-z_]+:([a-z_]+)(?::(?:[[:alnum:] ]+|#{DIGEST}))?\z/, /\Apayroll_field:snapshot:\d+:[a-z_]+:([a-z_]+):.+\z/m
        $1 == "loan" ? LOAN : ACCOUNT
      when /\Aemployer_contribution:(?:payroll_field|deduction_type):\d+:[a-z_]+:(?:[[:alnum:] ]+|#{DIGEST})\z/,
          /\Aemployer_contribution:payroll_field:snapshot:\d+:[a-z_]+:[[:alnum:] ]+:.+\z/m
        %w[employer_contribution]
      end
    end
  end
end
