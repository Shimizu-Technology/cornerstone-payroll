# frozen_string_literal: true

# One effective-dated version of a certified payroll regime's statutory
# parameters (docs/certified-payroll/BUILD_PLAN.md CP-0.2, SPEC.md §4.1 item 0).
# Global, not company data. Append-only: a change is a new version, and the
# certified_payroll_rule_sets_append_only trigger refuses edits except closing
# an open-ended version once. Read through CertifiedPayroll::Rules.
#
# params holds every key in PARAM_TYPES. A key a regime doesn't use is null
# (REGIMES lists which), and source_citations explains every key, including
# why a null key doesn't apply. Decimal values are strings so no float ever
# reaches a calculation. Guam minimum wage is not a parameter here: it stays in
# config/guam_minimum_wages.yml.
class CertifiedPayrollRuleSet < ApplicationRecord
  PARAM_TYPES = {
    "requires_weekly_pay" => :boolean,
    "excess_cash_offsets_fringe_allowed" => :boolean,
    "weekly_ot_threshold_hours" => :positive_integer,
    "daily_ot_threshold_hours" => :positive_integer,
    "ot_multiplier" => :decimal,
    "apprentice_probation_max_days" => :positive_integer,
    "certified_report_due_days_after_payday" => :positive_integer,
    "retention_years_after_prime_completion" => :positive_integer,
    "retention_years_after_pay_date" => :positive_integer,
    "retention_set_by_contract" => :boolean,
    "liquidated_damages_per_day" => :decimal,
    "paid_holidays_per_year" => :non_negative_integer,
    "board_lodging_weekly_cap" => :decimal,
    "monthly_report_due_day" => :day_of_month,
    "exit_clearance_notice_days" => :positive_integer
  }.freeze

  # Keys that may be null in every regime.
  OPTIONAL_KEYS = %w[daily_ot_threshold_hours].freeze
  H2B_ONLY_KEYS = %w[board_lodging_weekly_cap monthly_report_due_day exit_clearance_notice_days].freeze

  # Per regime, the keys that don't apply and must be null. Every other key
  # outside OPTIONAL_KEYS and OPTIONAL_BY_REGIME is required.
  REGIMES = {
    "federal_dbra" => H2B_ONLY_KEYS,
    "govguam_5gca_5801" => %w[apprentice_probation_max_days certified_report_due_days_after_payday
      liquidated_damages_per_day] + H2B_ONLY_KEYS,
    "govguam_ch55" => %w[liquidated_damages_per_day] + H2B_ONLY_KEYS,
    "guam_h2b_ccpwr" => %w[requires_weekly_pay apprentice_probation_max_days certified_report_due_days_after_payday
      retention_years_after_prime_completion liquidated_damages_per_day]
  }.transform_values(&:freeze).freeze
  REGIME_KEYS = REGIMES.keys.freeze

  # Retention for CP-1.8a comes from this data, not code: a record's lock date
  # is the latest, across the project's active regimes, of
  # prime_contract_completed_on + retention_years_after_prime_completion and
  # pay_date + retention_years_after_pay_date (a null term adds nothing). The
  # Guam employer floor of 6 years from the pay date (22 GCA § 3110) is seeded
  # on every Guam regime. federal_dbra may carry a pay-date term but its
  # version 1 doesn't, so a project whose only regime is federal_dbra gets no
  # pay-date floor from these rows; CP-1.8a must decide whether that needs a
  # new federal_dbra version or a company-level floor.
  OPTIONAL_BY_REGIME = { "federal_dbra" => %w[retention_years_after_pay_date].freeze }.freeze

  DECIMAL = /\A\d{1,6}(?:\.\d{1,4})?\z/
  REVIEW_REF = /\ASR-\d+\z/
  CITATION_MAX = 1_000

  belongs_to :approved_by, class_name: "User", optional: true

  validates :regime_key, inclusion: { in: REGIME_KEYS }
  validates :version, numericality: { only_integer: true, greater_than: 0 }
  validates :effective_from, :approved_at, presence: true
  validate :effective_range
  validate :params_match_regime
  validate :every_key_cited
  validate :review_refs_are_sr_ids

  scope :for_regime, ->(regime_key) { where(regime_key: regime_key.to_s) }
  scope :effective_on, lambda { |date|
    where(effective_from: ..date).where("effective_to IS NULL OR effective_to >= ?", date)
  }

  def self.not_applicable_keys(regime_key)
    REGIMES.fetch(regime_key.to_s)
  end

  private

  def effective_range
    return if effective_from.blank? || effective_to.blank? || effective_to >= effective_from

    errors.add(:effective_to, "must be on or after the effective-from date")
  end

  def params_match_regime
    return errors.add(:params, "must be an object") unless params.is_a?(Hash)

    missing = PARAM_TYPES.keys - params.keys
    unknown = params.keys - PARAM_TYPES.keys
    errors.add(:params, "is missing #{missing.join(', ')}") if missing.any?
    errors.add(:params, "has unknown keys #{unknown.join(', ')}") if unknown.any?
    return unless REGIMES.key?(regime_key)

    not_applicable = REGIMES.fetch(regime_key)
    PARAM_TYPES.each do |key, type|
      next unless params.key?(key)

      value = params[key]
      if value.nil?
        errors.add(:params, "#{key} is required for #{regime_key}") unless not_applicable.include?(key) || optional_key?(key)
      elsif not_applicable.include?(key)
        errors.add(:params, "#{key} doesn't apply to #{regime_key} and must be null")
      elsif !valid_value?(type, value)
        errors.add(:params, "#{key} must be #{type.to_s.tr('_', ' ')}")
      end
    end
  end

  def optional_key?(key)
    OPTIONAL_KEYS.include?(key) || OPTIONAL_BY_REGIME.fetch(regime_key, []).include?(key)
  end

  def valid_value?(type, value)
    case type
    when :boolean then [ true, false ].include?(value)
    when :positive_integer then value.is_a?(Integer) && value.positive?
    when :non_negative_integer then value.is_a?(Integer) && !value.negative?
    when :day_of_month then value.is_a?(Integer) && value.between?(1, 28)
    when :decimal then value.is_a?(String) && DECIMAL.match?(value) && BigDecimal(value).positive?
    end
  end

  def every_key_cited
    return errors.add(:source_citations, "must be an object") unless source_citations.is_a?(Hash)

    uncited = PARAM_TYPES.keys.reject do |key|
      citation = source_citations[key]
      citation.is_a?(String) && citation.strip.present? && citation.length <= CITATION_MAX
    end
    errors.add(:source_citations, "must cite #{uncited.join(', ')}") if uncited.any?
    unknown = source_citations.keys - PARAM_TYPES.keys
    errors.add(:source_citations, "has unknown keys #{unknown.join(', ')}") if unknown.any?
  end

  def review_refs_are_sr_ids
    return if review_refs.is_a?(Array) && review_refs.all? { |ref| ref.is_a?(String) && REVIEW_REF.match?(ref) }

    errors.add(:review_refs, "must be a list of SR ids")
  end
end
