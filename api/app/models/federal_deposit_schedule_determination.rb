# frozen_string_literal: true

class FederalDepositScheduleDetermination < ApplicationRecord
  BASES = %w[filed_941 form_944 new_employer].freeze

  belongs_to :company
  belongs_to :reviewed_by, class_name: "User", optional: true
  belongs_to :last_edited_by, class_name: "User", optional: true

  has_many :second_reviews, class_name: "FederalDepositScheduleSecondReview", foreign_key: :determination_id, inverse_of: :determination

  EVIDENCE_FIELDS = %w[
    basis lookback_quarters form_944_line9 basis_source employer_started_on next_day_trigger_on next_day_trigger_source
    prior_year_trigger_on prior_year_no_trigger prior_year_trigger_source prior_quarter_overrides
  ].freeze

  validates :tax_year, inclusion: { in: 2001..9999 }, uniqueness: { scope: :company_id }
  validates :basis, inclusion: { in: BASES }
  validates :basis_source, :next_day_trigger_source, :prior_year_trigger_source, length: { maximum: 500 }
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
    reviewed_by_id.present? && reviewed_at.present? && schedule.present? && prior_year_evidence_complete?
  end

  def reviewed_trigger
    next_day_trigger_on if confirmed?
  end

  def confirm!(reviewer:, version:, override_reason: nil)
    raise ReportValidationError, "Reload the saved evidence before confirming" unless version.to_s == lock_version.to_s
    self_confirmation = last_edited_by_id == reviewer.id
    if last_edited_by_id.blank? || (self_confirmation && !reviewer.super_admin?)
      raise ReportValidationError, "A different staff member must confirm the saved evidence"
    end
    raise ReportValidationError, "This determination is already confirmed" if confirmed?

    reason = override_reason.strip if override_reason.is_a?(String)
    if self_confirmation && !reason.to_s.length.between?(10, 1000)
      raise ReportValidationError, "Enter a reason of 10 to 1,000 characters to confirm your own evidence"
    end

    assign_attributes(reviewed_by: reviewer, reviewed_at: Time.current)
    snapshot = attributes.slice(*EVIDENCE_FIELDS, "schedule", "tax_year", "reviewed_at", "reviewed_by_id", "last_edited_by_id").as_json
    if self_confirmation
      snapshot.merge!("single_person_override" => true, "override_reason" => reason, "reviewed_by_name" => reviewer.name)
    end
    self.confirmation_history += [ snapshot ]
    save!
  end

  def second_review!(reviewer:, version:)
    with_lock do
      raise ReportValidationError, "Reload the saved evidence before reviewing" unless version.to_s == lock_version.to_s
      unless needs_second_review? && reviewer.id != reviewed_by_id
        raise ReportValidationError, "A different eligible staff member must review the current single-person confirmation"
      end

      second_reviews.create!(company_id: company_id, confirmation_index: confirmation_index, reviewer: reviewer,
        reviewer_name: reviewer.name, reviewed_at: Time.current)
    end
  end

  def confirmation_snapshot
    index = confirmation_index
    confirmation_history[index] if index
  end

  def needs_second_review?
    confirmed? && confirmation_snapshot&.fetch("single_person_override", false) == true &&
      !second_reviews.exists?(confirmation_index: confirmation_index) &&
      confirmation_history.none? { |event| event["event"] == "second_review" && event["confirmation_index"] == confirmation_index }
  end

  def confirmation_index
    confirmation_history.rindex { |event| event["event"] != "second_review" }
  end

  def filed_line12(key)
    return unless confirmed?

    entry = prior_quarter_overrides[key] || lookback_quarters[key]
    evidence_amount(entry)
  end

  def staff_payload(actor:)
    needs_review = needs_second_review?
    attributes.slice(*EVIDENCE_FIELDS, "reviewed_at", "schedule", "lock_version").merge(
      "form_944_line9" => form_944_line9&.to_s("F"),
      "reviewed_by" => reviewed_by&.name,
      "confirmed" => confirmed?,
      "last_edited_by_current_user" => last_edited_by_id == actor.id,
      "needs_second_review" => needs_review,
      "can_record_second_review" => needs_review && reviewed_by_id != actor.id &&
        StaffRolePolicy.allowed?(actor, :manage_client_administration, company: company)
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

  def prior_year_evidence_complete?
    prior_year_trigger_source.present? &&
      (prior_year_no_trigger ? prior_year_trigger_on.nil? : prior_year_trigger_on&.year == tax_year - 1)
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
    raw_line9 = form_944_line9_before_type_cast
    if raw_line9.present? && !(raw_line9.is_a?(Numeric) ? raw_line9.to_d == raw_line9.to_d.round(2) : raw_line9.to_s.match?(/\A\d{1,10}(?:\.\d{1,2})?\z/))
      errors.add(:form_944_line9, "must be a dollar amount with at most two decimal places")
    end
    if (prior_year_trigger_on.present? || prior_year_no_trigger || prior_year_trigger_source.present? || reviewed_at.present?) &&
        !prior_year_evidence_complete?
      errors.add(:base, "Enter a sourced prior-year trigger date or attest that there was no prior-year next-day obligation")
    end
    if will_save_change_to_confirmation_history? &&
        confirmation_history.take(Array(confirmation_history_in_database).length) != Array(confirmation_history_in_database)
      errors.add(:confirmation_history, "is append-only")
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
