import { moduleSwitchesApi } from '@/services/module-switches';
import { clientTimekeepingAssignmentsApi, timekeepingAssignmentsApi, type TimekeepingAssignmentsWorkspace, type TimekeepingWorkerAssignment } from '@/services/timekeeping-assignments';
import {
  clientTimekeepingKiosksApi,
  timekeepingKiosksApi,
  type AdminKioskCredential,
  type AssignWorkerPinResponse,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';

export type EmployeeTimeClockAudience = 'staff' | 'client';

export interface AssignWorkerPayload {
  schedule_id: number | null;
  review_group_id: number | null;
  site_ids: number[];
  primary_site_id: number | null;
  work_category_ids: number[];
  flexible_hours?: boolean;
}

/** Where the card's quick links go. A client portal can point them at its own pages, or hide one with null. */
export interface EmployeeTimeClockLinks {
  assignments: string | null;
  review: string | null;
  workers: string | null;
}

/**
 * Every call the Employee page's time hub makes. The staff adapter below uses the
 * `/admin/timekeeping_*` endpoints; the client portal supplies its own adapter that
 * speaks the `/client/timekeeping_*` endpoints. The card never knows which one it has.
 */
export interface EmployeeTimeClockApi {
  audience: EmployeeTimeClockAudience;
  links: EmployeeTimeClockLinks;
  isModuleOn: (companyId: number) => Promise<boolean>;
  getKioskWorkspace: () => Promise<TimekeepingKiosksWorkspace>;
  getAssignmentsWorkspace: () => Promise<TimekeepingAssignmentsWorkspace>;
  assignWorker: (employeeId: number, payload: AssignWorkerPayload) => Promise<{ assignment: TimekeepingWorkerAssignment }>;
  assignWorkerPin: (employeeId: string, payload: { mode?: 'worker_self_set' | 'custom' | 'generate'; pin?: string }) => Promise<AssignWorkerPinResponse>;
  configureWorkerCredential: (employeeId: string, payload: { worker_code: string; pin: string }) => Promise<{ credential: AdminKioskCredential }>;
  disableWorkerCredential: (employeeId: string) => Promise<unknown>;
  unlockWorkerCredential: (employeeId: string) => Promise<unknown>;
  checkWorkerPin: typeof timekeepingKiosksApi.checkWorkerPin;
}

/** Cornerstone staff. Each call looks the service up when it runs, so tests can swap the services. */
export const staffEmployeeTimeClockApi: EmployeeTimeClockApi = {
  audience: 'staff',
  links: {
    assignments: '/timekeeping-assignments',
    review: '/timekeeping-review',
    workers: '/timekeeping-kiosks?tab=workers',
  },
  isModuleOn: async (companyId) => {
    const switches = await moduleSwitchesApi.get(companyId);
    return switches.modules.some((item) => item.key === 'timekeeping.phone_clock' && item.on);
  },
  getKioskWorkspace: () => timekeepingKiosksApi.getWorkspace(),
  getAssignmentsWorkspace: () => timekeepingAssignmentsApi.getWorkspace(),
  assignWorker: (employeeId, payload) => timekeepingAssignmentsApi.assignWorker(employeeId, payload),
  assignWorkerPin: (employeeId, payload) => timekeepingKiosksApi.assignWorkerPin(employeeId, payload),
  configureWorkerCredential: (employeeId, payload) => timekeepingKiosksApi.configureWorkerCredential(employeeId, payload),
  disableWorkerCredential: (employeeId) => timekeepingKiosksApi.disableWorkerCredential(employeeId),
  unlockWorkerCredential: (employeeId) => timekeepingKiosksApi.unlockWorkerCredential(employeeId),
  checkWorkerPin: (employeeId, pin) => timekeepingKiosksApi.checkWorkerPin(employeeId, pin),
};

// Company summaries already carry the manager gate. Never probe staff switches.
export function clientEmployeeTimeClockApi(company: { id: number; manage_client_timekeeping?: boolean }): EmployeeTimeClockApi {
  const base = `/companies/${company.id}`;
  return {
    audience: 'client',
    links: {
      assignments: `${base}/timekeeping-assignments`,
      review: `${base}/timekeeping-review`,
      workers: `${base}/timekeeping-kiosks?tab=workers`,
    },
    isModuleOn: async (companyId) => companyId === company.id && company.manage_client_timekeeping === true,
    getKioskWorkspace: () => clientTimekeepingKiosksApi.getWorkspace(),
    getAssignmentsWorkspace: () => clientTimekeepingAssignmentsApi.getWorkspace(),
    assignWorker: (employeeId, payload) => clientTimekeepingAssignmentsApi.assignWorker(employeeId, payload),
    assignWorkerPin: (employeeId, payload) => clientTimekeepingKiosksApi.assignWorkerPin(employeeId, payload),
    configureWorkerCredential: (employeeId, payload) => clientTimekeepingKiosksApi.configureWorkerCredential(employeeId, payload),
    disableWorkerCredential: (employeeId) => clientTimekeepingKiosksApi.disableWorkerCredential(employeeId),
    unlockWorkerCredential: (employeeId) => clientTimekeepingKiosksApi.unlockWorkerCredential(employeeId),
    checkWorkerPin: (employeeId, pin) => clientTimekeepingKiosksApi.checkWorkerPin(employeeId, pin),
  };
}
