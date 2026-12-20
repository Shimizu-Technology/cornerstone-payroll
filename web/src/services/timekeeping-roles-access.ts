import api, { usersApi } from '@/services/api';
import { createTimekeepingReviewsApi } from '@/services/timekeeping-reviews';

export type RolesAccessRoleKey =
  | 'employee'
  | 'time_supervisor'
  | 'client_administrator'
  | 'firm_payroll_staff'
  | 'firm_administrator';

export interface RolesAccessRole {
  key: RolesAccessRoleKey;
  name: string;
  scope: string;
  can: string[];
  cannot: string[];
}

export interface RolesAccessGuide {
  company: { id: number; name: string };
  self_review: { key: string; label: string; description: string };
  roles: RolesAccessRole[];
  viewer: {
    role: RolesAccessRoleKey;
    review_groups: { id: number; name: string }[];
    employee_view_available: boolean;
  };
}

/** One employee-view entrance per employer, for a supervisor who also works for several companies. */
export interface EmployeeViewLink {
  company_id: number;
  company_name: string;
  url: string;
}

export interface SupervisorContext {
  user: { id: number; name: string; email: string };
  companies: { id: number; name: string; demo: boolean; leave_requests_available?: boolean; today_available?: boolean; statements_available?: boolean }[];
  employee_app_url: string | null;
  employee_app_urls?: EmployeeViewLink[];
}

export const supervisorTimekeepingReviewsApi = createTimekeepingReviewsApi('/supervisor');

export const timekeepingRolesAccessApi = {
  getAdminGuide: () => api.get<RolesAccessGuide>('/admin/timekeeping_roles_access'),
  getSupervisorGuide: () => api.get<RolesAccessGuide>('/supervisor/roles_access'),
  getSupervisorContext: () => api.get<SupervisorContext>('/supervisor/context'),
  // The API refuses a company whose phone clock is off (#874).
  inviteTimeSupervisor: (data: { email: string; name: string; companyId: number }) =>
    usersApi.create({ email: data.email, name: data.name, role: 'time_supervisor', company_ids: [data.companyId] }),
};
