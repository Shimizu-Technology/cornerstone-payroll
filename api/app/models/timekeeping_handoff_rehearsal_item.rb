# frozen_string_literal: true

# Append-only per-item verdict inside a TimekeepingHandoffRehearsal (p3.17,
# #890). Captures the check category, blocking code, explicit disposition,
# owner, Guam wage deadline, paying path proof, and original evidence checksum.
class TimekeepingHandoffRehearsalItem < ApplicationRecord
  CHECK_CODES = %w[
    unexplained_difference undelivered_payment delayed_receipt
    precreated_draft published_calendar legacy_item_routed_forward
  ].freeze
  STATUSES = %w[blocking cleared accounted pinned fenced verified].freeze
  PAYING_PATHS = %w[
    none legacy_settlement native_next_regular
    native_corrective_paycheck not_payable conflict_multiple_paths
  ].freeze
  SHA256_FORMAT = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :rehearsal, class_name: "TimekeepingHandoffRehearsal", inverse_of: :items
  belongs_to :owner_user, class_name: "User", optional: true

  scope :blocking_only, -> { where(blocking: true) }
  scope :for_check, ->(code) { where(check_code: code.to_s) }

  validates :check_code, inclusion: { in: CHECK_CODES }
  validates :item_key, presence: true, length: { maximum: 200 },
    uniqueness: { scope: %i[rehearsal_id check_code] }
  validates :source_record_type, presence: true, length: { maximum: 120 }
  validates :source_record_id, presence: true, length: { maximum: 160 }
  validates :status, inclusion: { in: STATUSES }
  validates :blocking, inclusion: { in: [ true, false ] }
  validates :disposition, presence: true, length: { maximum: 200 }
  validates :paying_path, inclusion: { in: PAYING_PATHS }
  validates :paying_path_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :evidence_checksum, format: { with: SHA256_FORMAT }, allow_nil: true
  validate :blocking_fields_consistent
  validate :rehearsal_matches_company

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Clock handoff rehearsal items are append-only evidence" }

  def readonly?
    persisted?
  end

  private

  def blocking_fields_consistent
    if blocking? && status != "blocking"
      errors.add(:status, "must be blocking when blocking is true")
    elsif !blocking? && status == "blocking"
      errors.add(:blocking, "must be true when status is blocking")
    end

    if blocking? && blocking_code.blank?
      errors.add(:blocking_code, "must be present when blocking is true")
    elsif !blocking? && blocking_code.present?
      errors.add(:blocking_code, "must be absent when blocking is false")
    end
  end

  def rehearsal_matches_company
    return unless rehearsal && rehearsal.company_id != company_id

    errors.add(:rehearsal, "must belong to the same company")
  end
end
