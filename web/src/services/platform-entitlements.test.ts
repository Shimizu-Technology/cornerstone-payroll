// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { entitlementFailure, entitlementView, isStaffEntitlements } from './platform-entitlements';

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
  });
});

describe('entitlement helpers', () => {
  it('strips the write report from a saved record', () => {
    expect(entitlementView({ company_id: 7, conflicts: {} as never, cascade: { company_switches: 1 } })).toEqual({ company_id: 7 });
  });

  it('recognizes only staff summaries as carrying commercial terms', () => {
    expect(isStaffEntitlements({ organization_modules: [] })).toBe(false);
    expect(isStaffEntitlements({ company_modules: [], enforcement_mode: 'enforced' })).toBe(false);
    expect(isStaffEntitlements(null)).toBe(false);
  });
});
