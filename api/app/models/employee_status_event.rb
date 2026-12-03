# frozen_string_literal: true

class EmployeeStatusEvent < ApplicationRecord
  EVENT_TYPES = %w[terminated reactivated deactivated].freeze
  STATUSES = %w[active inactive terminated].freeze
  SOURCES = %w[operator production_migration client_portal].freeze
  TERMINATION_REASONS = %w[voluntary involuntary layoff reduction_in_force end_of_contract retirement other].freeze

  DEACTIVATION_REASONS = %w[leave_of_absence seasonal no_hours_scheduled other].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :actor, class_name: "User", optional: true

  validates :event_type, inclusion: { in: EVENT_TYPES }
  validates :previous_status, :resulting_status, inclusion: { in: STATUSES }
  validates :source, inclusion: { in: SOURCES }
  validates :effective_date, presence: true
  validates :reason_category, inclusion: { in: ->(event) { event.event_type == "deactivated" ? DEACTIVATION_REASONS : TERMINATION_REASONS } }, allow_blank: true
  validate :company_matches_employee
  validate :last_worked_not_after_effective_date
  validate :valid_transition

  after_create_commit :enqueue_hr_tasks
  after_create_commit :enqueue_credential_lifecycle_job
  before_update :prevent_mutation
  before_destroy :prevent_mutation

  private

  def enqueue_credential_lifecycle_job
    return if Current.view_as_grant || company.practice_copy?
    return unless event_type == "terminated" || (event_type == "reactivated" && previous_status == "terminated")

    HrTaskSources.scoped(company_id) do
      switch = CompanyModuleSwitch.open.find_by(company_id: company_id, key: EmployeeCredentials::Manager::KEY)
      next unless switch

      termination_event_id = if event_type == "terminated"
        id
      else
        EmployeeStatusEvent.where(company_id: company_id, employee_id: employee_id, event_type: "terminated").maximum(:id)
      end
      next unless termination_event_id

      DeactivateEmployeeCredentialsForTerminationJob.perform_later(company_id, switch.id, termination_event_id)
    end
  rescue StandardError => error
    Rails.logger.error("[Credential lifecycle enqueue] status_event=#{id} error=#{error.class}")
  end

  def enqueue_hr_tasks
    return unless event_type == "terminated" || (event_type == "reactivated" && previous_status == "terminated")

    HrTaskSources.enqueue(self, "status_event")
    W4HrTasks.enqueue(self, "status_event")
  end

  def company_matches_employee
    errors.add(:company, "must match the employee's company") if employee && company_id != employee.company_id
  end

  def last_worked_not_after_effective_date
    return if last_worked_on.blank? || effective_date.blank? || last_worked_on <= effective_date

    errors.add(:last_worked_on, "cannot be after the effective date")
  end

  def valid_transition
    expected = { "terminated" => "terminated", "deactivated" => "inactive", "reactivated" => "active" }[event_type]
    errors.add(:resulting_status, "does not match the event type") unless resulting_status == expected
  end

  def prevent_mutation
    errors.add(:base, "Employee status history is immutable")
    throw :abort
  end
end
