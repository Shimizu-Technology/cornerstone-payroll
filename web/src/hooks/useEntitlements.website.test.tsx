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
    expect(result.current.entitlesCompanyModule('company.website', 8)).toBe(false);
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
    expect(result.current.entitlesCompanyModule('company.website', 8)).toBe(false);
    auth.value = { entitlements: null };
    expect(renderHook(() => useEntitlements()).result.current.entitlesCompanyModule('company.website', 7)).toBe(false);
  });
});
