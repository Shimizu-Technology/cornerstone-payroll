# frozen_string_literal: true

class TimekeepingClockSubject < ApplicationRecord
  SUBJECT_KINDS = %w[employee].freeze

  belongs_to :company
  belongs_to :employee, optional: true

  has_many :shifts, class_name: "TimekeepingShift", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :punches, class_name: "TimekeepingPunch", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :breaks, class_name: "TimekeepingBreak", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :shift_exceptions, class_name: "TimekeepingShiftException", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :recovery_events, class_name: "TimekeepingRecoveryEvent", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :clock_actions, class_name: "TimekeepingClockAction", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :shift_corrections, class_name: "TimekeepingShiftCorrection", foreign_key: :clock_subject_id, dependent: :restrict_with_error
  has_many :shift_review_decisions, class_name: "TimekeepingShiftReviewDecision", foreign_key: :clock_subject_id, dependent: :restrict_with_error

  validates :subject_kind, inclusion: { in: SUBJECT_KINDS }
  validates :employee, presence: true, if: -> { subject_kind == "employee" }
  validate :employee_belongs_to_company

  private

  def employee_belongs_to_company
    return unless employee && company_id && employee.company_id != company_id

    errors.add(:employee, "must belong to the same company")
  end
end
