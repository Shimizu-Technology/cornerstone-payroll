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
      "ssn" => "SSN",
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
    # Any key naming an SSN or TIN, at any depth. Mirrors the database checks
    # in 20261206010000 so a rejected value never reaches the column.
    FORBIDDEN_KEY_PATTERN = /\A(?:.*_)?(?:ssn|tin)(?:_.*)?\z|social_security_number|taxpayer_identification_number/i
    # SSN-shaped text: 123-45-6789, 123 45 6789, or 9 digits in a row
    # anywhere in the text ("SSN was 123456789").
    SSN_TEXT_PATTERN = /(?<!\d)\d{3}[-\s]\d{2}[-\s]\d{4}(?!\d)|(?:\A|[^0-9])\d{9}(?:[^0-9]|\z)/
    # Canonical stored money ("123456789.00"). Only a box amount (a money
    # field or a Box 12 code amount) is exempt from the 9-digit check; free
    # text such as names, reasons, and confirmation numbers never is.
    CANONICAL_MONEY_PATTERN = /\A-?\d+\.\d{2}\z/
    SSN_REDACTION = "[REDACTED]"
    MONEY_TEXT_PATTERN = /\A-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\z/

    module_function

    def empty_values
      normalize({})
    end

    # Returns a canonical hash with every field present. Raises InvalidValue
    # with a staff-readable message on malformed input.
    def normalize(raw)
      values = checked_keys(raw)

      result = {}
      NAME_FIELDS.each { |field| result[field] = normalize_name(values[field], field) }
      MONEY_FIELDS.each { |field| result[field] = money_string(parse_money(values[field], field)) }
      result["box12"] = normalize_box12(values["box12"])
      result["box13"] = normalize_box13(values["box13"])
      result["box14b"] = normalize_box14b(values["box14b"])
      result
    end

    # Leaf-level partial values for a verified outside adjustment: only the
    # Box 12 codes and Box 13 checkboxes given are kept, and a Box 12 amount
    # of 0.00 removes that code when merged.
    def normalize_partial(raw)
      values = checked_keys(raw)
      values.to_h do |field, value|
        normalized = case field
        when *NAME_FIELDS then normalize_name(value, field)
        when *MONEY_FIELDS then money_string(parse_money(value, field))
        when "box12" then normalize_box12(value, keep_zero: true)
        when "box13" then normalize_box13(value, partial: true)
        else normalize_box14b(value)
        end
        [ field, normalized ]
      end
    end

    # Leaf-level Correct changes between two canonical hashes, in the
    # normalize_partial shape.
    def leaf_changes(before, after)
      changed_fields(before, after).to_h do |field|
        value = case field
        when "box12"
          (before["box12"].keys | after["box12"].keys).sort.each_with_object({}) do |code, acc|
            acc[code] = after["box12"].fetch(code, "0.00") unless before["box12"][code] == after["box12"][code]
          end
        when "box13"
          BOX13_FIELDS.each_with_object({}) { |box, acc| acc[box] = after["box13"][box] unless before["box13"][box] == after["box13"][box] }
        else
          after[field].deep_dup
        end
        [ field, value ]
      end
    end

    # Applies a leaf-level partial to canonical values, keeping untouched
    # Box 12 codes and Box 13 checkboxes.
    def merge_partial(values, partial)
      merged = values.deep_dup
      partial.each do |field, value|
        merged[field] = case field
        when "box12"
          merged["box12"].merge(value).reject { |_code, amount| BigDecimal(amount.to_s).zero? }.sort.to_h
        when "box13"
          merged["box13"].merge(value)
        else
          value.deep_dup
        end
      end
      merged
    end

    def ssn_text?(value)
      value.is_a?(String) && value.match?(SSN_TEXT_PATTERN)
    end

    # Replaces SSN-shaped text with a fixed token, for values this system
    # did not validate (filing confirmation numbers, proof file names).
    def redact_ssn_text(value)
      return value unless value.is_a?(String)

      value.gsub(/(?<!\d)(?:\d{3}[-\s]\d{2}[-\s]\d{4}|\d{9})(?!\d)/, SSN_REDACTION)
    end

    # True when any string or key at any depth looks like an SSN, or any
    # number's whole part has nine digits. Keys are checked as text too, so
    # an SSN cannot hide in a key name. Free text has no money exemption.
    def contains_ssn?(value)
      case value
      when Hash then value.any? { |key, entry| ssn_key?(key) || contains_ssn?(entry) }
      when Array then value.any? { |entry| contains_ssn?(entry) }
      when Numeric then value.abs >= 100_000_000 && value.abs < 1_000_000_000
      else ssn_text?(value)
      end
    end

    # contains_ssn? for W-2c box values (Previously Reported, Correct, delta,
    # or an adjustment's partial values): a canonical amount is allowed only
    # directly under a money field or a valid Box 12 code. Mirrors the database
    # checks in 20261206010000.
    def box_values_contain_ssn?(values)
      return contains_ssn?(values) unless values.is_a?(Hash)

      values.any? do |key, entry|
        next true if ssn_key?(key)

        case key.to_s
        when *MONEY_FIELDS then !money_amount?(entry) && contains_ssn?(entry)
        when "box12"
          next contains_ssn?(entry) unless entry.is_a?(Hash)

          entry.any? { |code, amount| ssn_key?(code) || (!(code.to_s.match?(BOX12_CODE_PATTERN) && money_amount?(amount)) && contains_ssn?(amount)) }
        else contains_ssn?(entry)
        end
      end
    end

    # Recorded baseline adjustments: only each adjustment's "values" holds
    # box amounts; its reason, proof reference, and dates are free text.
    def baseline_adjustments_contain_ssn?(adjustments)
      return contains_ssn?(adjustments) unless adjustments.is_a?(Array)

      adjustments.any? do |entry|
        next contains_ssn?(entry) unless entry.is_a?(Hash)

        entry.any? { |key, value| ssn_key?(key) || (key.to_s == "values" ? box_values_contain_ssn?(value) : contains_ssn?(value)) }
      end
    end

    def ssn_key?(key)
      key.to_s.match?(FORBIDDEN_KEY_PATTERN) || ssn_text?(key.to_s)
    end

    def money_amount?(value)
      value.is_a?(String) && value.match?(CANONICAL_MONEY_PATTERN)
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

      text = raw.is_a?(String) ? raw.strip : raw.to_s
      unless text.match?(MONEY_TEXT_PATTERN)
        raise InvalidValue, "#{label(field)} must be a dollar amount with at most two decimals and commas only between thousands"
      end
      text = text.delete(",")

      amount = BigDecimal(text)
      raise InvalidValue, "#{label(field)} cannot be negative" if amount.negative? && !allow_negative
      raise InvalidValue, "#{label(field)} is too large" if amount.abs > MONEY_MAX

      amount
    end

    # Rejected input is echoed only when it is short and holds no SSN-like
    # digit run, so error messages and logs never repeat an SSN.
    def echo(value)
      text = value.to_s
      text.length <= 40 && !text.match?(/\d{3}\D?\d{2}\D?\d{4}/) ? text : "(value hidden)"
    end

    # Also labels resolver leaves: "box12.AA", "box13.retirement_plan".
    def label(field)
      field = field.to_s
      return "Box 12 code #{field.delete_prefix('box12.')}" if field.start_with?("box12.")
      return "Box 13 #{field.delete_prefix('box13.').humanize(capitalize: false)}" if field.start_with?("box13.")

      BOX_LABELS.fetch(field, field.humanize)
    end

    def checked_keys(raw)
      values = stringify(raw)
      forbidden = values.keys.any? { |key| key.match?(FORBIDDEN_KEY_PATTERN) }
      raise InvalidValue, "SSNs cannot be stored in W-2c box values" if forbidden

      unknown = values.keys - CANONICAL_FIELDS
      raise InvalidValue, "Unknown W-2c field: #{echo(unknown.first)}" if unknown.any?

      values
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
      raise InvalidValue, "#{field.humanize} cannot contain an SSN" if ssn_text?(text)

      text
    end

    def normalize_box12(raw, keep_zero: false)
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

      # Check every normalized code before zero amounts are dropped, so a
      # zero row cannot hide a duplicate.
      seen = Set.new
      entries.each_with_object({}) do |(code, amount), acc|
        code = code.to_s.strip.upcase
        raise InvalidValue, "Box 12 code #{echo(code).inspect} is not a valid code" unless code.match?(BOX12_CODE_PATTERN)
        raise InvalidValue, "Box 12 code #{code} is listed twice" unless seen.add?(code)

        value = parse_money(amount, "Box 12 code #{code}")
        acc[code] = money_string(value) if keep_zero || !value.zero?
      end.sort.to_h
    end

    def normalize_box13(raw, partial: false)
      values = raw.nil? || raw == "" ? {} : stringify(raw)
      unknown = values.keys - BOX13_FIELDS
      raise InvalidValue, "Unknown Box 13 checkbox: #{echo(unknown.first)}" if unknown.any?

      fields = partial ? BOX13_FIELDS & values.keys : BOX13_FIELDS
      fields.index_with { |field| ActiveModel::Type::Boolean.new.cast(values[field]) == true }
    end

    def normalize_box14b(raw)
      return [] if raw.nil? || raw == ""
      raise InvalidValue, "Box 14b must be a list of occupation codes" unless raw.is_a?(Array)

      codes = raw.map { |code| code.to_s.strip }.reject(&:empty?).uniq
      raise InvalidValue, "Box 14b holds at most #{BOX14B_LIMIT} occupation codes" if codes.length > BOX14B_LIMIT
      codes.each do |code|
        raise InvalidValue, "Box 14b occupation code #{echo(code).inspect} must be three digits" unless code.match?(BOX14B_CODE_PATTERN)
      end
      codes.sort
    end
  end
end
