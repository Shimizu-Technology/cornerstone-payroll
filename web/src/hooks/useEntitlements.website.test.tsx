// @vitest-environment jsdom
import { renderHook } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { useEntitlements } from './useEntitlements';

const auth = vi.hoisted(() => ({ value: {} as Record<string, unknown> }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth.value }));
vi.mock('@/support/grant', () => ({ supportToken: null }));

const staff = (companyId: number, modules: string[]) => ({
  organization_id: 1, organization_modules: [], organization_enforcement_mode: 'advisory', organization_legacy: true,
  company_id: companyId, company_plan: 'base', company_addons: [], company_modules: modules, company_legacy: false,
  payer_type: 'client', enforcement_mode: 'advisory', limits_summary: {},
});

describe('useEntitlements().entitlesCompanyModule', () => {
  beforeEach(() => { auth.value = {}; });

  it('is undefined while the summary loads, so a dark page waits instead of guessing', () => {
    auth.value = { entitlements: undefined };
    expect(renderHook(() => useEntitlements()).result.current.entitlesCompanyModule('company.website', 7)).toBeUndefined();
    auth.value = { entitlements: staff(7, ['company.website']), entitlementsRefreshing: true };
    expect(renderHook(() => useEntitlements()).result.current.entitlesCompanyModule('company.website', 7)).toBeUndefined();
  });

  it('is true only for the company the staff summary describes, even on an advisory plan', () => {
    auth.value = { entitlements: staff(7, ['core.payroll', 'company.website']) };
    const { result } = renderHook(() => useEntitlements());
    expect(result.current.entitlesCompanyModule('company.website', 7)).toBe(true);
    expect(result.current.entitlesCompanyModule('company.website', 8)).toBeUndefined();
    expect(result.current.entitlesCompanyModule('company.certified_payroll', 7)).toBe(false);
    // The permissive check still permits on an advisory plan; the strict one does not.
    auth.value = { entitlements: staff(7, ['core.payroll']) };
    const advisory = renderHook(() => useEntitlements()).result.current;
    expect(advisory.permitsCompanyModule('company.website', 7)).toBe(true);
    expect(advisory.entitlesCompanyModule('company.website', 7)).toBe(false);
  });

  it('reads a client login’s module list for its own selected company only', () => {
    auth.value = { entitlements: { company_modules: ['company.website'], enforcement_mode: 'enforced' }, entitlementsCompanyId: 7 };
    const { result } = renderHook(() => useEntitlements());
    expect(result.current.entitlesCompanyModule('company.website', 7)).toBe(true);
    // Another company: its summary hasn't arrived yet, so wait rather than flash "not in plan".
    expect(result.current.entitlesCompanyModule('company.website', 8)).toBeUndefined();
    auth.value = { entitlements: null };
    expect(renderHook(() => useEntitlements()).result.current.entitlesCompanyModule('company.website', 7)).toBe(false);
  });

  it('fails closed when the summary names no company, so a multi-company client never borrows one', () => {
    for (const entitlementsCompanyId of [null, undefined]) {
      auth.value = { entitlements: { company_modules: ['company.website'], enforcement_mode: 'enforced' }, entitlementsCompanyId };
      expect(renderHook(() => useEntitlements()).result.current.entitlesCompanyModule('company.website', 7)).toBe(false);
    }
    auth.value = { entitlements: { ...staff(7, ['company.website']), company_id: null } };
    expect(renderHook(() => useEntitlements()).result.current.entitlesCompanyModule('company.website', 7)).toBe(false);
  });

  it('entitles an organization module only for the organization the staff summary describes', () => {
    auth.value = { entitlements: { ...staff(7, []), organization_modules: ['org.firm_ops', 'org.website'] } };
    const { result } = renderHook(() => useEntitlements());
    expect(result.current.entitlesOrganizationModule('org.website', 1)).toBe(true);
    expect(result.current.entitlesOrganizationModule('org.website', 2)).toBe(false);
    expect(result.current.entitlesOrganizationModule('org.tax_practice', 1)).toBe(false);
    // Advisory permits; it doesn't entitle.
    auth.value = { entitlements: { ...staff(7, []), organization_modules: [] } };
    const advisory = renderHook(() => useEntitlements()).result.current;
    expect(advisory.permitsOrganizationModule('org.website', 1)).toBe(true);
    expect(advisory.entitlesOrganizationModule('org.website', 1)).toBe(false);
    auth.value = { entitlements: undefined };
    expect(renderHook(() => useEntitlements()).result.current.entitlesOrganizationModule('org.website', 1)).toBeUndefined();
    auth.value = { entitlements: { organization_modules: ['org.website'] } };
    expect(renderHook(() => useEntitlements()).result.current.entitlesOrganizationModule('org.website', 1)).toBe(false);
  });
});
