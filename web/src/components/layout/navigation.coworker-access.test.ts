// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { buildNavigationContext, getVisibleNavigationEntries, type NavigationCompany } from './navigation';

const IDS = ['people-give-coworker-access', 'settings-give-coworker-access'];

function coworkerEntries(company: NavigationCompany, clientAccessLevel: 'manager' | 'viewer' = 'manager',
  { supportSession = false, portals = true }: { supportSession?: boolean; portals?: boolean } = {}): string[] {
  const ctx = buildNavigationContext({
    user: { role: 'client', client_access_level: clientAccessLevel },
    hasCapability: () => false,
    canManageClientConfiguration: false,
    canManageClientAdministration: false,
    staffEntitlements: null,
    permitsCompanyModule: (moduleKey) => portals || moduleKey !== 'company.portals_and_hr',
    permitsOrganizationModule: () => true,
    w2cCorrectionsAvailable: false,
    activeCompany: company,
    activeOrganizationId: 1,
    supportSession,
  });
  return getVisibleNavigationEntries(ctx, { includeSearchOnly: true }).map((entry) => entry.id).filter((id) => IDS.includes(id));
}

describe('Give a coworker access in the menus', () => {
  it('shows both entries to a client manager on a site that can send messages', () => {
    expect(coworkerEntries({ id: 7, active: true })).toEqual(IDS);
  });

  it.each([
    ['a view-only login', { id: 7, active: true }, 'viewer'],
    ['a view-only company payload', { id: 7, active: true, client_view_only: true }, 'manager'],
    ['a practice copy', { id: 7, active: true, practice_portal: true }, 'manager'],
    ['a read-only workspace', { id: 7, active: true, test_workspace_read_only: true }, 'manager'],
    ['a closed client', { id: 7, active: false }, 'manager'],
  ] as const)('hides both entries for %s, where the message would be refused', (_label, company, level) => {
    expect(coworkerEntries(company, level)).toEqual([]);
  });

  it('hides both entries, in the menu and in Find, when the plan has no client portal messages', () => {
    expect(coworkerEntries({ id: 7, active: true }, 'manager', { portals: false })).toEqual([]);
  });

  it('hides both entries in a Sign in as or View As session', () => {
    expect(coworkerEntries({ id: 7, active: true }, 'manager', { supportSession: true })).toEqual([]);
  });
});
