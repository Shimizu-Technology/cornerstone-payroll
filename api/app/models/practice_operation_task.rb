# frozen_string_literal: true

# One task of an operation cycle (#977). dependency_task_ids lists other
# tasks of the same cycle that must be done before this one starts or is
# done. A task that needs evidence is completed with an evidence note or an
# https proof link. Reopening a done task is refused while a task that
# depends on it is done (reopen that one first). The database enforces the
# same rules (PracticeOperationsGuards).
#
# linked_time_entry_id references a native time entry; legacy_time_entry_id
# keeps the old system's ID. Both are read-only history here: staff never
# set them through the API.
class PracticeOperationTask < ApplicationRecord
  include PracticeOperationRecord

  STATUSES = %w[not_started in_progress blocked done].freeze
  WORKING_STATUSES = %w[in_progress done].freeze
  PROOF_URL = %r{\Ahttps://\S+\z}

  belongs_to :cycle, class_name: "PracticeOperationCycle", foreign_key: :practice_operation_cycle_id, inverse_of: :tasks
  belongs_to :template_task, class_name: "PracticeOperationTemplateTask", foreign_key: :practice_operation_template_task_id,
    optional: true, inverse_of: :operation_tasks
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :completed_by, class_name: "User", optional: true

  attr_readonly :practice_operation_cycle_id, :practice_operation_template_task_id, :linked_time_entry_id,
    :legacy_time_entry_id

  before_validation :normalize_fields
  before_validation :apply_status_timestamps

  validates :title, presence: true, length: { maximum: 200 }
  validates :description, length: { maximum: 2_000 }
  validates :position, numericality: { only_integer: true, in: 0..10_000 }
  validates :status, inclusion: { in: STATUSES }
  validates :evidence_note, length: { maximum: 5_000 }
  validates :notes, length: { maximum: 10_000 }
  validates :proof_url, length: { maximum: 2_000 }, format: { with: PROOF_URL, message: "must be an https link" }, allow_nil: true
  validate { parent_in_same_organization(:cycle) }
  validate { id_list_valid(:dependency_task_ids, PracticeOperationRecord::MAX_DEPENDENCIES) }
  validate :evidence_present_when_done
  validate :dependencies_done, if: :will_save_change_to_status?
  validate :dependents_not_done, if: :will_save_change_to_status?
  validate { staff_hold_tax_grants(:assigned_to_id) }

  scope :ordered, -> { order(:position, :id) }
  scope :open, -> { where.not(status: "done") }

  def done?
    status == "done"
  end

  def prerequisites
    return self.class.none if dependency_task_ids.blank?

    self.class.where(organization_id: organization_id, practice_operation_cycle_id: practice_operation_cycle_id,
      id: dependency_task_ids)
  end

  def dependents
    self.class.where(organization_id: organization_id, practice_operation_cycle_id: practice_operation_cycle_id)
      .where("? = ANY (dependency_task_ids)", id)
  end

  def dependencies_refused?
    errors.of_kind?(:status, :dependencies_incomplete)
  end

  def dependents_refused?
    errors.of_kind?(:status, :dependents_done)
  end

  def evidence_refused?
    errors.of_kind?(:evidence_note, :evidence_required)
  end

  private

  def normalize_fields
    self.title = title.to_s.squish.presence
    self.description = description.to_s.strip.presence
    self.evidence_note = evidence_note.to_s.strip.presence
    self.proof_url = proof_url.to_s.strip.presence
    self.notes = notes.to_s.strip.presence
    self.dependency_task_ids = normalized_id_list(dependency_task_ids)
  end

  def apply_status_timestamps
    return unless will_save_change_to_status?

    self.started_at ||= Time.current if WORKING_STATUSES.include?(status)
    if done?
      self.completed_at ||= Time.current
    else
      self.completed_at = nil
      self.completed_by_id = nil
    end
  end

  def evidence_present_when_done
    return unless evidence_required && done? && !legacy_readonly
    return if evidence_note.present? || proof_url.present?

    errors.add(:evidence_note, :evidence_required, message: "or a proof link is required to complete this task")
  end

  def dependencies_done
    return unless WORKING_STATUSES.include?(status) && prerequisites.where.not(status: "done").exists?


    errors.add(:status, :dependencies_incomplete, message: "can't move forward until every dependency is done")
  end

  def dependents_not_done
    return unless status_in_database == "done" && !done? && persisted?
    return unless dependents.where(status: "done").exists?

    errors.add(:status, :dependents_done, message: "can't be reopened while a task that depends on it is done")
  end
end
