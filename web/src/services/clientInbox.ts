import type { ClientFilesStatus } from '@/lib/client-files-status';
import api from './api';
import { formatDate } from '@/lib/display-date';

export const HR_DUE_WINDOW_LABEL = 'Due in the next 7 days';

export function formatHrTaskDueDate(date: string, label = 'Due'): string {
  return `${label} ${formatDate(date)}`;
}

export type InboxKind = 'message' | 'document' | 'employee_change' | 'employee_verification' | 'lifecycle_activation_blocked' | 'payroll_submission' | 'payroll_review' | 'file_request' | 'hr_task';
export type HrTaskOwnerParty = 'client' | 'cornerstone' | 'employee';
export type HrTaskDueBucket = 'overdue' | 'due_this_week';
export type HrTaskDueFilter = 'all' | 'overdue' | 'due_this_week';

export type InboxRow = {
  id: number;
  key: string;
  company_id: number;
  company_name: string;
  demo?: boolean;
  practice_copy?: boolean;
  sender_name?: string | null;
  kind: InboxKind;
  title: string;
  activity_at: string;
  unread: boolean;
  waiting: boolean;
  thread_id?: number;
  pay_period_id?: number;
  employee_id?: number;
  employee_name?: string;
  task_key?: string;
  lifecycle_kind?: string;
  owner_party?: HrTaskOwnerParty;
  due_on?: string;
  due_basis?: string | null;
  due_date_label?: string;
  due_bucket?: HrTaskDueBucket;
  state?: string;
  state_label?: string;
  /** When a handled change request was handled (the payroll was sent again, or taken back). */
  handled_at?: string;
};

/** Work sent to a client that they haven't answered yet. */
export type WaitingOnClientItem = {
  id: string;
  kind: 'payroll_review' | 'file_request';
  company_id: number;
  company_name: string;
  demo?: boolean;
  practice_copy?: boolean;
  title: string;
  detail: string;
  since: string;
  pay_period_id?: number;
  thread_id?: number;
};

export type InboxFilters = { company_id?: number; kind?: string; status?: string; owner_party?: string };
export type InboxCounts = {
  unread_count: number;
  /** Unread items that aren't waiting on staff, so the "Waiting on staff" list leaves them out. */
  unread_not_waiting?: number;
  waiting_count: number;
  unread_messages: number;
  unread_documents: number;
  pending_changes: number;
  pending_verifications?: number;
  waiting_payroll?: number;
  waiting_file_requests?: number;
  hr_tasks_overdue?: number;
  hr_tasks_due_this_week?: number;
  hr_tasks_waiting_on_client?: number;
  /** W-4 forms waiting for staff review (listed on each client's W-4 reviews page, not as rows). */
  w4_forms_waiting?: number;
  w4_forms_waiting_by_company?: { company_id: number; company_name: string; count: number }[];
  waiting_on_client?: WaitingOnClientItem[];
};

export type HrTaskQueueItem = {
  id: number;
  company_id: number;
  company_name: string;
  employee_id: number;
  employee_name: string;
  task_key: string;
  label: string;
  lifecycle_kind: 'onboarding' | 'offboarding' | 'standing';
  owner_party: HrTaskOwnerParty;
  owner_label: string;
  due_on: string;
  due_basis: string | null;
  due_date_label: string;
  due_bucket: HrTaskDueBucket;
  due_label: string;
  updated_at: string;
};

export type HrTaskQueueGroup = {
  company_id: number;
  company_name: string;
  overdue_count: number;
  due_this_week_count: number;
  waiting_on_client_count: number;
  tasks: HrTaskQueueItem[];
};

export type HrTaskQueueCounts = {
  overdue: number;
  due_this_week: number;
  waiting_on_client: number;
};

export type HrTaskQueueFilters = {
  company_id?: number;
  owner_party?: HrTaskOwnerParty;
  due?: HrTaskDueFilter;
};

export type HrTaskQueueResponse = {
  data: HrTaskQueueItem[];
  groups: HrTaskQueueGroup[];
  counts?: HrTaskQueueCounts;
  meta: { next_cursor: string | null; per_page: number; as_of: string };
};

