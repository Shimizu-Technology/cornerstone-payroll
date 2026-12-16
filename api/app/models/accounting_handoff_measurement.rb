# frozen_string_literal: true

# One logged accounting re-keying session (M4.5 p3.05, #873): how long staff
# took to re-key a payroll into the client's accounting system and how many
# errors they caught. Logged only while payroll.register_import is on; kept
# and readable after it is turned off.
class AccountingHandoffMeasurement < ApplicationRecord
  SWITCH_KEY = ModuleSwitch::REGISTER_IMPORT_KEY
  DEFAULT_TARGET_SYSTEM = "quickbooks"
  TARGET_SYSTEMS = {
    "quickbooks" => "QuickBooks",
    "other" => "Other accounting system"
  }.freeze
  # One week of minutes: anything longer is a typing mistake, not a session.
  MAX_MINUTES = 10_080
  MAX_ERRORS = 10_000
  MAX_NOTES_LENGTH = 2_000

  belongs_to :company
  belongs_to :pay_period, optional: true
  belongs_to :recorded_by, class_name: "User"

  before_validation :normalize_fields

  validates :target_system, inclusion: { in: TARGET_SYSTEMS.keys, message: "must be QuickBooks or another accounting system" }
  validates :minutes_spent, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_MINUTES }
  validates :error_count, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_ERRORS }
  validates :error_notes, length: { maximum: MAX_NOTES_LENGTH }
  validates :recorded_at, presence: true
  validate :company_not_practice_copy
  validate :pay_period_belongs_to_company
  validate :pay_period_committed, on: :create
  validate :recorded_by_in_company_organization, on: :create

  def target_system_label
    TARGET_SYSTEMS.fetch(target_system, target_system)
  end

  private

  def normalize_fields
    self.target_system = target_system.to_s.strip.downcase.presence || DEFAULT_TARGET_SYSTEM
    self.error_notes = error_notes.to_s.strip.presence
  end

  def company_not_practice_copy
    errors.add(:company, "cannot be a practice copy") if company&.practice_copy?
  end

  def pay_period_belongs_to_company
    return if pay_period_id.blank? || company_id.blank?

    errors.add(:pay_period, "must belong to the same client") unless pay_period && pay_period.company_id == company_id
  end

  def pay_period_committed
    return if pay_period.blank? || pay_period.company_id != company_id

    errors.add(:pay_period, "must be a committed payroll") unless pay_period.committed?
  end

  def recorded_by_in_company_organization
    return if recorded_by.blank? || company.blank?

    errors.add(:recorded_by, "must belong to the client's organization") unless recorded_by.organization_id == company.organization_id
  end
end
