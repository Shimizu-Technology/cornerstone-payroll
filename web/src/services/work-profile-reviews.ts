import api from '@/services/api';
import type { EmployeeWorkProfile, EmployeeWorkProfileInput, EmploymentType } from '@/types';

export type WorkProfileReviewMode = 'replace' | 'confirm_existing';

export interface WorkProfileConfirmRow {
  employee_id: number;
  mode: WorkProfileReviewMode;
  profile_id?: number;
  expected_current_profile_id: number | null;
  work_profile: Partial<EmployeeWorkProfileInput>;
}

export type WorkProfileReviewStatus = 'confirmed' | 'needs_confirmation' | 'suggested';

export interface WorkProfileReviewRow {
  employee_id: number;
  name: string;
  job_title: string | null;
  department_name: string | null;
  employment_type: EmploymentType;
  salary_type: string | null;
  pay_rate: string | number | null;
  multiple_hourly_rates: boolean;
  pay_frequency: string | null;
  hire_date: string | null;
  status: WorkProfileReviewStatus;
  status_reason: string | null;
  // Whether a new profile from this page can make the worker's clocked hours
  // payable. When false the reason says what has to be corrected instead.
  fixable: boolean;
  // replace: a new profile from a workweek boundary. confirm_existing: the
  // profile `profile_id` is confirmed where it stands, start date kept; only
  // the overtime decision and its fields change.
  mode: WorkProfileReviewMode;
  profile_id: number | null;
  // The worker's latest profile, open or ended.
  current_profile: EmployeeWorkProfile | null;
  // The hard floor: a new profile can't start before this (null: no floor).
  earliest_effective_on: string | null;
  suggested_effective_on: string | null;
  // A starting point built from the employee record. Never saved on its own.
  suggestion: EmployeeWorkProfileInput | null;
}

export interface WorkProfileReviewList {
  rows: WorkProfileReviewRow[];
  counts: Partial<Record<WorkProfileReviewStatus, number>>;
  can_confirm: boolean;
  max_rows: number;
  open_period_start: string | null;
  // The first day the hours worksheet looks at: the open pay period's first workweek.
  coverage_start: string;
  // While a go-live review is applied but not approved: its date. Coverage
  // is then required from that date, the same as go-live readiness.
  go_live_effective_on?: string | null;
}

export interface WorkProfileRowError {
  employee_id: number;
  error: string;
  details?: Record<string, string[]>;
}

export const workProfileReviewsApi = {
  list: (companyId: number, signal?: AbortSignal) =>
    api.get<{ data: WorkProfileReviewList }>('/admin/employee_work_profile_reviews', undefined, { companyId, signal }),
  confirm: (companyId: number, rows: WorkProfileConfirmRow[]) =>
    api.post<{ data: { confirmed: { employee_id: number; profile: EmployeeWorkProfile }[] } }>(
      '/admin/employee_work_profile_reviews/confirm',
      { rows },
      { companyId },
    ),
};

export function isStaleError(error: unknown): boolean {
  const data = (error as { data?: unknown } | null)?.data;
  return (data as { code?: unknown } | null | undefined)?.code === 'stale_work_profile';
}

// The server answers a failed batch with every row's problem; nothing was saved.
export function rowErrorsFrom(error: unknown): WorkProfileRowError[] {
  const data = (error as { data?: unknown } | null)?.data;
  const rows = (data as { row_errors?: unknown } | null | undefined)?.row_errors;
  return Array.isArray(rows) ? rows.filter((row): row is WorkProfileRowError => typeof row?.employee_id === 'number') : [];
}
