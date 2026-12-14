# frozen_string_literal: true

module CertifiedPayroll
  # Read API for the rule library (docs/certified-payroll/BUILD_PLAN.md CP-0.2).
  # Returns the rule-set version in effect for a regime on a date as an
  # immutable value; callers record #rule_set_id and #version on what they
  # calculate. Raises NotFound rather than guessing when no version covers the
  # date.
  module Rules
    class NotFound < StandardError; end

    RuleSet = Data.define(:rule_set_id, :regime_key, :version, :effective_from, :effective_to, :params) do
      def [](key)
        params.fetch(key.to_s)
      end

      # Decimal-typed parameters as BigDecimal; nil when the key doesn't apply.
      def decimal(key)
        value = self[key]
        value.nil? ? nil : BigDecimal(value)
      end
    end

    module_function

    def for(regime_key, on:)
      regime_key = regime_key.to_s
      raise ArgumentError, "Unknown certified payroll regime: #{regime_key}" unless CertifiedPayrollRuleSet::REGIME_KEYS.include?(regime_key)

      date = on.to_date
      row = CertifiedPayrollRuleSet.for_regime(regime_key).effective_on(date).order(version: :desc).first
      raise NotFound, "No #{regime_key} rule set is in effect on #{date.iso8601}" unless row

      RuleSet.new(rule_set_id: row.id, regime_key: row.regime_key, version: row.version,
        effective_from: row.effective_from, effective_to: row.effective_to, params: deep_freeze(row.params.deep_dup))
    end

    def deep_freeze(value)
      case value
      when Hash then value.each_value { |nested| deep_freeze(nested) }
      when Array then value.each { |nested| deep_freeze(nested) }
      end
      value.freeze
    end
  end
end