// C-03 Payroll Run Board. Committed runs stay listed while post-commit
// fulfillment steps or custom checklist items are open.
export type RunBoardPreCommitStage = 'awaiting_files' | 'changes_requested' | 'draft' | 'awaiting_approval' | 'ready_to_commit';
export type RunBoardPostCommitStage = 'tax_checks_pending' | 'payroll_checks_pending' | 'delivery_pending' | 'checklist_pending';
export type RunBoardStage = RunBoardPreCommitStage | RunBoardPostCommitStage;
export type RunBoardOwner = 'client' | 'cornerstone' | 'approver';
export type RunBoardBlocker = {
  kind: string;
  label: string;
  severity: 'danger' | 'warning' | 'info';
  overdue: boolean;
  due_on?: string;
  since?: string;
  count?: number;
  link?: string;
};
export type RunBoardTaxDeposits =
  | { active: false }
  | {
    active: true;
    status: 'overdue' | 'needs_date' | 'upcoming' | 'current';
    overdue_count: number;
    open_count: number;
    undated_count: number;
    next_due_on: string | null;
  };
export type RunBoardFulfillment = {
  progress: { done: number; applicable: number; label: string; complete: boolean; open_step_count: number; open_item_count: number };
  active_step: {
    id: number;
    step_key: string;
    label: string;
    status: string;
    due_on: string | null;
    calendar_warning: string | null;
    /** name is null for staff outside the client's current organization. */
    assigned_to: { id: number; name: string | null } | null;
  } | null;
  earliest_due_on: string | null;
};
export type RunBoardRow = {
  key: string;
  company_id: number;
  company_name: string;
  is_demo: boolean;
  source: 'pay_period' | 'submission_period' | 'schedule' | 'committed';
  pay_period_id: number | null;
  pay_period_status: string | null;
  /** A replacement run for a voided regular run. */
  correction_run: boolean;
  submission_period_id: number | null;
  submission_status: string | null;
  start_date: string;
  end_date: string;
  period_label: string;
  files_open: boolean;
  files_due_on: string | null;
  approval_due_on: string | null;
  pay_date: string | null;
  files_due_overridden: boolean;
  approval_due_overridden: boolean;
  warnings: string[];
  stage: RunBoardStage;
  next_owner: RunBoardOwner;
  portal_files_enabled: boolean;
  client_files_status?: ClientFilesStatus;
  staff_contact: { user_id: number; name: string; team_role: 'lead' | 'backup' } | null;
  blockers: RunBoardBlocker[];
  overdue: boolean;
  tax_deposits: RunBoardTaxDeposits;
  links: { primary: string; pay_period: string | null; submission_period: string | null };
  /** Present on committed runs only. */
  fulfillment?: RunBoardFulfillment | null;
};
export type RunBoardSummary = {
  total_active_runs: number;
  overdue_count: number;
  awaiting_files_count: number;
  /** Awaiting files whose period has ended (this payday), apart from later paydays still open. */
  awaiting_files_now_count?: number;
  awaiting_files_later_count?: number;
  changes_requested_count: number;
  draft_count: number;
  awaiting_approval_count: number;
  ready_to_commit_count: number;
  waiting_on_client_count: number;
  blocked_count: number;
  unassigned_count: number;
  fulfillment_count?: number;
  fulfillment_overdue_count?: number;
};
/** Paydays this close count as due on the Inbox's first tab. */
export const PAYROLL_DUE_WINDOW_DAYS = 7;
/** The Payroll runs filter that lists exactly the payrolls the Inbox counts as due. */
export const PAYROLL_DUE_SOON_FILTER = 'due_soon';

