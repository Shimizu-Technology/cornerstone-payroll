// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import api from './api';
import { entitlementFailure, entitlementView, isStaffEntitlements, platformEntitlementsApi } from './platform-entitlements';

describe('entitlementFailure', () => {
  it('maps each refusal to what the screen does next', () => {
    expect(entitlementFailure(409, { code: 'downgrade_confirmation_stale', conflicts: { company_switches: [] } }).kind).toBe('confirmation_stale');
    expect(entitlementFailure(409, { code: 'entitlement_conflicts', conflicts: {} }).kind).toBe('confirmation_required');
    expect(entitlementFailure(409, { code: 'entitlement_lock_conflict' }).kind).toBe('lock_conflict');
    expect(entitlementFailure(403, { clerk_error: { reason: 'reverification-error' } })).toMatchObject({ kind: 'step_up', code: 'step_up_required' });
    expect(entitlementFailure(403, { code: 'mfa_enrollment_required', error: 'Set up two-step sign-in first.' }))
      .toEqual({ kind: 'step_up', code: 'mfa_enrollment_required', message: 'Set up two-step sign-in first.' });
    expect(entitlementFailure(403, { code: 'view_as_forbidden', error: 'Exit Sign in as first.' }).kind).toBe('forbidden');
    expect(entitlementFailure(422, { code: 'invalid_effective_date', error: 'Guam today only.' }).message).toBe('Guam today only.');
    expect(entitlementFailure(500, null).kind).toBe('unconfirmed');
    expect(entitlementFailure(502, { error: 'Bad gateway' }).kind).toBe('unconfirmed');
  });

  it('says nothing was saved, and how to recover, for refusals that come before the write', () => {
    expect(entitlementFailure(503, { code: 'write_maintenance', error: 'Payroll is updating.' }))
      .toEqual({ kind: 'retry_later', code: 'write_maintenance', message: 'Payroll is updating. Nothing was saved. Try again in a few minutes.' });
    expect(entitlementFailure(503, { error: 'Service unavailable' }).kind).toBe('unconfirmed');
    expect(entitlementFailure(401, { error: 'Not authenticated' }).message).toBe('Your sign-in has ended, so nothing was saved. Sign in again, then save the change.');
    expect(entitlementFailure(429, null).message).toBe('Too many tries in a short time, so nothing was saved. Wait a minute, then try again.');
  });

  it('turns a lower client limit into plain English, never the API flag name', () => {
    const failure = entitlementFailure(409, {
      code: 'client_limit_below_current', error: 'Pass confirm_limit_below_current: true to confirm', conflicts: { limit_conflicts: [] },
    });
    expect(failure.kind).toBe('limit_confirmation_required');
    expect(failure.message).not.toMatch(/confirm_limit_below_current|Pass /);
    expect(failure.message).toMatch(/lower than the number of live payroll clients/);
  });
});

describe('entitlement helpers', () => {
  it('strips the write report from a saved record', () => {
    const cascade = {
      revoked_organization_switch_ids: [], revoked_company_switch_ids: [41], revoked_employee_app_activation_ids: [51],
      updated_profile_ids: [61], cleared_tax_staff_shared_login_flag: false,
    };
    expect(entitlementView({ company_id: 7, conflicts: {} as never, cascade })).toEqual({ company_id: 7 });
  });

  it('recognizes only staff summaries as carrying commercial terms', () => {
    expect(isStaffEntitlements({ organization_modules: [] })).toBe(false);
    expect(isStaffEntitlements({ company_modules: [], enforcement_mode: 'enforced' })).toBe(false);
    expect(isStaffEntitlements(null)).toBe(false);
  });
});

describe('organization entitlement requests', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    api.setActiveCompanyId(null);
  });

  // Rails' contained-company safety checks read the selected client from X-Company-Id.
  it('keep the selected client header on the dry run and the step-up write', async () => {
    const fetchMock = vi.fn(async () => Response.json({}));
    vi.stubGlobal('fetch', fetchMock);
    api.setActiveCompanyId(9);
    window.localStorage.setItem('activeCompanyId', '9');

    await platformEntitlementsApi.previewOrganization(3, { enforcement_mode: 'enforced' });
    await platformEntitlementsApi.sendOrganizationWithToken('token', 3, { enforcement_mode: 'enforced', reason: 'Enforce' });

    const headers = fetchMock.mock.calls.map((call) => new Headers((call as unknown as [string, RequestInit])[1].headers));
    expect(headers).toHaveLength(2);
    for (const header of headers) expect(header.get('X-Company-Id')).toBe('9');
    expect(headers[1].get('X-Organization-Id')).toBe('3');
    expect(JSON.parse(String((fetchMock.mock.calls[0] as unknown as [string, RequestInit])[1].body))).toMatchObject({ dry_run: true });
    window.localStorage.removeItem('activeCompanyId');
  });
});
