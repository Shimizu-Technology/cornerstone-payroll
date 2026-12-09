# frozen_string_literal: true

# One period of an operation template's work for a tax client (#977),
# generated automatically or by staff (PracticeOperationCycleGenerator).
# Unique per client, template and period_key, so generating twice never
# duplicates a cycle. category is the template's; payroll cycles exist only
# as migrated, read-only history (legacy_readonly), still readable with their
# tasks' time-entry links.
class PracticeOperationCycle < ApplicationRecord
  include PracticeOperationRecord

  STATUSES = %w[active completed cancelled].freeze
  GENERATION_MODES = %w[auto manual legacy_import].freeze

  belongs_to :tax_client
  belongs_to :template, class_name: "PracticeOperationTemplate", foreign_key: :practice_operation_template_id,
    inverse_of: :cycles
  belongs_to :assignment, class_name: "PracticeClientOperationAssignment", foreign_key: :practice_client_operation_assignment_id,
    optional: true, inverse_of: :cycles
  belongs_to :generated_by, class_name: "User", optional: true
  has_many :tasks, class_name: "PracticeOperationTask", dependent: :restrict_with_error, inverse_of: :cycle

  attr_readonly :tax_client_id, :practice_operation_template_id, :practice_client_operation_assignment_id, :category,
    :period_start, :period_end, :period_key

  before_validation :derive_period_key, on: :create

  validates :category, inclusion: { in: PracticeOperationRecord::CATEGORIES }
  validates :cycle_label, presence: true, length: { maximum: 300 }
  validates :period_start, :period_end, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :generation_mode, inclusion: { in: GENERATION_MODES }
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:template) }
  validate { parent_in_same_organization(:assignment) }
  validate :period_valid
  validate :payroll_only_as_history

  scope :recent_first, -> { order(period_start: :desc, id: :desc) }

  # Completed once every task is done, active again when one is reopened; a
  # cancelled cycle stays cancelled. Call it inside the task's transaction.
  def refresh_status!
    return if status == "cancelled"

    statuses = tasks.pluck(:status)
    next_status = statuses.any? && statuses.all?("done") ? "completed" : "active"
    update!(status: next_status) unless status == next_status
  end

  private

  def derive_period_key
    return unless period_start.is_a?(Date) && period_end.is_a?(Date)

    self.period_key = PracticeOperationSchedule::Period.new(period_start, period_end).key
  end

  def period_valid
    return if period_start.nil? || period_end.nil? || period_end >= period_start

    errors.add(:period_end, "must be on or after period_start")
  end

  def payroll_only_as_history
    return unless category == "payroll" && !legacy_readonly

    errors.add(:category, :payroll_refused, message: "payroll cycles stay on the Payroll Run Board")
  end
end
