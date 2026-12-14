# frozen_string_literal: true

# One task of an operation template (#977). dependency_template_task_ids
# lists other tasks of the same template that must be done first (no
# cycles); the due offset places the generated task's due date a number of
# calendar or Guam business days from the cycle's period start or end
# (PracticeOperationSchedule). Generated tasks copy the title, description,
# position, evidence flag and default assignee.
#
# The dependency IDs stay native IDs in a bigint[] so the Phase 4 importer can
# remap them through legacy_tax_id_mappings (practice_operation_template_task).
class PracticeOperationTemplateTask < ApplicationRecord
  include PracticeOperationRecord

  MAX_PER_TEMPLATE = 100
  OFFSET_UNITS = %w[days business_days].freeze
  OFFSET_FROM = %w[period_start period_end].freeze
  OFFSET_FIELDS = %w[due_offset_value due_offset_unit due_offset_from].freeze

  belongs_to :template, class_name: "PracticeOperationTemplate", foreign_key: :practice_operation_template_id,
    inverse_of: :template_tasks
  belongs_to :default_assignee, class_name: "User", optional: true
  has_many :operation_tasks, class_name: "PracticeOperationTask", dependent: :restrict_with_error

  attr_readonly :practice_operation_template_id

  before_validation :normalize_fields

  validates :title, presence: true, length: { maximum: 200 }
  validates :title, uniqueness: { scope: :practice_operation_template_id, case_sensitive: false }
  validates :description, length: { maximum: 2_000 }
  validates :position, numericality: { only_integer: true, in: 0..10_000 }
  validates :due_offset_value, numericality: { only_integer: true, in: -366..366 }, allow_nil: true
  validates :due_offset_unit, inclusion: { in: OFFSET_UNITS }, allow_nil: true
  validates :due_offset_from, inclusion: { in: OFFSET_FROM }, allow_nil: true
  validate { parent_in_same_organization(:template) }
  validate :offset_fields_together
  validate { id_list_valid(:dependency_template_task_ids, PracticeOperationRecord::MAX_DEPENDENCIES) }
  validate :dependencies_valid, if: :will_save_change_to_dependency_template_task_ids?
  validate { staff_hold_tax_grants(:default_assignee_id) }

  scope :active, -> { where(is_active: true) }
  scope :ordered, -> { order(:position, :id) }

  def due_offset?
    due_offset_value.present?
  end

  private

  def normalize_fields
    self.title = title.to_s.squish.presence
    self.description = description.to_s.strip.presence
    self.dependency_template_task_ids = normalized_id_list(dependency_template_task_ids)
  end

  def offset_fields_together
    present = OFFSET_FIELDS.map { |field| self[field].present? }
    return if present.all? || present.none?

    errors.add(:base, "Due offset value, unit and reference point go together")
  end

  # Dependencies are other tasks of the same template, and following them
  # never leads back here. The database checks the same under the template's
  # lock.
  def dependencies_valid
    ids = dependency_template_task_ids
    return unless ids.is_a?(Array) && ids.all?(Integer)
    return errors.add(:dependency_template_task_ids, "can't include the task itself") if id && ids.include?(id)
    return if ids.empty?

    graph = self.class.where(organization_id: organization_id, practice_operation_template_id: practice_operation_template_id)
      .pluck(:id, :dependency_template_task_ids).to_h
    unless (ids - graph.keys).empty?
      return errors.add(:dependency_template_task_ids, "must be tasks of the same template")
    end

    graph[id] = ids if id
    errors.add(:dependency_template_task_ids, "would form a cycle") if id && PracticeOperationSchedule.reaches?(graph, ids, id)
  end
end
