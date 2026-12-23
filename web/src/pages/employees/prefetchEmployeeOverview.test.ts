import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted((): void => {
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: { getItem: (): null => null, setItem: (): void => undefined, removeItem: (): void => undefined },
  });
});

import { apiClient, tippedOccupationsApi } from '@/services/api';
import { employeeAppRolloutApi } from '@/services/employee-app-rollout-api';
import { employeeNotesApi } from '@/services/employee-notes-api';
import { moduleSwitchesApi } from '@/services/module-switches';
import { prefetchEmployeeOverview, settleEmployeeOverviewPrefetch } from './prefetchEmployeeOverview';

// The real API client and prefetch cache; only the network is replaced. Each
// panel read below is the exact call its component makes on mount.
const spyOnFetch = () => vi.spyOn(globalThis, 'fetch');
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
const employee = { id: 42, company_id: 7, employment_type: 'hourly', status: 'active' } as const;

const panelReads = {
  app: () => employeeAppRolloutApi(7, 'admin').employee(42), // EmployeeAppPanel
  notes: () => employeeNotesApi.list(7, 42), // EmployeeNotesPanel
  tipped: () => tippedOccupationsApi.history(42, 7), // EmployeeTippedOccupations
  timeClock: () => moduleSwitchesApi.get(7), // EmployeeTimeClockCard
};

describe('prefetchEmployeeOverview with the real cache', () => {
  let fetchMock: ReturnType<typeof spyOnFetch>;

  beforeEach(() => {
    fetchMock = spyOnFetch().mockImplementation(async () => Response.json({ data: {} }));
    apiClient.setActiveCompanyId(7);
  });

  afterEach(() => {
    apiClient.setActiveCompanyId(null);
    vi.restoreAllMocks();
  });

  const sent = (): string[] => fetchMock.mock.calls.map(([input, options]) => `${options?.method ?? 'GET'} ${new URL(String(input)).pathname}`);

  it('starts the reads each Overview panel makes, and every panel receives its prefetched answer', async () => {
    prefetchEmployeeOverview(7, 42, true);
    await vi.waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(4));
    expect(sent().sort()).toEqual([
      'GET /api/v1/admin/companies/7/module_switches',
      'GET /api/v1/admin/employees/42/employee_app',
      'GET /api/v1/admin/employees/42/notes',
      'GET /api/v1/admin/employees/42/tipped_occupations',
    ]);
    settleEmployeeOverviewPrefetch(7, 42, employee);
    await Promise.all(Object.values(panelReads).map((read) => read()));
    expect(fetchMock).toHaveBeenCalledTimes(4);
  });

  it('leaves the time clock read alone for people who cannot see that card', async () => {
    prefetchEmployeeOverview(7, 42, false);
    await settle();
    expect(sent()).not.toContain('GET /api/v1/admin/companies/7/module_switches');
  });

  it('never serves a panel data read before a save', async () => {
    prefetchEmployeeOverview(7, 42, true);
    await settle();
    await employeeNotesApi.create(7, 42, 'Called about the address');
    const before = fetchMock.mock.calls.length;
    await panelReads.notes();
    await panelReads.app();
    expect(fetchMock.mock.calls.length).toBe(before + 2);
  });

  it('keeps the app read but drops tipped occupations for a contractor, and the client-wide module switches for an inactive employee', async () => {
    prefetchEmployeeOverview(7, 42, true);
    await settle();
    settleEmployeeOverviewPrefetch(7, 42, { ...employee, employment_type: 'contractor', status: 'terminated' });
    await panelReads.notes();
    // Contractors get the employee app too, so their Employee app card uses the prefetched read.
    await panelReads.app();
    expect(fetchMock).toHaveBeenCalledTimes(4);
    await panelReads.tipped();
    await panelReads.timeClock();
    expect(fetchMock).toHaveBeenCalledTimes(6);
  });

  it('drops every Overview read when the employee did not load', async () => {
    prefetchEmployeeOverview(7, 42, true);
    await settle();
    settleEmployeeOverviewPrefetch(7, 42, null);
    await Promise.all(Object.values(panelReads).map((read) => read()));
    expect(fetchMock).toHaveBeenCalledTimes(8);
  });

  it('never throws, so a prefetch cannot stop the workspace from loading', () => {
    fetchMock.mockImplementation(() => { throw new Error('offline'); });
    expect(() => prefetchEmployeeOverview(7, 42, true)).not.toThrow();
    expect(() => settleEmployeeOverviewPrefetch(7, 42, null)).not.toThrow();
  });
});
