import api, { type BlobDownload } from '@/services/api';

export type WorkforceExportKind = 'hours_summary_pdf' | 'timesheet_pdf' | 'detailed_csv' | 'summary_csv';
export type WorkforceReviewStatus = 'approved' | 'pending' | 'needs_correction' | 'denied';

export interface WorkforceHoursTotals {
  shift_count: number;
  denied_shift_count: number;
  worked_seconds: number;
  regular_seconds: number;
  overtime_seconds: number;
  paid_break_seconds: number;
  unpaid_break_seconds: number;
  approved_seconds: number;
  pending_seconds: number;
  needs_correction_seconds: number;
  denied_seconds: number;
  worked_hours: string;
  regular_hours: string;
  overtime_hours: string;
  paid_break_hours: string;
  unpaid_break_hours: string;
  approved_hours: string;
  pending_hours: string;
  needs_correction_hours: string;
  denied_hours: string;
}

export interface WorkforceHoursRow {
  shift_id: number;
  clock_subject_id: number;
  employee_id: number | null;
  worker_name: string;
  /** `id` is null for a shift with no review group (staff company-wide scope). */
  review_group: { id: number | null; name: string | null };
  work_category: string | null;
  site: string | null;
  work_date: string;
  clocked_in_at: string;
  clocked_out_at: string | null;
  corrected: boolean;
  clock_out_missing?: boolean;
  review_status: WorkforceReviewStatus;
  counted: boolean;
  worked_seconds: number;
  regular_seconds: number;
  overtime_seconds: number;
  paid_break_seconds: number;
  unpaid_break_seconds: number;
  exceptions: string[];
  notes: string[];
}

export interface WorkforceHoursWorker {
  /** Identifies the worker even when no employee record is linked. */
  clock_subject_id: number;
  employee_id: number | null;
  name: string;
  review_groups: string[];
  totals: WorkforceHoursTotals;
  open_shift_count: number;
  shift_ids: number[];
}

export interface QuickPayPeriod {
  start_date: string;
  end_date: string;
}

export interface WorkforceHoursPreview {
  company: { id: number; name: string; demo: boolean };
  scope: {
    from_date: string;
    to_date: string;
    review_groups: { id: number; name: string }[];
    /** True when shifts with no review group are included (staff, no group picked). */
    unassigned_included: boolean;
    employee_id: number | null;
    timezone: string;
  };
  audience: 'staff' | 'supervisor' | 'client';
  formats: { key: WorkforceExportKind; label: string }[];
  review_group_options: { id: number; name: string }[];
  pay_periods: { id: number; start_date: string; end_date: string }[];
  /** This and last pay period's dates, from pay runs or the pay schedule; missing when the company has neither. */
  quick_pay_periods?: {
    current?: QuickPayPeriod;
    last?: QuickPayPeriod;
  };
  rows: WorkforceHoursRow[];
  open_shifts: {
    shift_id: number;
    clock_subject_id: number;
    employee_id: number | null;
    worker_name: string;
    review_group: { id: number | null; name: string | null };
    work_date: string;
    clocked_in_at: string;
  }[];
  workers: WorkforceHoursWorker[];
  totals: WorkforceHoursTotals;
  notes: string[];
  reference: string;
  generated_at: string;
}

export interface WorkforceHoursScope {
  from_date: string;
  to_date: string;
  review_group_id?: number;
  employee_id?: number;
  /** Staff only: the API then uses the pay period's dates. */
  pay_period_id?: number;
}

function query(scope: WorkforceHoursScope): Record<string, string | number | undefined> {
  if (scope.pay_period_id) {
    return { pay_period_id: scope.pay_period_id, review_group_id: scope.review_group_id, employee_id: scope.employee_id };
  }
  return { from_date: scope.from_date, to_date: scope.to_date, review_group_id: scope.review_group_id, employee_id: scope.employee_id };
}

export interface TimekeepingWorkforceExportsApi {
  preview: (scope: WorkforceHoursScope) => Promise<WorkforceHoursPreview>;
  download: (kind: WorkforceExportKind, scope: WorkforceHoursScope) => Promise<BlobDownload>;
}

/** Staff (`/admin`) or time supervisor (`/supervisor`) hours exports (#883). */
export function createTimekeepingWorkforceExportsApi(prefix: '/admin' | '/supervisor' | '/client'): TimekeepingWorkforceExportsApi {
  return {
    preview: (scope) => api.get<WorkforceHoursPreview>(`${prefix}/timekeeping_workforce_exports`, query(scope)),
    download: (kind, scope) => api.getBlobWithParams(`${prefix}/timekeeping_workforce_exports/download`, { kind, ...query(scope) }),
  };
}

export const timekeepingWorkforceExportsApi = createTimekeepingWorkforceExportsApi('/admin');
export const clientTimekeepingWorkforceExportsApi = createTimekeepingWorkforceExportsApi('/client');
export const supervisorWorkforceExportsApi = createTimekeepingWorkforceExportsApi('/supervisor');
