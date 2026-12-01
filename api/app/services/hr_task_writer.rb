# frozen_string_literal: true

class HrTaskWriter
  class Conflict < StandardError; end
  class Invalid < StandardError; end

  def self.seed!(employee:, task_key:, source_type:, source_id:, module_switch_id:,
                 source_version: nil, owner_party: nil, due_on: nil, due_basis: nil, instructions: nil)
    Current.prevent_view_as_side_effects!
    definition = HrTaskCatalog.fetch(task_key)
    EmployeeHrTask.transaction do
      company = Company.lock("FOR KEY SHARE").find(employee.company_id)
      ModuleSwitch.with_open_or_skip(company, definition.switch_key) do |switch|
        next unless switch.id == module_switch_id

        identity = { company_id: company.id, employee_id: employee.id, task_key: task_key,
                     source_type: source_type, source_id: source_id, source_version: source_version }
        EmployeeHrTask.create_or_find_by!(identity) do |task|
          task.module_switch = switch
          task.lifecycle_kind = definition.lifecycle_kind
          task.owner_party = owner_party || definition.owner_party
          task.due_on = due_on
          task.due_basis = due_basis
          task.instructions = instructions
          task.events.build(company: company, status: "open")
        end
      end
    end
  end

  def self.complete!(task:, actor:, note: nil, status: "done", lock_version: nil, completed_on: PayrollBusinessClock.today)
    Current.prevent_view_as_side_effects!
    raise Invalid, "Choose a completion status" unless EmployeeHrTask::STATUSES.excluding("open").include?(status)
    raise Invalid, "Enter a note of up to 1,000 characters" unless note.nil? || (note.is_a?(String) && note.length <= 1000)
    raise Invalid, "Enter a note for this change" if actor&.staff_member? && note.blank?
    HrTaskEvidence.reject_identifiers!(note)

    EmployeeHrTask.transaction do
      company = Company.lock("FOR KEY SHARE").find(task.company_id)
      key = HrTaskCatalog.fetch(task.task_key).switch_key
      ModuleSwitch.with_open!(company, key) do |switch|
        assert_active!(task, switch)

        task.lock!
        if !task.open? || (lock_version && task.lock_version != lock_version)
          raise Conflict, "This task changed. Reload the checklist and try again."
        end

        task.update!(status: status, completed_on: completed_on, completed_by: actor, note: note)
        task.events.create!(company: company, actor: actor, status: status, note: note)
        task
      end
    end
  end

  def self.reopen!(task:, actor:, note:)
    Current.prevent_view_as_side_effects!
    EmployeeHrTask.transaction do
      company = Company.lock("FOR KEY SHARE").find(task.company_id)
      key = HrTaskCatalog.fetch(task.task_key).switch_key
      ModuleSwitch.with_open!(company, key) do |switch|
        assert_active!(task, switch)

        task.lock!
        unless task.open?
          task.update!(status: "open", completed_on: nil, completed_by: nil, note: nil)
          task.events.create!(company: company, actor: actor, status: "open", note: note)
        end
        task
      end
    end
  end

  def self.active?(task, switch)
    switch&.open? && (task.module_switch_id == switch.id ||
      (task.task_key == NewHireReportTracking::TASK_KEY && NewHireReportTracking.continuing?(task)))
  end

  def self.assert_active!(task, switch)
    raise ModuleSwitch::Off, "This task's activation has ended" unless active?(task, switch)
  end
end
