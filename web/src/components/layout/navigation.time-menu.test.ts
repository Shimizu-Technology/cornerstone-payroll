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

  it('leaves the section as it was when the server sends no hint', () => {
    expect(timeLabels({ id: 7, demo: true })).toEqual(expect.arrayContaining(['Review shifts', 'Time-clock kiosks', 'Review time history']));
  });
});
