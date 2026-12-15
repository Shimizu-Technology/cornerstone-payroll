// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import {
  buildNavigationContext,
  getVisibleNavigationEntries,
  type BuildNavigationContextInput,
  type NavigationCompany,
} from './navigation';

const EMPLOYEE_APP_IDS = ['employee-app-rollout', 'employee-app-status', 'employee-app-settings'] as const;

function visibleEmployeeAppIds(input: Partial<BuildNavigationContextInput>): string[] {
  const ctx = buildNavigationContext({
    hasCapability: () => true,
    canManageClientConfiguration: true,
    canManageClientAdministration: true,
    staffEntitlements: null,
    permitsCompanyModule: () => true,
    permitsOrganizationModule: () => true,
    w2cCorrectionsAvailable: false,
    activeCompany: { id: 7, active: true, organization_id: 1 },
    activeOrganizationId: 1,
    ...input,
  });
  return getVisibleNavigationEntries(ctx, { includeSearchOnly: true })
    .map((entry) => entry.id)
    .filter((id): id is (typeof EMPLOYEE_APP_IDS)[number] =>
      (EMPLOYEE_APP_IDS as readonly string[]).includes(id),
    );
}

describe('Employee app navigation visibility for client vs staff users', () => {
  it.each([
    { label: 'false', company: { id: 7, active: true, employee_portal_enabled: false } },
    { label: 'omitted', company: { id: 7, active: true } },
  ] satisfies Array<{ label: string; company: NavigationCompany }>)(
    'hides all 3 Employee app links from client managers and viewers when employee_portal_enabled is $label',
    ({ company }) => {
      for (const clientAccessLevel of ['manager', 'viewer'] as const) {
        expect(
          visibleEmployeeAppIds({
            user: { role: 'client', client_access_level: clientAccessLevel },
            canManageClientConfiguration: false,
            canManageClientAdministration: false,
            hasCapability: () => false,
            activeCompany: company,
          }),
        ).toEqual([]);
      }
    },
  );

  it('fails closed when activeCompany does not match activeCompanyId for a client user', () => {
    expect(
      visibleEmployeeAppIds({
        user: { role: 'client', client_access_level: 'manager' },
        canManageClientConfiguration: false,
        canManageClientAdministration: false,
        hasCapability: () => false,
        activeCompany: { id: 7, active: true, employee_portal_enabled: true },
        activeCompanyId: 8,
      }),
    ).toEqual([]);
  });

  it('shows all 3 Employee app links to a client manager when employee_portal_enabled is true and Portals & HR is permitted', () => {
    expect(
      visibleEmployeeAppIds({
        user: { role: 'client', client_access_level: 'manager' },
        canManageClientConfiguration: false,
        canManageClientAdministration: false,
        hasCapability: () => false,
        activeCompany: { id: 7, active: true, employee_portal_enabled: true },
      }),
    ).toEqual(['employee-app-rollout', 'employee-app-status', 'employee-app-settings']);
  });

  it('keeps all 3 hidden for a client manager when employee_portal_enabled is true but Portals & HR is not permitted', () => {
    expect(
      visibleEmployeeAppIds({
        user: { role: 'client', client_access_level: 'manager' },
        canManageClientConfiguration: false,
        canManageClientAdministration: false,
        hasCapability: () => false,
        permitsCompanyModule: () => false,
        activeCompany: { id: 7, active: true, employee_portal_enabled: true },
      }),
    ).toEqual([]);
  });

  it('shows rollout and status to a client viewer when employee_portal_enabled is true while keeping branding & help hidden', () => {
    expect(
      visibleEmployeeAppIds({
        user: { role: 'client', client_access_level: 'viewer' },
        canManageClientConfiguration: false,
        canManageClientAdministration: false,
        hasCapability: () => false,
        activeCompany: { id: 7, active: true, employee_portal_enabled: true },
      }),
    ).toEqual(['employee-app-rollout', 'employee-app-status']);
  });

  it('preserves 100% of staff visibility when employee_portal_enabled is false or omitted', () => {
    for (const company of [
      { id: 7, active: true, employee_portal_enabled: false },
      { id: 7, active: true },
    ]) {
      expect(
        visibleEmployeeAppIds({
          user: { role: 'org_admin' },
          activeCompany: company,
        }),
      ).toEqual(['employee-app-rollout', 'employee-app-status', 'employee-app-settings']);

      expect(
        visibleEmployeeAppIds({
          user: { role: 'accountant' },
          canManageClientConfiguration: false,
          canManageClientAdministration: false,
          activeCompany: company,
        }),
      ).toEqual(['employee-app-rollout', 'employee-app-status']);
    }
  });
});
