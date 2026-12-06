# frozen_string_literal: true

module W2c
  # Suggests Correct Information for one employee from committed payroll via
  # W2GuAggregator. It only ever proposes after_values (and whether the
  # employee's current SSN on file differs); it never reads or writes
  # Previously Reported values or SSNs.
  class CorrectValueSuggester
    class Unavailable < StandardError; end

    def initialize(company:, tax_year:)
      @company = company
      @tax_year = tax_year.to_i
    end

    def suggest(employee:)
      row = report.fetch(:employees, []).detect { |entry| entry[:employee_id] == employee.id }
      raise Unavailable, "#{employee.full_name} has no committed payroll in #{@tax_year} to suggest from" unless row

      values = W2c::Fields.normalize(
        "first_name" => employee.first_name.to_s,
        "middle_name" => employee.middle_name.to_s,
        "last_name" => employee.last_name.to_s,
        "suffix" => employee.name_suffix.to_s,
        "wages_tips_other_comp" => money(row[:box1_wages_tips_other_comp]),
        "guam_income_tax_withheld" => money(row[:box2_federal_income_tax_withheld]),
        "social_security_wages" => money(row[:box3_social_security_wages]),
        "social_security_tax_withheld" => money(row[:box4_social_security_tax_withheld]),
        "medicare_wages_tips" => money(row[:box5_medicare_wages_tips]),
        "medicare_tax_withheld" => money(row[:box6_medicare_tax_withheld]),
        "social_security_tips" => money(row[:box7_social_security_tips]),
        "nonqualified_plans" => "0.00",
        "box12" => Array(row[:box12]).to_h { |entry| [ entry[:code].to_s, money(entry[:amount]) ] },
        "box13" => {
          "statutory_employee" => row[:box13_statutory_employee] == true,
          "retirement_plan" => row[:box13_retirement_plan] == true,
          "third_party_sick_pay" => row[:box13_third_party_sick_pay] == true
        },
        "box14b" => Array(row[:box14b_tipped_occupation_codes]).map(&:to_s).select { |code| code.match?(W2c::Fields::BOX14B_CODE_PATTERN) }
      )

      {
        after_values: values,
        employee_ssn_on_file: employee.valid_filing_ssn?,
        employee_ssn_masked: W2c::Ssn.mask(employee.ssn_encrypted),
        source: "w2_gu_aggregator",
        note: "Suggested Correct Information only. Previously Reported values are never changed by this suggestion."
      }
    end

    private

    def report
      @report ||= W2GuAggregator.new(@company, @tax_year).generate
    rescue W2GuAggregator::MissingWageBase, ArgumentError => e
      raise Unavailable, e.message
    end

    def money(value)
      W2c::Fields.money_string(BigDecimal(value.to_s))
    end
  end
end
