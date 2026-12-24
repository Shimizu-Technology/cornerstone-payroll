import api from '@/services/api';
import type { EmployeeWorkProfile, EmployeeWorkProfileInput, EmploymentType } from '@/types';

export type WorkProfileReviewStatus = 'confirmed' | 'needs_confirmation' | 'suggested';

export interface WorkProfileReviewRow {
  employee_id: number;
  name: string;
  job_title: string | null;
  department_name: string | null;
  employment_type: EmploymentType;
  salary_type: string | null;
  pay_rate: string | number | null;
  pay_frequency: string | null;
  hire_date: string | null;
  status: WorkProfileReviewStatus;
  status_reason: string | null;
  current_profile: EmployeeWorkProfile | null;
  earliest_effective_on: string;
  // A starting point built from the employee record. Never saved on its own.
  suggestion: EmployeeWorkProfileInput | null;
}

export interface WorkProfileReviewList {
  rows: WorkProfileReviewRow[];
  counts: Partial<Record<WorkProfileReviewStatus, number>>;
  can_confirm: boolean;
}

export interface WorkProfileRowError {
  employee_id: number;
  error: string;
  details?: Record<string, string[]>;
}

export const workProfileReviewsApi = {
  list: (companyId: number, signal?: AbortSignal) =>
    api.get<{ data: WorkProfileReviewList }>('/admin/employee_work_profile_reviews', undefined, { companyId, signal }),
  confirm: (companyId: number, rows: { employee_id: number; work_profile: EmployeeWorkProfileInput }[]) =>
    api.post<{ data: { confirmed: { employee_id: number; profile: EmployeeWorkProfile }[] } }>(
      '/admin/employee_work_profile_reviews/confirm',
      { rows },
      { companyId },
    ),
};

// The server answers a failed batch with every row's problem; nothing was saved.
export function rowErrorsFrom(error: unknown): WorkProfileRowError[] {
  const data = (error as { data?: unknown } | null)?.data;
  const rows = (data as { row_errors?: unknown } | null | undefined)?.row_errors;
  return Array.isArray(rows) ? rows.filter((row): row is WorkProfileRowError => typeof row?.employee_id === 'number') : [];
}
