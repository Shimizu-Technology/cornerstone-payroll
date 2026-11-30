# frozen_string_literal: true

class FederalDepositScheduleDetermination < ApplicationRecord
  BASES = %w[filed_941 form_944 new_employer].freeze

  belongs_to :company
  belongs_to :reviewed_by, class_name: "User", optional: true

  validates :tax_year, inclusion: { in: 2001..9999 }, uniqueness: { scope: :company_id }
  validates :basis, inclusion: { in: BASES }
  validates :basis_source, :next_day_trigger_source, length: { maximum: 500 }
  validates :form_944_line9, numericality: { greater_than_or_equal_to: 0, less_than: 10_000_000_000 }, allow_nil: true
  validate :validate_evidence

  before_validation :derive_schedule

  def self.for_company_year(company:, year:)
    find_by(company: company, tax_year: year)
  end

  def self.lookback_keys(year, basis:)
    quarters = basis == "form_944" ? (1..4).map { |quarter| [ year - 2, quarter ] } :
      [ [ year - 2, 3 ], [ year - 2, 4 ], [ year - 1, 1 ], [ year - 1, 2 ] ]
    quarters.map { |filing_year, quarter| "#{filing_year}_q#{quarter}" }
  end

  def self.override_keys(year)
    [ "#{year - 1}_q4", "#{year}_q1", "#{year}_q2", "#{year}_q3" ]
  end

  def confirmed?
    reviewed_by_id.present? && reviewed_at.present? && schedule.present?
  end

  def reviewed_trigger
    next_day_trigger_on if reviewed_by_id.present? && reviewed_at.present? && next_day_trigger_source.present?
  end

  def filed_line12(key)
    return unless confirmed?

    entry = prior_quarter_overrides[key] || lookback_quarters[key]
    evidence_amount(entry)
  end

  def staff_payload
    attributes.slice(
      "basis", "lookback_quarters", "form_944_line9", "basis_source", "employer_started_on",
      "next_day_trigger_on", "next_day_trigger_source", "prior_quarter_overrides", "reviewed_at", "schedule"
    ).merge(
      "form_944_line9" => form_944_line9&.to_s("F"),
      "reviewed_by" => reviewed_by&.name,
      "confirmed" => confirmed?
    )
  end

  private

  def evidence_amount(entry)
    return unless entry.is_a?(Hash) && entry["source"].is_a?(String) && entry["source"].strip.present? && entry["source"].length <= 500
    return unless entry["line12"].to_s.match?(/\A\d{1,10}(?:\.\d{1,2})?\z/)

    entry["line12"].to_d
  end

  def lookback_total
    return if tax_year.blank? || !lookback_quarters.is_a?(Hash)
    return if basis != "filed_941" && basis_source.blank?
    return form_944_line9 if basis == "form_944" && form_944_line9.present?
    return if basis == "new_employer" && employer_started_on.blank?

    amounts = self.class.lookback_keys(tax_year, basis: basis).map do |key|
      filing_year, quarter = key.split("_q").map(&:to_i)
      quarter_end = Date.new(filing_year, quarter * 3, -1)
      if basis == "new_employer" && quarter_end < employer_started_on
        0.to_d
      else
        evidence_amount(lookback_quarters[key])
      end
    end
    amounts.sum if amounts.none?(&:nil?)
  end

  def derive_schedule
    total = lookback_total
    self.schedule = total && (total > 50_000 ? "semiweekly" : "monthly")
  end

  def validate_evidence
    return if tax_year.blank?

    validate_entries(:lookback_quarters, self.class.lookback_keys(tax_year, basis: basis))
    validate_entries(:prior_quarter_overrides, self.class.override_keys(tax_year))
    if next_day_trigger_on.present? != next_day_trigger_source.present? ||
        (next_day_trigger_on && next_day_trigger_on.year != tax_year)
      errors.add(:next_day_trigger_on, "requires a source and a date within the effective tax year")
    end
    if employer_started_on && employer_started_on.year > tax_year
      errors.add(:employer_started_on, "must be in or before the effective tax year")
    end
    if reviewed_at.present? && schedule.blank?
      errors.add(:base, "Complete the lookback evidence before confirming the schedule")
    end
  end

  def validate_entries(field, keys)
    entries = public_send(field)
    return if entries.is_a?(Hash) && entries.all? { |key, entry| keys.include?(key) && evidence_amount(entry) }

    errors.add(field, "must contain valid quarter keys, nonnegative dollar amounts and source references")
  end
end
