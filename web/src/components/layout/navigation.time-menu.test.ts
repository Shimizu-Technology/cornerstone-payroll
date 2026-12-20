// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { getVisibleNavigationGroups, type NavigationCompany, type NavigationContext } from './navigation';

function staffContext(company: NavigationCompany): NavigationContext {
  return {
    user: { role: 'admin', organization_id: 1 },
    isAdmin: true,
    isSuperAdmin: false,
    isAccountant: false,
    isClient: false,
    hasCapability: () => true,
    canManageClientConfiguration: true,
    canManageClientAdministration: true,
    canViewClientManagement: true,
    activeCompany: company,
    activeCompanyId: company.id,
    activeOrganizationId: 1,
    companies: [company],
    verificationCompany: null,
    staffEntitlements: null,
    permitsCompanyModule: () => true,
    entitlesCompanyModule: () => true,
    permitsOrganizationModule: () => true,
    w2cCorrectionsAvailable: false,
    accountingHandoffAvailable: false,
    remittanceQueueAvailable: false,
  };
}

const timeLabels = (company: NavigationCompany) =>
  getVisibleNavigationGroups(staffContext(company)).find(({ group }) => group.id === 'time')?.entries.map((entry) => entry.label) ?? [];
const setupIds = (company: NavigationCompany) =>
  getVisibleNavigationGroups(staffContext(company)).find(({ group }) => group.id === 'client_setup')?.entries.map((entry) => entry.id) ?? [];

