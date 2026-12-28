import type { TimekeepingShortLunch } from '@/lib/short-lunch';
import api, { type BlobDownload } from '@/services/api';
import type { WorkLineInput } from '@/lib/work-lines';
import type { WorkDetailLine, WorkLogResult } from '@/services/timekeeping-work-details';

export type HoursStatus = 'approved' | 'pending' | 'needs_correction' | 'denied' | 'submitted';
export type HoursSource = 'clock' | 'day_log' | 'time_only';
export type HoursFlag = 'uncategorized' | 'client_less' | 'overlapping' | 'unresolved';
export type ExportKind = 'payroll_hours_pdf' | 'timesheet_pdf' | 'detail_csv' | 'summary_csv';

export interface HoursAmount { minutes: number; hours: string }

export interface HoursSums extends HoursAmount {
  by_status: Record<HoursStatus, HoursAmount>;
}

export interface HoursPerson { key: string; name: string; kind: 'employee' | 'time_only' }

export interface HoursPeriod {
  key: string;
  start_date: string;
  end_date: string;
  label: string;
  source: 'pay_run' | 'schedule' | 'open' | 'month' | 'custom';
  source_label: string;
  current: boolean;
}

export interface HoursChoice { id: string | null; name: string; status: string | null; internal?: boolean }

export interface HoursRow {
  key: string;
  target_key: string | null;
  person: HoursPerson;
  work_date: string;
  source: HoursSource;
  status: HoursStatus;
  minutes: number;
  hours: string;
  client: HoursChoice | null;
  category: HoursChoice | null;
  task: HoursChoice | null;
  period_type: string | null;
  period_start: string | null;
  description: string | null;
  adjustment: boolean;
  shift_id: string | null;
  work_log_id: string | null;
  entry_source: string;
  clocked_in_at: string | null;
  clocked_out_at: string | null;
  flags: HoursFlag[];
  reasons: string[];
  overlap_reasons: string[];
}

export interface HoursOpenSession {
  key: string;
  person: HoursPerson;
  work_date: string;
  shift_id: string;
  clocked_in_at: string;
  reasons: string[];
}

/** A session or day log that can be corrected, with its lines in force. */
export interface HoursTarget {
  key: string;
  kind: 'shift' | 'day_log';
  shift_id: string | null;
  work_log_id: string | null;
  work_date: string;
  person: HoursPerson;
  entry_source: string;
  worked_minutes: number | null;
  total_minutes: number;
  version: number;
  review_status: string | null;
  lines: WorkDetailLine[];
  self_review_blocked: boolean;
  /** A saved export covers this date: a correction needs confirming. */
  covered_by_export: boolean;
  /** Unpaid lunches under 20 minutes on a clock session (a note only; never in totals or exports). */
  short_lunches?: TimekeepingShortLunch[];
}

export interface HoursPersonSummary extends HoursPerson, HoursSums {
  by_flag: Record<HoursFlag, HoursAmount & { count: number }>;
  days: number;
  clients: Array<HoursSums & { name: string; unassigned: boolean; internal: boolean }>;
  categories: Array<HoursSums & { name: string; unassigned: boolean; internal: boolean }>;
}

export interface HoursDay extends HoursSums {
  date: string;
  flagged_count: number;
  people: Array<HoursPerson & HoursSums & { flags: HoursFlag[] }>;
}

export interface HoursReportPayload {
  company: { name: string; demo: boolean };
  period: HoursPeriod;
  statuses: Array<{ key: HoursStatus; label: string }>;
  sources: Array<{ key: HoursSource; label: string }>;
  flags: Array<{ key: HoursFlag; label: string; note: string }>;
  totals: HoursSums & {
    by_source: Record<HoursSource, HoursAmount>;
    by_flag: Record<HoursFlag, HoursAmount & { count: number }>;
    people_count: number;
    row_count: number;
    open_session_count: number;
  };
  readiness: 'complete' | 'draft';
  people: HoursPersonSummary[];
  daily: HoursDay[];
  clients: Array<HoursSums & { name: string; unassigned: boolean; internal: boolean }>;
  categories: Array<HoursSums & { name: string; unassigned: boolean; internal: boolean }>;
  rows: HoursRow[];
  open_sessions: HoursOpenSession[];
  targets: Record<string, HoursTarget>;
  notes: string[];
  fingerprint: string;
  generated_at: string;
}

export interface ExportChange {
  kind: string;
  label: string;
  actor: string | null;
  at: string;
  reason: string | null;
  person: string | null;
  work_date: string | null;
}

export interface ExportStatus {
  stale: boolean;
  saved_totals: HoursSums;
  current_totals: HoursSums;
  delta: HoursSums;
  changes: ExportChange[];
  changes_truncated: boolean;
  new_time: {
    clock_sessions?: number;
    recovered_sessions?: number;
    open_sessions?: number;
    worker_splits?: number;
    day_logs?: number;
    time_only_entries?: number;
  };
  /** Breaks, punches, recovery events or exceptions added to the period's sessions since the export. */
  evidence_changes?: number;
  /** Time differs in a way the lists above don't itemize. */
  other_changes_detected?: boolean;
}

export interface SavedExport {
  id: string;
  reference: string;
  kind: ExportKind;
  kind_label: string;
  period: { start_date: string; end_date: string; source: string; key: string };
  person_key: string | null;
  person_name: string | null;
  readiness: 'complete' | 'draft';
  content_sha256: string;
  source_fingerprint: string;
  file_name: string;
  byte_size: number;
  created_by: string | null;
  created_at: string;
  totals: HoursSums;
  status?: ExportStatus;
}

export interface HoursReportWorkspace {
  enabled: boolean;
  reviewer_scope: boolean;
  time_only_included: boolean;
  period: HoursPeriod;
  periods: HoursPeriod[];
  limits: { max_range_days: number };
  rules: { required_from: string | null; task_required: boolean; version: number };
  choices: unknown;
  report: HoursReportPayload;
  exports: SavedExport[];
}

/** A pay period (by key) or custom dates. */
export interface PeriodChoice { period?: string; from?: string; to?: string }

export interface HoursCorrectionBody {
  target_kind: 'shift' | 'day_log';
  target_id: string;
  action_key: string;
  expected_version: number;
  reason: string;
  lines: WorkLineInput[];
  export_acknowledged: boolean;
}

function query(choice: PeriodChoice): Record<string, string> {
  return Object.fromEntries(Object.entries(choice).filter(([, value]) => value)) as Record<string, string>;
}

export const timekeepingHoursReportApi = {
  getWorkspace: (choice: PeriodChoice = {}) => api.get<HoursReportWorkspace>('/admin/timekeeping_hours_report', query(choice)),
  getHistory: () => api.get<{ exports: SavedExport[]; truncated: boolean }>('/admin/timekeeping_hours_report/exports'),
  /** reused: the same time was already saved, so that export came back instead of another copy. */
  createExport: (body: PeriodChoice & { kind: ExportKind; person_key?: string }) =>
    api.post<{ export: SavedExport; reused?: boolean }>('/admin/timekeeping_hours_report/exports', body),
  downloadExport: (id: string): Promise<BlobDownload> =>
    api.getBlobWithParams(`/admin/timekeeping_hours_report/exports/${encodeURIComponent(id)}/download`),
  correct: (body: HoursCorrectionBody) =>
    api.post<WorkLogResult & { covered_exports: string[]; export_acknowledged: boolean }>('/admin/timekeeping_hours_report/corrections', body),
};
