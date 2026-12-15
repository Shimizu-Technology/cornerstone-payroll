# frozen_string_literal: true

# A recurring operation template (#977): a named checklist of non-payroll
# practice work (bookkeeping, compliance, general or custom) that repeats on
# a schedule. Tax admins configure templates and their tasks; clients are
# assigned to them (PracticeClientOperationAssignment) and each period's
# work is a generated PracticeOperationCycle.
#
# payroll templates exist only as migrated, read-only history: payroll runs
# live on the Payroll Run Board.
class PracticeOperationTemplate < ApplicationRecord
  include PracticeOperationRecord

  MAX_PER_ORGANIZATION = 200

  belongs_to :created_by, class_name: "User", optional: true
  has_many :template_tasks, class_name: "PracticeOperationTemplateTask", dependent: :restrict_with_error
  has_many :assignments, class_name: "PracticeClientOperationAssignment", dependent: :restrict_with_error
  has_many :cycles, class_name: "PracticeOperationCycle", dependent: :restrict_with_error

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :name, uniqueness: { scope: :organization_id, case_sensitive: false }
  validates :description, length: { maximum: 2_000 }
  validates :category, inclusion: { in: PracticeOperationRecord::CATEGORIES }
  validates :recurrence_type, inclusion: { in: PracticeOperationRecord::RECURRENCES }
  validates :recurrence_interval, numericality: { only_integer: true, in: 1..366 }, allow_nil: true
  validates :recurrence_interval, presence: { message: "is required for a custom recurrence (days)" },
    if: -> { recurrence_type == "custom" }
  validate :payroll_only_as_history
  validate :category_fixed_once_generated, on: :update

  scope :active, -> { where(is_active: true) }
  scope :ordered, -> { order(Arel.sql("lower(practice_operation_templates.name)"), :id) }

  def payroll?
    category == "payroll"
  end

  private

  def normalize_fields
    self.name = name.to_s.squish.presence
    self.description = description.to_s.strip.presence
    self.recurrence_interval = nil unless recurrence_type == "custom"
  end

  def payroll_only_as_history
    return unless payroll? && !legacy_readonly

    errors.add(:category, :payroll_refused, message: "payroll is handled on the Payroll Run Board, not Operations Boards")
  end

  # A cycle keeps its template's category, so it can't change under them.
  def category_fixed_once_generated
    return unless will_save_change_to_category? && cycles.exists?

    errors.add(:category, "can't change once cycles have been generated")
  end
end