describe('Time & shifts for staff', () => {
  it('hides the whole section for a client that has never used time tracking', () => {
    const restaurant = { id: 7, demo: true, timekeeping_used: false, aire_source_active: false };
    expect(timeLabels(restaurant)).toEqual([]);
    expect(getVisibleNavigationGroups(staffContext(restaurant)).map(({ group }) => group.id)).not.toContain('time');
    expect(setupIds(restaurant)).not.toContain('timekeeping-roles-access');
    expect(setupIds(restaurant)).not.toContain('timekeeping-location-rules');
    // Where hours come from stays reachable, so staff can still connect a time clock.
    expect(setupIds(restaurant)).toContain('time-tracking-sources');
  });

  it('keeps the timekeeping pages once the phone clock has been on, and time history review only with AIRE', () => {
    const labels = timeLabels({ id: 7, demo: true, timekeeping_used: true, aire_source_active: false });
    expect(labels).toEqual(expect.arrayContaining(['Review shifts', 'Time-clock kiosks', 'Timekeeping activity']));
    expect(labels).not.toContain('Review time history');

    expect(timeLabels({ id: 8, demo: false, timekeeping_used: false, aire_source_active: true })).toEqual(['Review time history']);
  });

  it('offers Leave requests on a demo company only, even where a real company has used the phone clock', () => {
    expect(timeLabels({ id: 7, demo: true, timekeeping_used: true, phone_clock_on: true })).toContain('Leave requests');
    const real = { id: 9, demo: false, timekeeping_used: true, phone_clock_on: true, aire_source_active: false };
    expect(timeLabels(real)).not.toContain('Leave requests');
    expect(getVisibleNavigationGroups(staffContext(real)).flatMap(({ entries }) => entries.map((entry) => entry.id))).not.toContain('timekeeping-leave');
  });

  it('offers Clock rules on a demo company with the phone clock on only, never on a real company where it is open (p3.02)', () => {
    expect(setupIds({ id: 7, demo: true, timekeeping_used: true, phone_clock_on: true })).toContain('timekeeping-clock-rules');
    expect(setupIds({ id: 7, demo: true, timekeeping_used: true, phone_clock_on: false })).not.toContain('timekeeping-clock-rules');
    const real = { id: 9, demo: false, timekeeping_used: true, phone_clock_on: true, aire_source_active: false };
    expect(getVisibleNavigationGroups(staffContext(real)).flatMap(({ entries }) => entries.map((entry) => entry.id))).not.toContain('timekeeping-clock-rules');
  });

  it('offers Clock rules to a real client only once timekeeping.clock_rules is on, with the phone clock open (AP-1)', () => {
    const allIds = (company: NavigationCompany, overrides: Partial<NavigationContext> = {}) =>
      getVisibleNavigationGroups({ ...staffContext(company), ...overrides }).flatMap(({ entries }) => entries.map((entry) => entry.id));
    const optedIn = {
      id: 9, demo: false, active: true, timekeeping_used: true, phone_clock_on: true, cutoff_controls_on: true, clock_rules_on: true,
      aire_source_active: false,
    };
    expect(setupIds(optedIn)).toContain('timekeeping-clock-rules');
    // Cutoff notices alone (the Cornerstone Tax shape plus cutoff) keep it hidden.
    expect(allIds({ ...optedIn, clock_rules_on: false })).not.toContain('timekeeping-clock-rules');
    expect(allIds({ ...optedIn, clock_rules_on: undefined })).not.toContain('timekeeping-clock-rules');
    // The phone clock closed, an inactive client, a client user, or no configuration access hide it.
    expect(allIds({ ...optedIn, phone_clock_on: false })).not.toContain('timekeeping-clock-rules');
    expect(allIds({ ...optedIn, active: false })).not.toContain('timekeeping-clock-rules');
    expect(allIds(optedIn, { isClient: true })).not.toContain('timekeeping-clock-rules');
    expect(allIds(optedIn, { canManageClientConfiguration: false })).not.toContain('timekeeping-clock-rules');
  });

  it('offers Time lock to staff given the right who cannot open Review shifts, for that client only (W-D)', () => {
    const client = { id: 9, demo: false, active: true, timekeeping_used: true, phone_clock_on: true, can_lock_time: true };
    const ids = (company: NavigationCompany, overrides: Partial<NavigationContext> = {}) =>
      getVisibleNavigationGroups({ ...staffContext(company), isAdmin: false, isAccountant: true, canManageClientConfiguration: false, canManageClientAdministration: false, hasCapability: () => false, ...overrides })
        .flatMap(({ entries }) => entries.map((entry) => entry.id));
    expect(ids(client)).toContain('timekeeping-lock');
    expect(ids(client)).not.toContain('timekeeping-review');
    expect(ids({ ...client, can_lock_time: false })).not.toContain('timekeeping-lock');
    expect(ids({ ...client, can_lock_time: undefined })).not.toContain('timekeeping-lock');
    expect(ids(client, { activeCompanyId: 10 })).not.toContain('timekeeping-lock');
    expect(ids(client, { isClient: true })).not.toContain('timekeeping-lock');
    // Review shifts already has the same controls.
    expect(ids(client, { canManageClientConfiguration: true })).not.toContain('timekeeping-lock');
  });

  it('offers Workforce history to a real client the server marks open, staff only, with the capability', () => {
    const allIds = (company: NavigationCompany, overrides: Partial<NavigationContext> = {}) =>
      getVisibleNavigationGroups({ ...staffContext(company), ...overrides }).flatMap(({ entries }) => entries.map((entry) => entry.id));
    const open = {
      id: 9, demo: false, active: true, timekeeping_used: false, phone_clock_on: false, aire_source_active: true,
      external_workforce_history_enabled: true,
    };
    expect(allIds(open)).toContain('external-workforce-history');
    expect(allIds({ ...open, external_workforce_history_enabled: false })).not.toContain('external-workforce-history');
    expect(allIds({ ...open, external_workforce_history_enabled: undefined })).not.toContain('external-workforce-history');
    expect(allIds(open, { isClient: true })).not.toContain('external-workforce-history');
    expect(allIds(open, { hasCapability: (capability: string) => capability !== 'manage_external_workforce_history' }))
      .not.toContain('external-workforce-history');
    // A demo keeps its own rule: the phone clock on right now.
    expect(allIds({ id: 7, demo: true, timekeeping_used: true, phone_clock_on: true })).toContain('external-workforce-history');
    expect(allIds({ id: 7, demo: true, timekeeping_used: true, phone_clock_on: false, external_workforce_history_enabled: true }))
      .not.toContain('external-workforce-history');
  });

  it('shows a real client the timekeeping pages only once the server says the phone clock has been on', () => {
    expect(timeLabels({ id: 9, demo: false, timekeeping_used: true, aire_source_active: false }))
      .toEqual(expect.arrayContaining(['Review shifts', 'Time-clock kiosks', 'Timekeeping activity']));
    expect(timeLabels({ id: 9, demo: false, timekeeping_used: false, aire_source_active: false })).toEqual([]);
    expect(timeLabels({ id: 9, demo: false, aire_source_active: false })).toEqual([]);
  });

  it('shows an ordinary real client the timekeeping pages without the practice-only choices and Tax time history', () => {
    const ordinary = { id: 9, demo: false, timekeeping_used: true, timekeeping_practice_company: false, aire_source_active: false };
    const labels = timeLabels(ordinary);
    expect(labels).toEqual(expect.arrayContaining(['Review shifts', 'Time-clock kiosks', 'Timekeeping activity']));
    expect(labels).not.toContain('Client & task choices');
    expect(labels).not.toContain('Tax time history');
    // No hint (an older server) is treated as not the practice company.
    expect(timeLabels({ id: 9, demo: false, timekeeping_used: true, aire_source_active: false })).not.toContain('Tax time history');
  });

  it('shows the practice company its choices and Tax time history, and a demo client keeps them', () => {
    const practice = timeLabels({ id: 10, demo: false, timekeeping_used: true, timekeeping_practice_company: true, aire_source_active: false });
    expect(practice).toEqual(expect.arrayContaining(['Client & task choices', 'Tax time history']));
    const demo = timeLabels({ id: 7, demo: true, timekeeping_used: true, aire_source_active: false });
    expect(demo).toEqual(expect.arrayContaining(['Client & task choices', 'Tax time history']));
  });

  it('keeps pay stub requests and workforce history demo-only for a real client with the phone clock on', () => {
    const labels = timeLabels({ id: 9, demo: false, timekeeping_used: true, phone_clock_on: true, aire_source_active: false });
    expect(labels).not.toContain('Pay stub requests');
    expect(labels).not.toContain('Workforce history');
  });

  it('offers Leave requests and Pay stub requests to a real client once cutoff notices are on, never to a client user', () => {
    const optedIn = {
      id: 9, demo: false, active: true, timekeeping_used: true, phone_clock_on: true, cutoff_controls_on: true, aire_source_active: false,
    };
    const labels = timeLabels(optedIn);
    expect(labels).toEqual(expect.arrayContaining(['Leave requests', 'Pay stub requests']));
    // Workforce history follows the server's own hint, absent here.
    expect(labels).not.toContain('Workforce history');
    // The cutoff switch without the phone clock open right now shows neither.
    const clockOff = timeLabels({ ...optedIn, phone_clock_on: false });
    expect(clockOff).not.toContain('Leave requests');
    expect(clockOff).not.toContain('Pay stub requests');
    // An inactive real client keeps them hidden even with the switches open, as does a missing status hint.
    const inactive = timeLabels({ ...optedIn, active: false });
    expect(inactive).not.toContain('Leave requests');
    expect(inactive).not.toContain('Pay stub requests');
    const noStatus = timeLabels({ ...optedIn, active: undefined });
    expect(noStatus).not.toContain('Leave requests');
    expect(getVisibleNavigationGroups({ ...staffContext(optedIn), isClient: true }).flatMap(({ entries }) => entries.map((entry) => entry.id)))
      .not.toContain('timekeeping-leave');
  });

  it("offers Today & Who's Working to an active real client with only the phone clock on", () => {
    const real = { id: 9, demo: false, active: true, timekeeping_used: true, phone_clock_on: true, cutoff_controls_on: false, aire_source_active: false };
    const label = "Today & Who's Working";
    expect(timeLabels(real)).toContain(label);
    expect(timeLabels(real)).not.toContain('Leave requests');
    expect(timeLabels({ ...real, phone_clock_on: false })).not.toContain(label);
    expect(timeLabels({ ...real, active: false })).not.toContain(label);
  });

  it('leaves the section as it was when the server sends no hint', () => {
    expect(timeLabels({ id: 7, demo: true })).toEqual(expect.arrayContaining(['Review shifts', 'Time-clock kiosks', 'Review time history']));
  });
});

