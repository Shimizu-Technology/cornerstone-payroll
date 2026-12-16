# frozen_string_literal: true

# One trade's hourly rates on one wage determination revision (docs/certified-
# payroll/BUILD_PLAN.md CP-0.4, SPEC.md §4.1 item 5a): basic and fringe, with
# the conformance fields for a classification the determination doesn't list
# (the SF-1444 workflow is CP-2.5). A rate keeps its revision and classification;
# a different classification is a new row. Written only through
# CertifiedPayroll::WageDeterminationSetup. CP-1.3a makes a rate a frozen line
# used immutable.
class CertifiedPayrollWdRate < ApplicationRecord
  CONFORMANCE_STATUSES = %w[none pending_dol approved denied].freeze
  MAX_RATE = 10_000
  RATE_ATTRIBUTES = %i[basic_hourly_rate fringe_hourly_rate].freeze

  belongs_to :company
  belongs_to :wage_determination, class_name: "CertifiedPayrollWageDetermination", inverse_of: :rates
  belongs_to :classification, class_name: "CertifiedPayrollClassification"
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id

  validates :basic_hourly_rate, numericality: { greater_than: 0, less_than_or_equal_to: MAX_RATE }
  validates :fringe_hourly_rate, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_RATE }
  validates :conformance_sf1444_status, inclusion: { in: CONFORMANCE_STATUSES }
  validates :is_conformance, inclusion: { in: [ true, false ] }
  validates :classification_id, uniqueness: { scope: :wage_determination_id, message: "already has a rate on this wage determination" }
  validate :rates_have_at_most_four_decimals
  validate :conformance_fields_consistent
  validate :retroactive_date_is_a_date
  validate :scoped_to_company
  validate :classification_active_when_added, on: :create

  scope :ordered, -> { joins(:classification).order(Arel.sql("lower(certified_payroll_classifications.name)"), :id) }

  private

  # numeric(12,4) would round a longer value silently, so check what was entered.
  def rates_have_at_most_four_decimals
    RATE_ATTRIBUTES.each do |attribute|
      raw = read_attribute_before_type_cast(attribute.to_s)
      next if raw.nil? || raw.to_s.strip.empty?

      decimal = begin
        BigDecimal(raw.to_s)
      rescue ArgumentError, TypeError
        next
      end
      errors.add(attribute, "can have at most 4 decimal places") if decimal != decimal.round(4)
    end
  end

  def conformance_fields_consistent
    return if is_conformance

    errors.add(:conformance_sf1444_status, "applies only to a conformed rate") if conformance_sf1444_status != "none"
    errors.add(:conformance_retroactive_from, "applies only to a conformed rate") if conformance_retroactive_from.present?
  end

  def retroactive_date_is_a_date
    raw = read_attribute_before_type_cast("conformance_retroactive_from")
    return if raw.nil? || raw.to_s.strip.empty?

    errors.add(:conformance_retroactive_from, "isn't a valid date (use YYYY-MM-DD)") unless conformance_retroactive_from.is_a?(Date)
  end

  def scoped_to_company
    return if company_id.blank?

    errors.add(:wage_determination, "isn't one of this company's wage determinations") if wage_determination && wage_determination.company_id != company_id
    errors.add(:classification, "isn't one of this company's classifications") if classification && classification.company_id != company_id
  end

  def classification_active_when_added
    errors.add(:classification, "is archived; restore it before adding a rate") if classification&.archived?
  end
end
