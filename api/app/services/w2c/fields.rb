# frozen_string_literal: true

require "bigdecimal"

module W2c
  # Canonical W-2GU / W-2c field set for Previously Reported and Correct
  # Information. SSNs never live here: they are stored encrypted on
  # W2cCorrectionItem#before_ssn / #after_ssn.
  module Fields
    class InvalidValue < StandardError; end

    NAME_FIELDS = %w[first_name middle_name last_name suffix].freeze
    REQUIRED_NAME_FIELDS = %w[first_name last_name].freeze
    # Guam Boxes 1-2 report territorial income tax only (Guam DRT).
    GUAM_MONEY_FIELDS = %w[wages_tips_other_comp guam_income_tax_withheld].freeze
    SHARED_MONEY_FIELDS = %w[
      social_security_wages
      social_security_tax_withheld
      medicare_wages_tips
      medicare_tax_withheld
      social_security_tips
      nonqualified_plans
    ].freeze
    MONEY_FIELDS = (GUAM_MONEY_FIELDS + SHARED_MONEY_FIELDS).freeze
    BOX13_FIELDS = %w[statutory_employee retirement_plan third_party_sick_pay].freeze
    CANONICAL_FIELDS = (NAME_FIELDS + MONEY_FIELDS + %w[box12 box13 box14b]).freeze
    # Every field SSA and Guam DRT must agree on before a combined batch.
    SHARED_FIELDS = (CANONICAL_FIELDS - GUAM_MONEY_FIELDS).freeze

    BOX_LABELS = {
      "wages_tips_other_comp" => "Box 1 Wages, tips, other compensation",
      "guam_income_tax_withheld" => "Box 2 Guam income tax withheld",
      "social_security_wages" => "Box 3 Social security wages",
      "social_security_tax_withheld" => "Box 4 Social security tax withheld",
      "medicare_wages_tips" => "Box 5 Medicare wages and tips",
      "medicare_tax_withheld" => "Box 6 Medicare tax withheld",
      "social_security_tips" => "Box 7 Social security tips",
      "nonqualified_plans" => "Box 11 Nonqualified plans"
    }.freeze

    BOX12_CODE_PATTERN = /\A[A-Z]{1,2}\z/
    BOX14B_CODE_PATTERN = /\A\d{3}\z/
    BOX14B_LIMIT = 2
    NAME_MAX_LENGTH = 100
    MONEY_MAX = BigDecimal("9999999999.99")

    FORBIDDEN_KEYS = %w[
      ssn before_ssn after_ssn social_security_number employee_ssn ssn_encrypted tin taxpayer_identification_number
    ].freeze

    module_function

    def empty_values
      normalize({})
    end

    # Returns a canonical hash with every field present. Raises InvalidValue
    # with a staff-readable message on malformed input.
    def normalize(raw)
      values = stringify(raw)
      forbidden = values.keys & FORBIDDEN_KEYS
      raise InvalidValue, "SSNs cannot be stored in W-2c box values" if forbidden.any?

      unknown = values.keys - CANONICAL_FIELDS
      raise InvalidValue, "Unknown W-2c field: #{unknown.first}" if unknown.any?

      result = {}
      NAME_FIELDS.each { |field| result[field] = normalize_name(values[field], field) }
      MONEY_FIELDS.each { |field| result[field] = money_string(parse_money(values[field], field)) }
      result["box12"] = normalize_box12(values["box12"])
      result["box13"] = normalize_box13(values["box13"])
      result["box14b"] = normalize_box14b(values["box14b"])
      result
    end

    def missing_required_names(values)
      REQUIRED_NAME_FIELDS.select { |field| values[field].to_s.strip.empty? }
    end

    def changed_fields(before, after)
      CANONICAL_FIELDS.reject { |field| before[field] == after[field] }
    end

    # Signed Correct - Previously Reported differences for every changed
    # money field and Box 12 code, plus the full changed-field list.
    def delta(before, after)
      result = {}
      MONEY_FIELDS.each do |field|
        diff = parse_money(after[field], field, allow_negative: false) - parse_money(before[field], field, allow_negative: false)
        result[field] = money_string(diff) unless diff.zero?
      end

      codes = (before["box12"].keys | after["box12"].keys).sort
      box12 = codes.each_with_object({}) do |code, acc|
        diff = BigDecimal(after["box12"].fetch(code, "0")) - BigDecimal(before["box12"].fetch(code, "0"))
        acc[code] = money_string(diff) unless diff.zero?
      end
      result["box12"] = box12 if box12.any?

      changed = changed_fields(before, after)
      result["changed_fields"] = changed if changed.any?
      result
    end

    def touches_federal_fica?(before, after, ssn_changed:)
      return true if ssn_changed

      (changed_fields(before, after) & (NAME_FIELDS + SHARED_MONEY_FIELDS + %w[box12 box13 box14b])).any?
    end

    def touches_guam_withholding?(before, after)
      (changed_fields(before, after) & GUAM_MONEY_FIELDS).any?
    end

    def differing_fields(left, right, fields: CANONICAL_FIELDS)
      fields.reject { |field| left[field] == right[field] }
    end

    def money_string(value)
      format("%.2f", value.round(2))
    end

    def parse_money(raw, field, allow_negative: false)
      return BigDecimal("0") if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      text = raw.is_a?(String) ? raw.strip.delete(",") : raw.to_s
      unless text.match?(/\A-?\d+(?:\.\d{1,2})?\z/)
        raise InvalidValue, "#{label(field)} must be a dollar amount with at most two decimals"
      end

      amount = BigDecimal(text)
      raise InvalidValue, "#{label(field)} cannot be negative" if amount.negative? && !allow_negative
      raise InvalidValue, "#{label(field)} is too large" if amount.abs > MONEY_MAX

      amount
    end

    def label(field)
      BOX_LABELS.fetch(field.to_s, field.to_s.humanize)
    end

    def stringify(raw)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      hash = {} if hash.nil?
      raise InvalidValue, "W-2c values must be an object" unless hash.is_a?(Hash)

      hash.transform_keys(&:to_s)
    end

    def normalize_name(raw, field)
      return "" if raw.nil?
      raise InvalidValue, "#{field.humanize} must be text" unless raw.is_a?(String)

      text = raw.squish
      raise InvalidValue, "#{field.humanize} is too long" if text.length > NAME_MAX_LENGTH

      text
    end

    def normalize_box12(raw)
      return {} if raw.nil? || raw == ""

      entries = case raw
      when Array
        raw.map do |entry|
          entry = stringify(entry)
          [ entry["code"], entry["amount"] ]
        end
      else
        stringify(raw).to_a
      end

      entries.each_with_object({}) do |(code, amount), acc|
        code = code.to_s.strip.upcase
        raise InvalidValue, "Box 12 code #{code.inspect} is not a valid code" unless code.match?(BOX12_CODE_PATTERN)
        raise InvalidValue, "Box 12 code #{code} is listed twice" if acc.key?(code)

        value = parse_money(amount, "Box 12 code #{code}")
        acc[code] = money_string(value) unless value.zero?
      end.sort.to_h
    end

    def normalize_box13(raw)
      values = raw.nil? || raw == "" ? {} : stringify(raw)
      unknown = values.keys - BOX13_FIELDS
      raise InvalidValue, "Unknown Box 13 checkbox: #{unknown.first}" if unknown.any?

      BOX13_FIELDS.index_with { |field| ActiveModel::Type::Boolean.new.cast(values[field]) == true }
    end

    def normalize_box14b(raw)
      return [] if raw.nil? || raw == ""
      raise InvalidValue, "Box 14b must be a list of occupation codes" unless raw.is_a?(Array)

      codes = raw.map { |code| code.to_s.strip }.reject(&:empty?).uniq
      raise InvalidValue, "Box 14b holds at most #{BOX14B_LIMIT} occupation codes" if codes.length > BOX14B_LIMIT
      codes.each do |code|
        raise InvalidValue, "Box 14b occupation code #{code.inspect} must be three digits" unless code.match?(BOX14B_CODE_PATTERN)
      end
      codes.sort
    end
  end
end