/** The last payday (YYYY-MM-DD) that counts as due, from the board's own Guam date. */
export function payrollDueLimit(today: string): string {
  const date = new Date(`${today}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() + PAYROLL_DUE_WINDOW_DAYS);
  return date.toISOString().slice(0, 10);
}

/** Not yet committed, and paid on or before the due limit (a passed payday included). */
export function isPayrollDueSoon(row: RunBoardRow, today: string): boolean {
  return !row.fulfillment && row.pay_date !== null && row.pay_date <= payrollDueLimit(today);
}

export type RunBoardResponse = {
  enabled: boolean;
  data: RunBoardRow[];
  summary: RunBoardSummary;
  meta: { as_of: string; enabled_company_count: number; live_company_count: number; demo_run_count: number };
};

export type PayPeriodReadinessState = 'needs_pay_run' | 'needs_schedule_fix' | 'needs_publication' | 'publication_pending' | 'publication_failed' | 'cutoff_missed';
/** The latest published cutoff's delivery, apart from cutoff timing. unconfirmed: the source may have it but never answered. */
export type PayPeriodPublicationStatus = 'none' | 'pending' | 'unconfirmed' | 'rejected';
export type PayPeriodReadinessSourceKind = 'calendar_source' | 'native_timekeeping';

// A client's next regular pay period that is not ready before its time cutoff.
export type PayPeriodReadinessAlert = {
  key: string;
  company_id: number;
  company_name: string;
  source_kind: PayPeriodReadinessSourceKind;
  source_name: string;
  state: PayPeriodReadinessState;
  publication_status: PayPeriodPublicationStatus;
  /** After a missed cutoff: retry an unconfirmed delivery first, or lock in the source when the period is known unpublished. */
  recovery: 'retry_delivery' | 'lock_without_published_period' | null;
  start_date: string;
  end_date: string;
  pay_date: string | null;
  cutoff_at: string;
  warn_from: string;
  lead_days: number;
  pay_period_id: number | null;
  /** The pay date or cutoff is estimated from the pay schedule. */
  dates_provisional: boolean;
  /** The pay schedule can't produce this period's payday, so it must be fixed before a pay run can be created. */
  create_blocked: boolean;
  /** Why a pay run can't be created yet (recorded prior-provider history not turned on), with where to fix it. */
  create_prerequisite: { message: string; link_label: string; path: string } | null;
  /** The pay schedule doesn't match the adjacent pay run, so the cutoff is an estimate. */
  schedule_blocker: string | null;
  publish_blocker: string | null;
  /** Why the time source refused the published cutoff. */
  publication_error: string | null;
  connected_payroll_enabled: boolean;
  can_publish: boolean;
};

export type PayPeriodReadinessResponse = { data: PayPeriodReadinessAlert[]; meta: { lead_days: number } };

export const clientInboxApi = {
  payPeriodReadiness: (params: { company_id?: number } = {}): Promise<PayPeriodReadinessResponse> =>
    api.get<PayPeriodReadinessResponse>('/admin/client_inbox/pay_period_readiness', params, { companyId: null }),
  list: (params: InboxFilters & { cursor?: string; per_page?: number } = {}) =>
    api.get<{ data: InboxRow[]; meta: { next_cursor: string | null; per_page: number } }>('/admin/client_inbox', params, { companyId: null }),
  counts: (params: InboxFilters & { include_waiting_on_client?: boolean } = {}) =>
    api.get<{ data: InboxCounts; w4_forms_waiting_by_company?: InboxCounts['w4_forms_waiting_by_company']; waiting_on_client?: WaitingOnClientItem[] }>('/admin/client_inbox/counts', params, { companyId: null }),
  hrTasks: (params: HrTaskQueueFilters & { cursor?: string; per_page?: number } = {}) =>
    api.get<HrTaskQueueResponse>('/admin/client_inbox/hr_tasks', params, { companyId: null }),
  runBoard: () =>
    api.get<RunBoardResponse>('/admin/client_inbox/run_board', undefined, { companyId: null }),
};

// Refreshes replace the whole visible window; seek pages append by compound
// identity. A document and a conversation may have the same numeric id.
export function mergeInboxRows(current: InboxRow[], incoming: InboxRow[]): InboxRow[] {
  const rows = new Map(current.map(row => [row.key, row]));
  incoming.forEach(row => rows.set(row.key, row));
  return [...rows.values()];
}

// Merge client groups across seek pages so a client whose tasks span two pages
// renders as a single client card with deduplicated tasks.
export function mergeHrTaskQueueGroups(current: HrTaskQueueGroup[], incoming: HrTaskQueueGroup[]): HrTaskQueueGroup[] {
  const groups = new Map(current.map(group => [group.company_id, group]));
  incoming.forEach(group => {
    const existing = groups.get(group.company_id);
    const tasks = new Map(existing?.tasks.map(task => [task.id, task]));
    group.tasks.forEach(task => tasks.set(task.id, task));
    groups.set(group.company_id, {
      ...group,
      tasks: [...tasks.values()].sort((a, b) => a.due_on.localeCompare(b.due_on) || a.id - b.id),
    });
  });
  return [...groups.values()].sort((a, b) => a.company_name.localeCompare(b.company_name) || a.company_id - b.company_id);
}
