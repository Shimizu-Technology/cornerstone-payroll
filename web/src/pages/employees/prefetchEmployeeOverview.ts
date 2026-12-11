import { employeeAppRolloutApi } from '@/services/employee-app-rollout-api';
import { employeeNotesApi } from '@/services/employee-notes-api';
import { moduleSwitchesApi } from '@/services/module-switches';
import { prefetchReads, tippedOccupationsApi } from '@/services/api';

// The Overview tab's panels (employee app, time clock, notes, tipped
// occupations) each read on mount, which is after the employee loads: a second
// round trip. They need only the ids in the URL, so the workspace starts them
// with the employee. Each call must match the panel's own read exactly, or the
// panel simply asks again. A prefetch is only a head start and never throws.
export function prefetchEmployeeOverview(companyId: number, employeeId: number, timekeeping: boolean): void {
  try {
    prefetchReads(() => {
      void employeeAppRolloutApi(companyId, 'admin').employee(employeeId);
      void employeeNotesApi.list(companyId, employeeId);
      void tippedOccupationsApi.history(employeeId, companyId);
      if (timekeeping) void moduleSwitchesApi.get(companyId);
    });
  } catch {
    // The panels' own reads still run.
  }
}
