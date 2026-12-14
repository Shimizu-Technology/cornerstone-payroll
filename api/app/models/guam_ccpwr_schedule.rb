# frozen_string_literal: true

# One effective-dated Guam Department of Labor (GDOL) Common Construction
# Prevailing Wage Rate (CCPWR) row for an H-2B construction occupation
# (docs/certified-payroll/BUILD_PLAN.md CP-4.1, SPEC.md §4.3 item 11).
#
# GDOL's notice applies a schedule to H-2B temporary labor certifications
# FILED on or after its effective date; certifications approved earlier keep
# their prior rates for their duration. Lookups here are by date only, so
# CP-4.3 must pass the certification's filing date (and honour a worker's
# existing certification), not the work date, before wiring rates into pay.
#
# Global reference data (RlsTables::RLS_GLOBAL_TABLES), not company data.
# Read-only in application code (#readonly? on persisted records, plus
# payroll_app SELECT-only grants) and append-only in PostgreSQL
# (guam_ccpwr_schedules_append_only allows only closing an open-ended version
# once by migration when GDOL publishes a new biennial schedule).
class GuamCcpwrSchedule < ApplicationRecord
  class NotFound < StandardError; end
  class MissingTradeError < NotFound; end

  OCCUPATION_KEY_FORMAT = /\A[a-z0-9]+(?:_[a-z0-9]+)*\z/
  SHA256_FORMAT = /\A[0-9a-f]{64}\z/
  HTTPS_URL_FORMAT = %r{\Ahttps://\S+\z}
  STRING_LIMITS = {
    occupation_key: 80,
    occupation_name: 160,
    source_url: 500,
    source_reference: 500
  }.freeze

  belongs_to :approved_by, class_name: "User", optional: true

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "guam_ccpwr_schedules are read-only" }

  validates :occupation_key, presence: true, format: { with: OCCUPATION_KEY_FORMAT },
    length: { maximum: STRING_LIMITS[:occupation_key] }
  validates :occupation_name, presence: true, length: { maximum: STRING_LIMITS[:occupation_name] }
  validates :version, numericality: { only_integer: true, greater_than: 0 }
  validates :hourly_rate, numericality: { greater_than: 0 }
  validates :effective_from, :source_document_date, :approved_at, presence: true
  validates :source_url, presence: true, format: { with: HTTPS_URL_FORMAT },
    length: { maximum: STRING_LIMITS[:source_url] }
  validates :source_sha256, presence: true, format: { with: SHA256_FORMAT }
  validates :source_reference, presence: true, length: { maximum: STRING_LIMITS[:source_reference] }
  validate :effective_range
  validate :occupation_name_shape
  validate :source_reference_trimmed
  validate :no_overlapping_effective_range

  scope :for_occupation, ->(occupation_key) { where(occupation_key: occupation_key.to_s) }
  scope :effective_on, lambda { |date|
    where(effective_from: ..date).where("effective_to IS NULL OR effective_to >= ?", date)
  }
  scope :ordered, -> { order(:occupation_key, version: :desc) }

  def readonly?
    persisted?
  end

  # Returns the effective GuamCcpwrSchedule row for a trade key (String/Symbol)
  # or CertifiedPayrollClassification on the given date. Raises MissingTradeError
  # when the classification has no CCPWR occupation mapping or the occupation
  # does not exist in the schedule, and NotFound when the occupation exists but
  # has no row in effect on that date.
  def self.for(trade_or_classification, on:)
    occupation_key = extract_occupation_key!(trade_or_classification)
    date = coerce_date!(on)

    row = for_occupation(occupation_key).effective_on(date).order(version: :desc).first
    return row if row

    if for_occupation(occupation_key).exists?
      raise NotFound, "No Guam CCPWR rate for #{occupation_key} is in effect on #{date.iso8601}"
    end

    raise MissingTradeError, "Unknown Guam CCPWR occupation: #{occupation_key}"
  end

  def self.rate_for(trade_or_classification, on:)
    self.for(trade_or_classification, on: on).hourly_rate
  end

  def self.effective_schedule(on:)
    date = coerce_date!(on)
    effective_on(date).order(:occupation_key).to_a
  end

  def self.extract_occupation_key!(trade_or_classification)
    if trade_or_classification.is_a?(CertifiedPayrollClassification)
      key = trade_or_classification.guam_ccpwr_occupation_key.to_s.strip
      if key.empty?
        raise MissingTradeError,
          "Classification #{trade_or_classification.code} (#{trade_or_classification.name}) is not mapped to a Guam CCPWR occupation"
      end
      return key
    end

    key = trade_or_classification.to_s.strip
    raise MissingTradeError, "Guam CCPWR occupation key is required" if key.empty?

    key
  end
  private_class_method :extract_occupation_key!

  def self.coerce_date!(value)
    raise ArgumentError, "Effective date is required" if value.nil? || !value.respond_to?(:to_date)

    date = value.to_date
    raise ArgumentError, "Effective date is required" unless date.is_a?(Date)

    date
  rescue Date::Error => e
    raise ArgumentError, "Invalid effective date: #{e.message}"
  end
  private_class_method :coerce_date!

  private

  def effective_range
    return if effective_from.blank? || effective_to.blank? || effective_to >= effective_from

    errors.add(:effective_to, "must be on or after the effective-from date")
  end

  def occupation_name_shape
    return if occupation_name.blank?

    errors.add(:occupation_name, "cannot have leading or trailing spaces") if occupation_name != occupation_name.strip
    errors.add(:occupation_name, "cannot contain control characters") if occupation_name.match?(/[[:cntrl:]]/)
  end

  def source_reference_trimmed
    return if source_reference.blank?

    errors.add(:source_reference, "cannot have leading or trailing spaces") if source_reference != source_reference.strip
  end

  def no_overlapping_effective_range
    return if occupation_key.blank? || effective_from.blank?
    return if effective_to.present? && effective_to < effective_from

    scope = self.class.for_occupation(occupation_key)
    scope = scope.where.not(id: id) if persisted?
    scope = scope.where("effective_to IS NULL OR effective_to >= ?", effective_from)
    scope = scope.where(effective_from: ..effective_to) if effective_to.present?
    errors.add(:base, "overlaps an existing Guam CCPWR schedule for #{occupation_key}") if scope.exists?
  end
end
