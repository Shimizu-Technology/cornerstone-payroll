// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import type { StaffAuthEntitlements } from '@/services/platform-entitlements';
import { buildNavigationContext, getVisibleNavigationEntries, resolveNavigationEntry, type BuildNavigationContextInput } from './navigation';

// The Website module ships dark: its links appear only once the plan includes it.

function entries(input: Partial<BuildNavigationContextInput>) {
  return getVisibleNavigationEntries(buildNavigationContext({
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
  }), { includeSearchOnly: true });
}
const ids = (input: Partial<BuildNavigationContextInput>) => entries(input).map((entry) => entry.id);

describe('Website navigation', () => {
  it('limits an editor to Website even with permissive navigation callbacks', () => {
    expect(ids({ user: { role: 'website_editor' } })).toEqual(['company-website']);
  });

  it('shows Firm website only to organization and platform admins whose selected organization’s plan includes org.website', () => {
    const summary = (organizationId: number, modules: string[]) => ({ organization_id: organizationId, organization_modules: modules }) as unknown as StaffAuthEntitlements;
    const withWebsite = summary(1, ['org.firm_ops', 'org.website']);
    expect(ids({ user: { role: 'org_admin' }, staffEntitlements: withWebsite })).toContain('firm-website');
    expect(ids({ user: { role: 'super_admin' }, staffEntitlements: withWebsite })).toContain('firm-website');
    expect(ids({ user: { role: 'org_admin' }, staffEntitlements: summary(1, ['org.firm_ops']) })).not.toContain('firm-website');
    expect(ids({ user: { role: 'admin' }, staffEntitlements: withWebsite })).not.toContain('firm-website');
    expect(ids({ user: { role: 'client' }, staffEntitlements: withWebsite })).not.toContain('firm-website');
    // The signed-in user's own organization list is never read.
    expect(ids({ user: { role: 'org_admin', organization_modules: ['org.website'] }, staffEntitlements: null })).not.toContain('firm-website');
  });

  it('follows a platform admin switching organizations, and hides the link while the summary describes another one', () => {
    const summary = (organizationId: number, modules: string[]) => ({ organization_id: organizationId, organization_modules: modules }) as unknown as StaffAuthEntitlements;
    const admin = { role: 'super_admin', organization_id: 1, organization_modules: ['org.website'] };
    expect(ids({ user: admin, activeOrganizationId: 2, activeCompany: { id: 9, active: true, organization_id: 2 }, staffEntitlements: summary(2, ['org.website']) })).toContain('firm-website');
    expect(ids({ user: admin, activeOrganizationId: 2, activeCompany: { id: 9, active: true, organization_id: 2 }, staffEntitlements: summary(2, []) })).not.toContain('firm-website');
    // Switched to organization 2 while the summary still describes organization 1.
    expect(ids({ user: admin, activeOrganizationId: 2, activeCompany: { id: 9, active: true, organization_id: 2 }, staffEntitlements: summary(1, ['org.website']) })).not.toContain('firm-website');
  });

  it('shows a company’s Website only when company.website is known to be in that company’s plan', () => {
    const entitled = (moduleKey: string, companyId: number | null | undefined) => moduleKey === 'company.website' && companyId === 7;
    const link = entries({ user: { role: 'admin' }, entitlesCompanyModule: entitled }).find((entry) => entry.id === 'company-website');
    expect(link?.href(buildNavigationContext({
      hasCapability: () => true, canManageClientConfiguration: true, canManageClientAdministration: true, staffEntitlements: null,
      permitsCompanyModule: () => true, permitsOrganizationModule: () => true, w2cCorrectionsAvailable: false, activeCompanyId: 7,
    }))).toBe('/companies/7/website');
    expect(ids({ user: { role: 'client' }, entitlesCompanyModule: entitled })).toContain('company-website');
    // Roles the company Website API refuses never see it.
    expect(ids({ user: { role: 'manager' }, entitlesCompanyModule: entitled })).not.toContain('company-website');
    expect(ids({ user: { role: 'accountant' }, entitlesCompanyModule: entitled })).not.toContain('company-website');
    // Unknown (still loading) or not in the plan: hidden.
    expect(ids({ user: { role: 'admin' }, entitlesCompanyModule: () => undefined })).not.toContain('company-website');
    expect(ids({ user: { role: 'admin' }, entitlesCompanyModule: () => false })).not.toContain('company-website');
    expect(ids({ user: { role: 'admin' } })).not.toContain('company-website');
    expect(ids({ user: { role: 'admin' }, entitlesCompanyModule: entitled, activeCompany: null, activeCompanyId: null })).not.toContain('company-website');
  });

  it('names both pages in the phone header, on every tab', () => {
    expect(resolveNavigationEntry('/settings/website', '?tab=leads')?.id).toBe('firm-website');
    expect(resolveNavigationEntry('/companies/7/website', '?tab=domains')?.id).toBe('company-website');
  });
});
