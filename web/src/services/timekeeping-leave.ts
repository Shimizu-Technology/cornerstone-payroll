import api from '@/services/api';

export type LeaveStatus = 'pending' | 'approved' | 'declined' | 'cancelled';
export type LeaveEventType =
  | 'submitted'
  | 'cancelled'
  | 'cancellation_undone'
  | 'approved'
  | 'declined'
  | 'decision_undone'
  | 'decision_changed';
export type LeaveStatusFilter = 'open' | 'pending' | 'approved' | 'declined' | 'cancelled' | 'all';

export interface LeaveTypeOption {
  key: string;
  label: string;
  requires_description: boolean;
}

export interface LeaveHistoryEvent {
  version: number;
  event_type: LeaveEventType;
  label: string;
  from_status: LeaveStatus | null;
  to_status: LeaveStatus;
  actor_role: 'worker' | 'reviewer';
  actor_label: string | null;
  reason: string | null;
  cleared_shift_count: number;
  at: string;
}

export interface LeaveScheduleConflict {
  id: number;
  work_date: string;
  starts_at: string;
  ends_at: string;
  worked: boolean;
}

export interface ReviewLeaveRequest {
  id: number;
  version: number;
  leave_type: string;
  leave_type_label: string;
  other_description: string | null;
  note: string | null;
  start_date: string;
  end_date: string;
  partial_day: boolean;
  starts_at: string;
  ends_at: string;
  day_count: number;
  status: LeaveStatus;
  status_label: string;
  decision_reason: string | null;
  decided_at: string | null;
  decided_by_name: string | null;
  submitted_at: string;
  employee: { id: number; full_name: string | null };
  self_review_blocked: boolean;
  can_decide: boolean;
  can_change_decision: boolean;
  can_undo_decision: boolean;
  undo_decision_until: string | null;
  schedule_conflicts: LeaveScheduleConflict[];
  history: LeaveHistoryEvent[];
}

export interface LeaveReviewWorkspace {
  company_id: number;
  status_filter: LeaveStatusFilter;
  supervisor_view: boolean;
  can_resolve_schedule_conflicts: boolean;
  undo_minutes: number;
  leave_types: LeaveTypeOption[];
  server_time: string;
  requests: ReviewLeaveRequest[];
}

export interface ApproveInput {
  expected_version: number;
  reason?: string;
  resolve_conflicting_shift_ids?: number[];
}

export interface ChangeDecisionInput {
  expected_version: number;
  to_status: 'approved' | 'declined' | 'pending';
  reason: string;
  resolve_conflicting_shift_ids?: number[];
}

/** Staff review lives under /admin; a company-scoped time supervisor's under /supervisor (#878). */
export type LeaveReviewBase = '/admin' | '/supervisor';

export function createTimekeepingLeaveApi(base: LeaveReviewBase) {
  const root = `${base}/timekeeping_leave_requests`;
  return {
    getWorkspace: (status: LeaveStatusFilter) => api.get<LeaveReviewWorkspace>(root, { status }),
    approve: (id: number, input: ApproveInput) => api.post<{ leave_request: ReviewLeaveRequest }>(`${root}/${id}/approve`, input),
    decline: (id: number, input: { expected_version: number; reason: string }) =>
      api.post<{ leave_request: ReviewLeaveRequest }>(`${root}/${id}/decline`, input),
    undoDecision: (id: number, input: { expected_version: number }) =>
      api.post<{ leave_request: ReviewLeaveRequest }>(`${root}/${id}/undo_decision`, input),
    changeDecision: (id: number, input: ChangeDecisionInput) =>
      api.post<{ leave_request: ReviewLeaveRequest }>(`${root}/${id}/change_decision`, input),
  };
}

export const timekeepingLeaveApi = createTimekeepingLeaveApi('/admin');
export const supervisorTimekeepingLeaveApi = createTimekeepingLeaveApi('/supervisor');
export type TimekeepingLeaveApi = ReturnType<typeof createTimekeepingLeaveApi>;

const LEAVE_DAY_FORMAT = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', weekday: 'short', month: 'short', day: 'numeric' });

/** Leave dates are Guam calendar dates (YYYY-MM-DD); never shift them by the viewer's zone. */
export function formatLeaveDay(date: string): string {
  return LEAVE_DAY_FORMAT.format(new Date(`${date}T00:00:00Z`));
}

const GUAM_TIME = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });

export function formatLeaveWindow(request: Pick<ReviewLeaveRequest, 'start_date' | 'end_date' | 'partial_day' | 'starts_at' | 'ends_at'>): string {
  if (request.partial_day) {
    return `${formatLeaveDay(request.start_date)}, ${GUAM_TIME.format(new Date(request.starts_at))} – ${GUAM_TIME.format(new Date(request.ends_at))}`;
  }
  if (request.start_date === request.end_date) return formatLeaveDay(request.start_date);
  return `${formatLeaveDay(request.start_date)} – ${formatLeaveDay(request.end_date)}`;
}

const STAMP = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });

export function formatLeaveStamp(iso: string): string {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? iso : STAMP.format(date);
}
