# frozen_string_literal: true

# A manager (by user) or worker (by employee) acknowledged one cutoff notice
# at one stage (p3.06, #879). The notice is the pay period, notice version and
# cutoff time together, so a moved cutoff or a later stage needs a new one.
class TimekeepingCutoffAcknowledgement < ApplicationRecord
  STAGES = %w[48h 24h 4h locked].freeze
  STAFF_SURFACES = %w[staff supervisor client].freeze
  WORKER_SURFACES = %w[kiosk phone].freeze

  belongs_to :company
  belongs_to :pay_period
  belongs_to :user, optional: true
  belongs_to :employee, optional: true

  validates :stage, inclusion: { in: STAGES }
  validates :surface, inclusion: { in: STAFF_SURFACES + WORKER_SURFACES }
  validates :cutoff_at, :acknowledged_at, presence: true
  validate :one_actor_for_surface

  before_destroy { throw(:abort) }

  def readonly?
    persisted?
  end

  private

  def one_actor_for_surface
    staff = user_id.present? && employee_id.nil? && STAFF_SURFACES.include?(surface)
    worker = employee_id.present? && user_id.nil? && WORKER_SURFACES.include?(surface)
    errors.add(:base, "Acknowledgment needs exactly one manager or worker") unless staff || worker
  end
end
