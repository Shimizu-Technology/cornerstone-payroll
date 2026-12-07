import { formatGuamDate } from '@/lib/utils';

// B-06: the server answers 409 when a change would replace saved worksheet
// draft edits (an import or single-item edit) or delete a run that has them.
// The API client asks the mounted dialog, then retries with the versions the
// operator confirmed against.

export interface WorksheetDraftState {
  current_lock_version: number | null;
  current_worksheet_revision: number;
  updated_by_name: string | null;
  updated_at: string | null;
}

export interface WorksheetDraftOverlapRow {
  employee_id: number;
  employee_name: string | null;
  fields: string[];
}

export type WorksheetDraftPrompt =
  | (WorksheetDraftState & { kind: 'overlap'; error: string; overlapping: WorksheetDraftOverlapRow[] })
  | (WorksheetDraftState & { kind: 'delete_run'; error: string });

type Prompt = (prompt: WorksheetDraftPrompt) => Promise<boolean>;

let prompt: Prompt | undefined;

export function registerWorksheetDraftPrompt(handler: Prompt) {
  prompt = handler;
  return () => { if (prompt === handler) prompt = undefined; };
}

export function requestWorksheetDraftConfirmation(request: WorksheetDraftPrompt): Promise<boolean> {
  return prompt?.(request) ?? Promise.resolve(false);
}

export const WORKSHEET_DRAFT_FIELD_LABELS: Record<string, string> = {
  hours: 'hours',
  salary_override: 'period pay',
  bonus: 'bonus',
  tips: 'tips',
  tips_paid_out: 'tips paid out',
  loan_deduction: 'loan deduction',
  named_loan_payments: 'loan repayments',
  payroll_field_inputs: 'payroll fields',
  added_to_run: 'added to this run',
};

export function worksheetDraftSavedBy(state: Pick<WorksheetDraftState, 'updated_by_name' | 'updated_at'>): string {
  const when = formatGuamDate(state.updated_at, { hour: 'numeric', minute: '2-digit' });
  const who = state.updated_by_name || 'Another staff member';
  return when ? `${who} saved them ${when}` : `${who} saved them`;
}