describe('Client portal Time navigation', () => {
  const company = { id: 7, manage_client_timekeeping: true };
  const manager = {
    ...staffContext(company),
    isAdmin: false,
    isClient: true,
    user: { role: 'client', client_access_level: 'manager' as const },
    hasCapability: () => false,
    canManageClientConfiguration: false,
    canManageClientAdministration: false,
  };

  it('links to all eight company pages and never to practice or reviewer tools, including in search', () => {
    const groups = getVisibleNavigationGroups(manager, { includeSearchOnly: true });
    const time = groups.find(({ group }) => group.id === 'time');
    expect(time?.label).toBe('Time');
    expect(Object.fromEntries(time!.entries.map((entry) => [entry.label, entry.href(manager)]))).toEqual({
      'Review shifts': '/companies/7/timekeeping-review',
      'Time-clock kiosks': '/companies/7/timekeeping-kiosks',
      'Location rules': '/companies/7/timekeeping-location-rules',
      'Schedule': '/companies/7/timekeeping-schedule',
      "Who's working": '/companies/7/timekeeping-team',
      'Hours report': '/companies/7/timekeeping-review?tab=report',
      'Assignments': '/companies/7/timekeeping-assignments',
      'Activity history': '/companies/7/timekeeping-activity-history',
    });
    expect(groups.flatMap(({ entries }) => entries.map((entry) => entry.href(manager))).join(' '))
      .not.toMatch(/timekeeping-(practice-choices|work-details|staff-time-history|roles-access|hours-report)/);
  });

  it('fails closed for viewers, stale company selections and missing or revoked capability', () => {
    for (const ctx of [
      { ...manager, user: { role: 'client', client_access_level: 'viewer' as const } },
      { ...manager, activeCompanyId: 8 },
      { ...manager, activeCompany: { id: 7 } },
      { ...manager, activeCompany: { id: 7, manage_client_timekeeping: false } },
    ]) {
      expect(getVisibleNavigationGroups(ctx).some(({ group }) => group.id === 'time')).toBe(false);
    }
  });
});
