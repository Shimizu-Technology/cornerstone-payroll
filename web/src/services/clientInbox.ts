import api from './api';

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
  due_bucket?: HrTaskDueBucket;
  state?: string;
  state_label?: string;
};

export type InboxFilters = { company_id?: number; kind?: string; status?: string; owner_party?: string };
export type InboxCounts = {
  unread_count: number;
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
  counts: HrTaskQueueCounts;
  meta: { next_cursor: string | null; per_page: number; as_of: string };
};

export const clientInboxApi = {
  list: (params: InboxFilters & { cursor?: string; per_page?: number } = {}) =>
    api.get<{ data: InboxRow[]; meta: { next_cursor: string | null; per_page: number } }>('/admin/client_inbox', params, { companyId: null }),
  counts: (params: InboxFilters = {}) =>
    api.get<{ data: InboxCounts }>('/admin/client_inbox/counts', params, { companyId: null }),
  hrTasks: (params: HrTaskQueueFilters & { cursor?: string; per_page?: number } = {}) =>
    api.get<HrTaskQueueResponse>('/admin/client_inbox/hr_tasks', params, { companyId: null }),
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
  const groups = new Map<number, HrTaskQueueGroup>();
  current.forEach(group => {
    groups.set(group.company_id, { ...group, tasks: [...group.tasks] });
  });
  incoming.forEach(group => {
    const existing = groups.get(group.company_id);
    if (!existing) {
      groups.set(group.company_id, { ...group, tasks: [...group.tasks] });
      return;
    }
    const tasks = new Map(existing.tasks.map(task => [task.id, task]));
    group.tasks.forEach(task => tasks.set(task.id, task));
    groups.set(group.company_id, {
      ...existing,
      overdue_count: group.overdue_count,
      due_this_week_count: group.due_this_week_count,
      waiting_on_client_count: group.waiting_on_client_count,
      tasks: [...tasks.values()],
    });
  });
  return [...groups.values()];
}
