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

export interface TimekeepingReviewGroupReviewer {
  id: number;
  review_group_id: number;
  user_id: number;
  user_name: string | null;
  user_email: string | null;
  user_role: string | null;
  status: 'active' | 'revoked';
  assigned_at: string;
  assigned_by_name: string | null;
  revoked_at: string | null;
}

export interface TimekeepingEligibleReviewer {
  id: number;
  name: string;
  email: string;
  role: string;
}

export interface TimekeepingReviewGroup {
  id: number;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
  archived_at: string | null;
  reviewers?: TimekeepingReviewGroupReviewer[];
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
  flexible_hours?: boolean;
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
  shift_id?: number;
  punch_id?: number;
  worker_assignment_id: number;
  assignment_version?: number;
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

export interface TimekeepingEvidencePagination {
  page: number;
  per_page: number;
  total_count: number;
  total_pages: number;
  has_more: boolean;
  next_page: number | null;
  prev_page: number | null;
}

export interface TimekeepingAssignmentsWorkspace {
  company_id: number;
  timezone: string;
  workweek_starts_on_weekday: number;
  // What a worker with no assignment yet starts on (on where the company uses no schedules).
  flexible_hours_default?: boolean;
  can_manage_reviewers?: boolean;
  sites: TimekeepingSite[];
  review_groups: TimekeepingReviewGroup[];
  eligible_reviewers?: TimekeepingEligibleReviewer[];
  work_categories: TimekeepingWorkCategory[];
  schedules: TimekeepingSchedule[];
  workers: TimekeepingWorkerRow[];
}

export interface TimekeepingWorkerDetail {
  employee: { id: number; full_name: string; status: string };
  current_assignment: TimekeepingWorkerAssignment | null;
  assignment_history: TimekeepingWorkerAssignment[];
  work_choice_evidence: TimekeepingWorkChoiceEvidence[];
  work_choice_evidence_pagination?: TimekeepingEvidencePagination;
}

const TIME_PATTERN = /^([01]\d|2[0-3]):([0-5]\d)$/;

export function parseTimeToMinutes(value: string): number | null {
  const trimmed = value.trim();
  const match = TIME_PATTERN.exec(trimmed);
  if (!match) return null;
  const hours = Number(match[1]);
  const mins = Number(match[2]);
  return hours * 60 + mins;
}

const createTimekeepingAssignmentsApi = (base: '/admin' | '/client') => ({
  getWorkspace: () => api.get<TimekeepingAssignmentsWorkspace>(`${base}/timekeeping_assignments`),
  getWorkerDetail: (employeeId: number, options?: { evidencePage?: number; evidencePerPage?: number }) => {
    const query = new URLSearchParams();
    if (options?.evidencePage && options.evidencePage > 0) {
      query.set('evidence_page', String(options.evidencePage));
    }
    if (options?.evidencePerPage && options.evidencePerPage > 0) {
      query.set('evidence_per_page', String(options.evidencePerPage));
    }
    const suffix = query.toString() ? `?${query.toString()}` : '';
    return api.get<TimekeepingWorkerDetail>(`${base}/timekeeping_assignments/workers/${employeeId}${suffix}`);
  },
  createSite: (payload: { name: string; code?: string; timezone?: string }) =>
    api.post<{ site: TimekeepingSite }>(`${base}/timekeeping_assignments/sites`, payload),
  updateSite: (id: number, payload: { name?: string; code?: string | null; timezone?: string }) =>
    api.patch<{ site: TimekeepingSite }>(`${base}/timekeeping_assignments/sites/${id}`, payload),
  archiveSite: (id: number) =>
    api.post<{ site: TimekeepingSite }>(`${base}/timekeeping_assignments/sites/${id}/archive`, {}),
  unarchiveSite: (id: number) =>
    api.post<{ site: TimekeepingSite }>(`${base}/timekeeping_assignments/sites/${id}/unarchive`, {}),
  createReviewGroup: (payload: { name: string; code?: string }) =>
    api.post<{ review_group: TimekeepingReviewGroup }>(`${base}/timekeeping_assignments/review_groups`, payload),
  archiveReviewGroup: (id: number) =>
    api.post<{ review_group: TimekeepingReviewGroup }>(`${base}/timekeeping_assignments/review_groups/${id}/archive`, {}),
  createWorkCategory: (payload: { name: string; code?: string }) =>
    api.post<{ work_category: TimekeepingWorkCategory }>(`${base}/timekeeping_assignments/work_categories`, payload),
  archiveWorkCategory: (id: number) =>
    api.post<{ work_category: TimekeepingWorkCategory }>(`${base}/timekeeping_assignments/work_categories/${id}/archive`, {}),
  createSchedule: (payload: {
    name: string;
    timezone?: string;
    workdays: number[];
    start_time_minutes: number;
    end_time_minutes: number;
    crosses_midnight?: boolean;
    early_clock_in_minutes?: number;
  }) => api.post<{ schedule: TimekeepingSchedule }>(`${base}/timekeeping_assignments/schedules`, payload),
  archiveSchedule: (id: number) =>
    api.post<{ schedule: TimekeepingSchedule }>(`${base}/timekeeping_assignments/schedules/${id}/archive`, {}),
  assignWorker: (
    employeeId: number,
    payload: {
      schedule_id: number | null;
      review_group_id: number | null;
      site_ids: number[];
      primary_site_id: number | null;
      work_category_ids: number[];
      flexible_hours?: boolean;
    },
  ) => api.put<{ assignment: TimekeepingWorkerAssignment }>(`${base}/timekeeping_assignments/workers/${employeeId}`, payload),
});

export const timekeepingAssignmentsApi = {
  ...createTimekeepingAssignmentsApi('/admin'),
  assignReviewer: (reviewGroupId: number, userId: number): Promise<{ reviewer: TimekeepingReviewGroupReviewer }> =>
    api.post<{ reviewer: TimekeepingReviewGroupReviewer }>(
      `/admin/timekeeping_assignments/review_groups/${reviewGroupId}/reviewers`,
      { user_id: userId },
    ),
  revokeReviewer: (reviewGroupId: number, userId: number): Promise<{ reviewer: TimekeepingReviewGroupReviewer }> =>
    api.post<{ reviewer: TimekeepingReviewGroupReviewer }>(
      `/admin/timekeeping_assignments/review_groups/${reviewGroupId}/reviewers/${userId}/revoke`,
      {},
    ),
};
export const clientTimekeepingAssignmentsApi = createTimekeepingAssignmentsApi('/client');
