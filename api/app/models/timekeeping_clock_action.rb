# frozen_string_literal: true

class TimekeepingClockAction < ApplicationRecord
  ACTION_TYPES = %w[clock_in clock_out break_start break_end record_exception manual_recovery attest_exception].freeze
  PUNCH_REQUIRED_ACTION_TYPES = %w[clock_in clock_out].freeze
  CAPTURE_CHANNELS = %w[phone manual_recovery employer_review kiosk].freeze
  OUTCOME_KINDS = %w[succeeded rejected].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift", optional: true
  belongs_to :punch, class_name: "TimekeepingPunch", optional: true
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession", optional: true

  before_validation :assign_employee_from_subject

  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :action_type, inclusion: { in: ACTION_TYPES }
  validates :outcome_kind, inclusion: { in: OUTCOME_KINDS }
  validates :action_key, presence: true, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :response_status, numericality: { only_integer: true }
  validates :actor_user, :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :actor_user, presence: true, if: -> { %w[manual_recovery employer_review].include?(capture_channel) }
  validates :kiosk_device, :kiosk_session, :employee, presence: true, if: -> { capture_channel == "kiosk" }
  validates :employee_account_link, absence: true, if: -> { capture_channel == "employer_review" }
  validates :punch, absence: true, if: -> { capture_channel == "employer_review" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :channel_actor_fields_consistent
  validate :attestation_channel_matches_action
  validate :outcome_fields_consistent
  validate :tenant_relations_match

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def channel_actor_fields_consistent
    if capture_channel == "kiosk"
      errors.add(:actor_user, "must be blank for kiosk actions") if actor_user_id.present?
      errors.add(:employee_account_link, "must be blank for kiosk actions") if employee_account_link_id.present?
    else
      errors.add(:kiosk_device, "must be blank for non-kiosk actions") if kiosk_device_id.present?
      errors.add(:kiosk_session, "must be blank for non-kiosk actions") if kiosk_session_id.present?
    end
  end

  def attestation_channel_matches_action
    return if (action_type == "attest_exception") == (capture_channel == "employer_review")

    errors.add(:capture_channel, "must be employer review only for attestation actions")
  end

  def outcome_fields_consistent
    case outcome_kind
    when "succeeded"
      unless response_status.is_a?(Integer) && response_status.between?(200, 299)
        errors.add(:response_status, "must be 2xx for succeeded outcomes")
      end
      errors.add(:shift, "must be present for succeeded outcomes") if shift_id.nil?
      if PUNCH_REQUIRED_ACTION_TYPES.include?(action_type) && punch_id.nil?
        errors.add(:punch, "must be present for succeeded outcomes")
      end
    when "rejected"
      errors.add(:response_status, "must be 409 for rejected outcomes") unless response_status == 409
      errors.add(:shift, "must be blank for rejected outcomes") if shift_id.present?
      errors.add(:punch, "must be blank for rejected outcomes") if punch_id.present?
    end
  end

  def tenant_relations_match
    if clock_subject && company_id && clock_subject.company_id != company_id
      errors.add(:clock_subject, "must belong to the same company")
    end
    if clock_subject && employee_id && clock_subject.employee_id != employee_id
      errors.add(:employee, "must match the clock subject")
    end
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
    if punch && (punch.company_id != company_id || punch.shift_id != shift_id ||
        punch.clock_subject_id != clock_subject_id || punch.punch_type != action_type ||
        punch.capture_channel != capture_channel || punch.client_action_key != action_key ||
        punch.actor_user_id != actor_user_id || punch.employee_account_link_id != employee_account_link_id ||
        punch.kiosk_device_id != kiosk_device_id || punch.kiosk_session_id != kiosk_session_id)
      errors.add(:punch, "must match company, shift, clock subject, action type, channel, key, actor, and link")
    end
    if kiosk_device && company_id && kiosk_device.company_id != company_id
      errors.add(:kiosk_device, "must belong to the same company")
    end
    if kiosk_session && company_id
      if kiosk_session.company_id != company_id ||
          (kiosk_device_id && kiosk_session.kiosk_device_id != kiosk_device_id) ||
          (clock_subject_id && kiosk_session.clock_subject_id != clock_subject_id)
        errors.add(:kiosk_session, "must match company, kiosk device, and clock subject")
      end
    end
    if employee_account_link && company_id
      if employee_account_link.company_id != company_id
        errors.add(:employee_account_link, "must belong to the same company")
      elsif employee_id && employee_account_link.employee_id != employee_id
        errors.add(:employee_account_link, "must belong to the same employee")
      elsif clock_subject&.employee_id && employee_account_link.employee_id != clock_subject.employee_id
        errors.add(:employee_account_link, "must belong to the same employee")
      elsif actor_user_id && employee_account_link.user_id != actor_user_id
        errors.add(:employee_account_link, "must belong to the actor user")
      end
    end
  end
end
