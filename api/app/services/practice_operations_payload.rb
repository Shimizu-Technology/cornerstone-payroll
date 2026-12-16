# frozen_string_literal: true

# JSON for the Operations Boards and Daily Task Board staff APIs (#977). A
# tax client appears by ID and display name only; no taxpayer identifiers.
module PracticeOperationsPayload
  module_function

  def template(template, tasks: nil)
    {
      id: template.id, name: template.name, description: template.description, category: template.category,
      recurrence_type: template.recurrence_type, recurrence_interval: template.recurrence_interval,
      auto_generate: template.auto_generate, is_active: template.is_active, legacy_readonly: template.legacy_readonly,
      created_by_id: template.created_by_id, created_at: template.created_at, updated_at: template.updated_at
    }.merge(tasks ? { tasks: tasks.map { |task| template_task(task) } } : {})
  end

  def template_task(task)
    {
      id: task.id, practice_operation_template_id: task.practice_operation_template_id, title: task.title,
      description: task.description, position: task.position, dependency_template_task_ids: task.dependency_template_task_ids,
      due_offset_value: task.due_offset_value, due_offset_unit: task.due_offset_unit, due_offset_from: task.due_offset_from,
      default_assignee_id: task.default_assignee_id, evidence_required: task.evidence_required, is_active: task.is_active,
      legacy_readonly: task.legacy_readonly
    }
  end

  def assignment(assignment)
    {
      id: assignment.id, tax_client_id: assignment.tax_client_id, tax_client_name: assignment.tax_client&.display_name,
      practice_operation_template_id: assignment.practice_operation_template_id, cadence_type: assignment.cadence_type,
      cadence_interval: assignment.cadence_interval, cadence_anchor: assignment.cadence_anchor,
      excluded_template_task_ids: assignment.excluded_template_task_ids, active_from: assignment.active_from,
      active_until: assignment.active_until, is_active: assignment.is_active, auto_generate: assignment.auto_generate,
      legacy_readonly: assignment.legacy_readonly, created_at: assignment.created_at, updated_at: assignment.updated_at
    }
  end

  def cycle(cycle, tasks: nil)
    {
      id: cycle.id, tax_client_id: cycle.tax_client_id, tax_client_name: cycle.tax_client&.display_name,
      practice_operation_template_id: cycle.practice_operation_template_id,
      practice_client_operation_assignment_id: cycle.practice_client_operation_assignment_id, category: cycle.category,
      cycle_label: cycle.cycle_label, period_start: cycle.period_start, period_end: cycle.period_end,
      period_key: cycle.period_key, due_on: cycle.due_on, status: cycle.status, generation_mode: cycle.generation_mode,
      generated_at: cycle.generated_at, generated_by_id: cycle.generated_by_id, legacy_readonly: cycle.legacy_readonly
    }.merge(tasks ? { tasks: tasks.map { |task| task(task) } } : {})
  end

  def task(task)
    {
      id: task.id, practice_operation_cycle_id: task.practice_operation_cycle_id,
      practice_operation_template_task_id: task.practice_operation_template_task_id, title: task.title,
      description: task.description, position: task.position, dependency_task_ids: task.dependency_task_ids,
      due_on: task.due_on, assigned_to_id: task.assigned_to_id, status: task.status, started_at: task.started_at,
      completed_at: task.completed_at, completed_by_id: task.completed_by_id, evidence_required: task.evidence_required,
      evidence_note: task.evidence_note, proof_url: task.proof_url, notes: task.notes,
      linked_time_entry_id: task.linked_time_entry_id, legacy_time_entry_id: task.legacy_time_entry_id,
      legacy_readonly: task.legacy_readonly
    }
  end

  def daily_task(task, assigned_to_name: nil, reviewed_by_name: nil)
    {
      id: task.id, task_date: task.task_date, title: task.title, description: task.description, priority: task.priority,
      status: task.status, done: task.done?, position: task.position, due_on: task.due_on, assigned_to_id: task.assigned_to_id,
      assigned_to_name: assigned_to_name, reviewed_by_name: reviewed_by_name,
      created_by_id: task.created_by_id, completed_at: task.completed_at, completed_by_id: task.completed_by_id,
      tax_client_id: task.tax_client_id, tax_client_name: task.tax_client&.display_name,
      practice_service_type_id: task.practice_service_type_id, tax_return_id: task.tax_return_id,
      copied_from_id: task.copied_from_id, created_at: task.created_at, updated_at: task.updated_at
    }
  end
end
