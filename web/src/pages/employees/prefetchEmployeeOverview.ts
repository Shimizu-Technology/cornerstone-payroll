import { employeeAppRolloutApi } from '@/services/employee-app-rollout-api';
import { employeeNotesApi } from '@/services/employee-notes-api';
import { moduleSwitchesApi } from '@/services/module-switches';
import { forgetPrefetch, prefetchReads, tippedOccupationsApi } from '@/services/api';
import type { Employee } from '@/types';

// The Overview tab's panels (employee app, time clock, notes, tipped
// occupations) each read on mount, which is after the employee loads: a second
// round trip. They need only the ids in the URL, so the workspace starts them
// with the employee. Each call must match the panel's own read exactly, or the
// panel simply asks again. A prefetch is only a head start and never throws.

type OverviewReads = { app: boolean; notes: boolean; tipped: boolean; timeClock: boolean };

function overviewReads(companyId: number, employeeId: number, which: OverviewReads): void {
  if (which.app) void employeeAppRolloutApi(companyId, 'admin').employee(employeeId);
  if (which.notes) void employeeNotesApi.list(companyId, employeeId);
  if (which.tipped) void tippedOccupationsApi.history(employeeId, companyId);
  if (which.timeClock) void moduleSwitchesApi.get(companyId);
}

export function prefetchEmployeeOverview(companyId: number, employeeId: number, timekeeping: boolean): void {
  try {
    prefetchReads(() => overviewReads(companyId, employeeId, { app: true, notes: true, tipped: true, timeClock: timekeeping }));
  } catch {
    // The panels' own reads still run.
  }
}

/**
 * Once the employee answers, drops the reads whose panel won't mount, so no
 * prefetched read (the client-wide module switches included) outlives the visit
 * unused: tipped occupations and the employee app card aren't shown for contractors, the time clock card
 * only for active employees, and nothing mounts if the employee didn't load.
 */
export function settleEmployeeOverviewPrefetch(companyId: number, employeeId: number, employee: Pick<Employee, 'id' | 'company_id' | 'employment_type' | 'status'> | null): void {
  const loaded = employee !== null && employee.id === employeeId && employee.company_id === companyId;
  try {
    forgetPrefetch(() => overviewReads(companyId, employeeId, {
      app: !loaded || employee.employment_type === 'contractor',
      notes: !loaded,
      tipped: !loaded || employee.employment_type === 'contractor',
      timeClock: employee === null || employee.status !== 'active',
    }));
  } catch {
    // Nothing to drop.
  }
}
