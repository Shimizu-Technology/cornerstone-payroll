import api from '@/services/api';

/** p3.06 (#879): the active native timekeeping cutoff for staff and time supervisors. */
export type CutoffStage = '24h' | '4h' | 'locked';
export type CutoffAction = 'lock_now' | 'change' | 'reset';

export interface CutoffNotice {
  notice_id: string;
  stage: CutoffStage;
  cutoff_at: string;
  time_zone: string;
  period: { start_date: string; end_date: string };
  acknowledged: boolean;
}

export interface CutoffHistoryItem {
  action: CutoffAction;
  cutoff_at: string;
  previous_cutoff_at: string;
  reason: string;
  actor_name: string;
  created_at: string;
}

export interface ActiveCutoff {
  period: { id: number; start_date: string; end_date: string; pay_date: string };
  cutoff_at: string;
  policy_cutoff_at: string | null;
  source: 'policy' | 'override';
  state: 'scheduled' | 'locked';
  stage: CutoffStage | 'none';
  notice_version: number;
  time_zone: string;
  pending_approval_count: number;
  /** Operators only. */
  window?: { earliest_at: string; latest_at: string; lock_now_available_at: string };
  history?: CutoffHistoryItem[];
  can_lock_now?: boolean;
  can_change?: boolean;
  can_reset?: boolean;
  unavailable_reason?: string | null;
}

export interface CutoffWorkspace {
  enabled: boolean;
  can_manage: boolean;
  cutoff: ActiveCutoff | null;
  notice: CutoffNotice | null;
}

export type CutoffBase = '/admin' | '/supervisor';

export function createTimekeepingCutoffApi(base: CutoffBase) {
  return {
    get: () => api.get<CutoffWorkspace>(`${base}/timekeeping_cutoff`),
    acknowledge: (notice: Pick<CutoffNotice, 'notice_id' | 'stage'>) =>
      api.post<{ notice: CutoffNotice }>(`${base}/timekeeping_cutoff/acknowledge`, {
        notice_id: notice.notice_id,
        stage: notice.stage,
      }),
    change: (payload: {
      pay_period_id: number;
      lock_action: CutoffAction;
      cutoff_at?: string;
      reason: string;
      request_id: string;
      expected_notice_version: number;
    }) => api.post<CutoffWorkspace>(`${base}/timekeeping_cutoff/changes`, payload),
  };
}

export type TimekeepingCutoffApi = ReturnType<typeof createTimekeepingCutoffApi>;
export const staffCutoffApi = createTimekeepingCutoffApi('/admin');
export const supervisorCutoffApi = createTimekeepingCutoffApi('/supervisor');

export function newCutoffRequestId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  const hex = (length: number) => Array.from({ length }, () => Math.floor(Math.random() * 16).toString(16)).join('');
  return `${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}`;
}

/** "Thu, Dec 17, 5:00 PM" in the cutoff's own time zone. */
export function formatCutoffTime(iso: string, timeZone: string): string {
  return new Intl.DateTimeFormat('en-US', {
    timeZone, weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  }).format(new Date(iso));
}

/** "Dec 1–15" (or "Dec 16–Jan 1" across months). */
export function formatCutoffPeriod(period: { start_date: string; end_date: string }): string {
  const parse = (value: string) => new Date(`${value}T00:00:00Z`);
  const month = (date: Date) => date.toLocaleString('en-US', { month: 'short', timeZone: 'UTC' });
  const start = parse(period.start_date);
  const end = parse(period.end_date);
  const tail = month(start) === month(end) ? `${end.getUTCDate()}` : `${month(end)} ${end.getUTCDate()}`;
  return `${month(start)} ${start.getUTCDate()}–${tail}`;
}
