import api from '@/services/api';
import type { WorkLineInput } from '@/lib/work-lines';

export interface WorkDetailRules {
  required_from: string | null;
  task_required: boolean;
  version: number;
}

export interface WorkDetailLine {
  position: number;
  minutes: number;
  client: { id: string; name: string; status: string | null; internal: boolean } | null;
  category: { id: string; name: string; status: string | null } | null;
  task: { id: string; name: string; status: string | null } | null;
  period_type: 'month' | 'quarter' | 'year' | null;
  period_start: string | null;
  description: string | null;
  missing: Array<'client' | 'category' | 'task'>;
  /** A session that was never split, shown as one line under its clock-in choice. */
  implicit?: boolean;
}

export interface WorkDetailItem {
  key: string;
  kind: 'shift' | 'day_log';
  shift_id: string | null;
  work_log_id: string | null;
  work_date: string;
  employee: { id: string; name: string };
  /** phone, manual_recovery (a manual record) or day_log. */
  entry_source: string;
  /** The signed-in reviewer is this worker, so someone else has to act on it. */
  self_review_blocked: boolean;
  /** The system closed the session after 12 hours open (p2.09). */
  auto_closed?: boolean;
  worked_minutes: number | null;
  total_minutes: number;
  version: number;
  review_status: 'not_required' | 'pending' | 'approved' | null;
  issues: Array<'missing_details' | 'split_total_changed'>;
  submitted_at?: string;
  lines: WorkDetailLine[];
}

export interface WorkDetailsWorkspace {
  enabled: boolean;
  /** False for client companies: work details exist only on the practice company. */
  practice_company?: boolean;
  /** True for a live company whose organization has not chosen a practice company yet. */
  practice_company_unset?: boolean;
  rules: WorkDetailRules;
  window: { from: string; to: string };
  /** False when this reviewer isn't assigned to any review group. */
  reviewer_scope: boolean;
  choices: unknown;
  unassigned: WorkDetailItem[];
  /** The oldest items are listed; more were cut by a limit, or the window starts after the required date. */
  unassigned_truncated: boolean;
  pending_day_logs: WorkDetailItem[];
  pending_truncated: boolean;
}

export interface WorkLogResult {
  work_log: { id: string; version: number; review_status: string; total_minutes: number };
}

export const timekeepingWorkDetailsApi = {
  getWorkspace: (params: { from?: string; to?: string } = {}) =>
    api.get<WorkDetailsWorkspace>('/admin/timekeeping_work_details', Object.fromEntries(Object.entries(params).filter(([, value]) => value))),
  updateSettings: (body: { required_from: string | null; task_required: boolean; expected_version: number }) =>
    api.put<{ rules: WorkDetailRules }>('/admin/timekeeping_work_details/settings', body),
  correctShift: (shiftId: string, body: { action_key: string; expected_version: number; reason: string; lines: WorkLineInput[]; export_acknowledged?: boolean }) =>
    api.post<WorkLogResult>(`/admin/timekeeping_work_details/shifts/${encodeURIComponent(shiftId)}/lines`, body),
  correctDayLog: (workLogId: string, body: { action_key: string; expected_version: number; reason: string; lines: WorkLineInput[]; export_acknowledged?: boolean }) =>
    api.post<WorkLogResult>(`/admin/timekeeping_work_details/day_logs/${encodeURIComponent(workLogId)}/lines`, body),
  approveDayLog: (workLogId: string, body: { expected_version: number }) =>
    api.post<WorkLogResult>(`/admin/timekeeping_work_details/day_logs/${encodeURIComponent(workLogId)}/approve`, body),
};
