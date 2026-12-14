# frozen_string_literal: true

# A tax client assigned to an operation template (#977): the client's own
# cadence (or the template's when cadence_type is blank), template tasks
# left out for this client, and the window it is active in (ChST dates). Only
# an active assignment to an active, non-payroll template generates cycles.
class PracticeClientOperationAssignment < ApplicationRecord
  include PracticeOperationRecord

  MAX_EXCLUDED = 200

  belongs_to :tax_client
  belongs_to :template, class_name: "PracticeOperationTemplate", foreign_key: :practice_operation_template_id,
    inverse_of: :assignments
  belongs_to :created_by, class_name: "User", optional: true
  has_many :cycles, class_name: "PracticeOperationCycle", dependent: :restrict_with_error

  attr_readonly :tax_client_id, :practice_operation_template_id

  before_validation :normalize_fields

  validates :cadence_type, inclusion: { in: PracticeOperationRecord::RECURRENCES }, allow_nil: true
  validates :cadence_interval, numericality: { only_integer: true, in: 1..366 }, allow_nil: true
  validates :cadence_interval, presence: { message: "is required for a custom cadence (days)" },
    if: -> { cadence_type == "custom" }
  validates :practice_operation_template_id, uniqueness: { scope: %i[organization_id tax_client_id],
    message: "is already assigned to this client" }
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:template) }
  validate :window_valid
  validate :template_not_payroll
  validate { id_list_valid(:excluded_template_task_ids, MAX_EXCLUDED) }
  validate :excluded_tasks_belong_to_template, if: :will_save_change_to_excluded_template_task_ids?

  scope :active, -> { where(is_active: true) }

  # The recurrence this client's cycles follow: its own cadence, or the
  # template's.
  def effective_recurrence
    cadence_type.present? ? [ cadence_type, cadence_interval ] : [ template.recurrence_type, template.recurrence_interval ]
  end

  def effective_anchor
    cadence_anchor || active_from
  end

  def active_on?(date)
    is_active && (active_from.nil? || active_from <= date) && (active_until.nil? || active_until >= date)
  end

  private

  def normalize_fields
    self.cadence_type = cadence_type.to_s.strip.presence
    self.cadence_interval = nil unless cadence_type == "custom"
    self.excluded_template_task_ids = normalized_id_list(excluded_template_task_ids)
  end

  def window_valid
    return if active_from.nil? || active_until.nil? || active_until >= active_from

    errors.add(:active_until, "must be on or after active_from")
  end

  def template_not_payroll
    return unless template&.payroll? && !legacy_readonly

    errors.add(:practice_operation_template_id, :payroll_refused,
      message: "is a payroll template; payroll runs stay on the Payroll Run Board")
  end

  def excluded_tasks_belong_to_template
    ids = excluded_template_task_ids
    return unless ids.is_a?(Array) && ids.all?(Integer) && ids.any?

    found = PracticeOperationTemplateTask.where(organization_id: organization_id,
      practice_operation_template_id: practice_operation_template_id, id: ids).count
    errors.add(:excluded_template_task_ids, "must be tasks of the assigned template") unless found == ids.size
  end
end
