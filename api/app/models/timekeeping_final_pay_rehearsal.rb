# frozen_string_literal: true

# A dark-gated rehearsal of a separated worker's final pay (p3.11): the pay
# for time earned on or before the separation date, the statutory deadline,
# delivery evidence and, for disputed wages, both notices, the unconditionally
# paid conceded wages and the amount that stays open. Nothing here pays anyone.
class TimekeepingFinalPayRehearsal < ApplicationRecord
  self.table_name = "timekeeping_final_pay_rehearsals"

  KINDS = %w[discharge resignation].freeze
  STATUSES = %w[calculated delivered disputed_open resolved].freeze
  METHODS = %w[paper_check direct_deposit hand_delivered_check].freeze
  RESOLUTIONS = %w[paid_in_full determined_not_owed director_of_labor_ruling].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :pay_period
  belongs_to :created_by, class_name: "User"
  belongs_to :delivery_recorded_by, class_name: "User", optional: true
  belongs_to :disputed_by, class_name: "User", optional: true
  belongs_to :conceded_recorded_by, class_name: "User", optional: true
  belongs_to :resolved_by, class_name: "User", optional: true
  has_many :events, class_name: "TimekeepingFinalPayRehearsalEvent", foreign_key: :final_pay_rehearsal_id,
    inverse_of: :rehearsal, dependent: :restrict_with_error

  validates :separation_kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :earned_gross_cents, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :calculation_digest, format: { with: /\A[0-9a-f]{64}\z/ }
  validate :tenant_relations_match

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Final pay rehearsals are kept as evidence" }

  def disputed?
    disputed_at.present?
  end

  def worker_notice_recorded?
    worker_notice_recorded_at.present?
  end

  def director_notice_recorded?
    director_notice_recorded_at.present?
  end

  def conceded_paid?
    conceded_delivered_at.present?
  end

  # Nothing conceded means no conceded wages to pay: there is no payment to
  # record, so the dispute is not held open waiting for one.
  def conceded_payment_required?
    conceded_amount_cents.to_i.positive?
  end

  # What a disputed rehearsal still lacks before it can be called compliant.
  def missing_dispute_steps
    return [] unless disputed?

    [].tap do |missing|
      missing << "worker_notice" unless worker_notice_recorded?
      missing << "director_of_labor_notice" unless director_notice_recorded?
      missing << "conceded_wages_paid" if conceded_payment_required? && !conceded_paid?
    end
  end

  private

  def tenant_relations_match
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
    errors.add(:pay_period, "must belong to the same company") if pay_period && pay_period.company_id != company_id
  end
end
