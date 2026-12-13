import { ApiError } from '@/services/api';
import { errorCode, RECURRENCE_LABELS, validationMessage } from '@/lib/tax-practice';
import type { OperationRecurrence, OperationTemplateTask, OperationTask } from '@/services/tax-practice-work';

/** A refused Operations Board change, in plain English, with what to do next. */
export function operationsProblem(error: unknown, fallback = 'The change couldn’t be saved.'): string {
  switch (errorCode(error)) {
    case 'payroll_category_refused':
      return 'Payroll runs stay on the Payroll Run Board, so a payroll checklist can’t be created, assigned or generated here. Nothing was changed.';
    case 'legacy_readonly':
      return 'This is history moved from the old system. It stays read-only so its record doesn’t change.';
    case 'dependencies_incomplete':
      return 'An earlier task this one depends on isn’t done yet. Finish that task first, then complete this one.';
    case 'dependents_done':
      return 'A later task that depends on this one is already done. Reopen that task first, then reopen this one.';
    case 'evidence_required':
      return 'This task needs proof before it can be completed. Add a short note about the proof, or an https link to it.';
    case 'use_complete_or_reopen':
      return 'Use Complete to finish a task and Reopen to start it again.';
    case 'dependency_invalid':
      return 'Those dependencies would make tasks wait on each other in a loop. Pick earlier tasks only.';
    case 'template_task_in_use':
      return 'This task is already on generated checklists, so it can’t be deleted. Turn it off instead; past checklists keep it.';
    case 'template_task_in_legacy_assignment':
      return 'A client assignment moved from the old system leaves this task out, and that record stays read-only. Turn the task off instead of deleting it.';
    case 'template_task_has_dependents':
      return 'Other tasks depend on this one. Remove it from their “Waits on” list first, then delete it.';
    case 'template_task_order_invalid':
      return 'The tasks changed while you were reordering. The latest order is shown; try again.';
    case 'assignment_has_cycles':
      return 'This client already has checklists from this template, so the assignment can’t be deleted. Turn it off instead.';
    case 'tax_client_archived':
      return 'That client is archived. Make the client active first, then assign the work.';
    case 'operation_cycle_conflict':
      return 'Someone generated this checklist at the same moment. Refresh to see it.';
    case 'invalid_date':
      return 'Choose a valid date.';
    case 'tax_admin_required':
      return 'Only Tax admins can change templates and client assignments.';
    case 'invalid_filter':
      return 'One of the filters isn’t valid any more. Clear the filters and try again.';
    default:
      break;
  }
  if (error instanceof ApiError && error.status === 404) return 'That record isn’t in your practice any more. Refresh the page.';
  return `${validationMessage(error, fallback)} Nothing was changed.`;
}

/** "Waits on: Reconcile bank accounts and Review payables", or null when it waits on nothing. */
export function waitsOnLabel(ids: number[], tasks: { id: number; title: string }[]): string | null {
  if (ids.length === 0) return null;
  const names = ids.map((id) => tasks.find((task) => task.id === id)?.title ?? 'an earlier task');
  return names.length === 1 ? names[0] : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`;
}

/** Earlier tasks this one waits on that aren't done yet. */
export function openPrerequisites(task: OperationTask, tasks: OperationTask[]): OperationTask[] {
  return task.dependency_task_ids
    .map((id) => tasks.find((item) => item.id === id))
    .filter((item): item is OperationTask => Boolean(item && item.status !== 'done'));
}

/** "Due 5 business days after the period ends", in plain English. */
export function dueOffsetLabel(task: Pick<OperationTemplateTask, 'due_offset_value' | 'due_offset_unit' | 'due_offset_from'>): string {
  if (task.due_offset_value === null || task.due_offset_value === undefined) return 'No due date';
  const value = task.due_offset_value;
  const unit = task.due_offset_unit === 'business_days' ? 'business day' : 'day';
  const from = task.due_offset_from === 'period_start' ? 'the period starts' : 'the period ends';
  if (value === 0) return `Due the day ${from}`;
  const count = Math.abs(value);
  return `Due ${count} ${unit}${count === 1 ? '' : 's'} ${value > 0 ? 'after' : 'before'} ${from}`;
}

/** "Monthly", or "Every 10 days" for a custom schedule. */
export function recurrenceLabel(type: OperationRecurrence, interval: number | null): string {
  return type === 'custom' && interval ? `Every ${interval} day${interval === 1 ? '' : 's'}` : RECURRENCE_LABELS[type] ?? type;
}
