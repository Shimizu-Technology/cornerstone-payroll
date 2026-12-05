import api from '@/services/api';

export interface TimekeepingSite {
  id: number;
  name: string;
  code: string | null;
  timezone: string;
  status: 'active' | 'archived';
  archived_at: string | null;
  is_primary?: boolean;
}

export interface TimekeepingReviewGroup {
  id: number;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
  archived_at: string | null;
}

export interface TimekeepingWorkCategory {
  id: number;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
  archived_at: string | null;
}

export interface TimekeepingSchedule {
  id: number;
  name: string;
  timezone: string;
  workdays: number[];
  start_time_minutes: number;
  end_time_minutes: number;
  crosses_midnight: boolean;
  early_clock_in_minutes: number;
  status: 'active' | 'archived';
  archived_at: string | null;
}

export interface TimekeepingWorkerAssignment {
  id: number;
  employee_id: number;
  version: number;
  status: 'active' | 'superseded';
  assigned_at: string;
  assigned_by_name: string | null;
  superseded_at: string | null;
  schedule: TimekeepingSchedule | null;
  review_group: TimekeepingReviewGroup | null;
  sites: TimekeepingSite[];
  work_categories: TimekeepingWorkCategory[];
}

export interface TimekeepingWorkerRow {
  employee_id: number;
  full_name: string;
  status: string;
  assignment: TimekeepingWorkerAssignment | null;
  evidence_count: number;
}

export interface TimekeepingWorkChoiceEvidence {
  id: number;
  worker_assignment_id: number;
  site_id: number;
  site_name: string;
  site_status: string;
  work_category_id: number;
  work_category_name: string;
  work_category_status: string;
  schedule_id: number | null;
  schedule_name: string | null;
  schedule_status: string | null;
  review_group_id: number | null;
  review_group_name: string | null;
  review_group_status: string | null;
  note: string | null;
  recorded_at: string;
  work_date: string;
  timezone: string;
}

export interface TimekeepingAssignmentsWorkspace {
  company_id: number;
  timezone: string;
  workweek_starts_on_weekday: number;
  sites: TimekeepingSite[];
  review_groups: TimekeepingReviewGroup[];
  work_categories: TimekeepingWorkCategory[];
  schedules: TimekeepingSchedule[];
  workers: TimekeepingWorkerRow[];
}

export interface TimekeepingWorkerDetail {
  employee: { id: number; full_name: string; status: string };
  current_assignment: TimekeepingWorkerAssignment | null;
  assignment_history: TimekeepingWorkerAssignment[];
  work_choice_evidence: TimekeepingWorkChoiceEvidence[];
}

export const timekeepingAssignmentsApi = {
  getWorkspace: () => api.get<TimekeepingAssignmentsWorkspace>('/admin/timekeeping_assignments'),
  getWorkerDetail: (employeeId: number) =>
    api.get<TimekeepingWorkerDetail>(`/admin/timekeeping_assignments/workers/${employeeId}`),
  createSite: (payload: { name: string; code?: string; timezone?: string }) =>
    api.post<{ site: TimekeepingSite }>('/admin/timekeeping_assignments/sites', payload),
  archiveSite: (id: number) =>
    api.post<{ site: TimekeepingSite }>(`/admin/timekeeping_assignments/sites/${id}/archive`, {}),
  createReviewGroup: (payload: { name: string; code?: string }) =>
    api.post<{ review_group: TimekeepingReviewGroup }>('/admin/timekeeping_assignments/review_groups', payload),
  archiveReviewGroup: (id: number) =>
    api.post<{ review_group: TimekeepingReviewGroup }>(`/admin/timekeeping_assignments/review_groups/${id}/archive`, {}),
  createWorkCategory: (payload: { name: string; code?: string }) =>
    api.post<{ work_category: TimekeepingWorkCategory }>('/admin/timekeeping_assignments/work_categories', payload),
  archiveWorkCategory: (id: number) =>
    api.post<{ work_category: TimekeepingWorkCategory }>(`/admin/timekeeping_assignments/work_categories/${id}/archive`, {}),
  createSchedule: (payload: {
    name: string;
    timezone?: string;
    workdays: number[];
    start_time_minutes: number;
    end_time_minutes: number;
    crosses_midnight?: boolean;
    early_clock_in_minutes?: number;
  }) => api.post<{ schedule: TimekeepingSchedule }>('/admin/timekeeping_assignments/schedules', payload),
  archiveSchedule: (id: number) =>
    api.post<{ schedule: TimekeepingSchedule }>(`/admin/timekeeping_assignments/schedules/${id}/archive`, {}),
  assignWorker: (
    employeeId: number,
    payload: {
      schedule_id: number | null;
      review_group_id: number | null;
      site_ids: number[];
      primary_site_id: number | null;
      work_category_ids: number[];
    },
  ) => api.put<{ assignment: TimekeepingWorkerAssignment }>(`/admin/timekeeping_assignments/workers/${employeeId}`, payload),
};
