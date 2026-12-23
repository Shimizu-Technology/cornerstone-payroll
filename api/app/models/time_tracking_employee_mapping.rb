# frozen_string_literal: true

class TimeTrackingEmployeeMapping < ApplicationRecord
  class IdentityConflict < StandardError; end

  belongs_to :company
  belongs_to :time_tracking_source
  belongs_to :employee

  validates :source_user_id, presence: true
  validates :source_user_id, uniqueness: { scope: [ :company_id, :time_tracking_source_id ] }
  validates :source_user_uuid, uniqueness: { scope: [ :company_id, :time_tracking_source_id ] }, allow_nil: true
  validates :source_user_uuid, format: { with: /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i }, allow_nil: true
  validates :employee_id,
            uniqueness: {
              scope: [ :company_id, :time_tracking_source_id ],
              conditions: -> { where.not(source_user_uuid: nil) }
            },
            if: -> { source_user_uuid.present? }
  validate :employee_belongs_to_company
  validate :source_belongs_to_company
  before_validation :normalize_source_user_uuid
  # A waiting AIRE kiosk PIN belongs to the worker this identity mapped to
  # at import (Timekeeping::KioskLegacyPins). Correcting or removing the
  # mapping expires that row in the same transaction, under the kiosk lock
  # the import and sign-in also take.
  before_save :lock_kiosk_for_legacy_pins, if: :legacy_pin_identity_changing?
  before_destroy :lock_kiosk_for_legacy_pins, if: :aire_source?
  after_save :expire_legacy_kiosk_pins, if: :legacy_pin_identity_changed?
  after_destroy :expire_legacy_kiosk_pins, if: :aire_source?

  def self.resolve_source_identity!(company:, source:, source_user_id:, source_user_uuid:)
    unless source.company_id == company.id
      raise IdentityConflict, "Time tracking source does not belong to this company"
    end
    source_id = source_user_id.to_s
    source_uuid = normalize_uuid(source_user_uuid)
    by_id = find_by(company: company, time_tracking_source: source, source_user_id: source_id)
    return by_id unless source_uuid

    by_uuid = find_by(company: company, time_tracking_source: source, source_user_uuid: source_uuid)
    validate_source_identity!(by_id: by_id, by_uuid: by_uuid, source_user_uuid: source_uuid)

    by_uuid || by_id
  end

  def self.validate_source_identity!(by_id:, by_uuid:, source_user_uuid:)
    source_uuid = normalize_uuid(source_user_uuid)
    return unless source_uuid

    if by_uuid && by_id && by_uuid.id != by_id.id
      raise IdentityConflict, "Time-tracking employee identity conflicts with two saved payroll mappings. Review the employee mappings before importing."
    end
    if by_id&.source_user_uuid.present? && normalize_uuid(by_id.source_user_uuid) != source_uuid
      raise IdentityConflict, "The time-tracking employee ID is already linked to a different permanent identity. Review the employee mapping before importing."
    end
  end

  def self.normalize_uuid(value)
    value.to_s.strip.downcase.presence
  end

  private

  def aire_source?
    time_tracking_source&.source_type == Timekeeping::KioskLegacyPins::SOURCE
  end

  def legacy_pin_identity_changing?
    persisted? && aire_source? && (will_save_change_to_employee_id? || will_save_change_to_source_user_id?)
  end

  def legacy_pin_identity_changed?
    aire_source? && !previously_new_record? && (saved_change_to_employee_id? || saved_change_to_source_user_id?)
  end

  def lock_kiosk_for_legacy_pins
    Timekeeping::KioskLockout.acquire!(company_id)
  end

  def expire_legacy_kiosk_pins
    ids = [ source_user_id, source_user_id_before_last_save, attribute_in_database(:source_user_id) ]
    Timekeeping::KioskLegacyPins.expire_for_mapping_change!(company_id: company_id, source_user_ids: ids)
  end

  def normalize_source_user_uuid
    self.source_user_uuid = self.class.normalize_uuid(source_user_uuid)
  end

  def source_belongs_to_company
    return if time_tracking_source.nil? || time_tracking_source.company_id == company_id

    errors.add(:time_tracking_source, "must belong to the same company")
  end

  def employee_belongs_to_company
    return if employee.nil? || employee.company_id == company_id

    errors.add(:employee, "must belong to the same company")
  end
end
