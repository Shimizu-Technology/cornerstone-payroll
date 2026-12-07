// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import type { AdminKioskDevice, AdminKioskWorkerRow } from '@/services/timekeeping-kiosks';
import {
  apiErrorCode,
  apiErrorNumber,
  devicePause,
  formatPin,
  pauseCountText,
  pauseDetail,
  renewBlockedReason,
  renewRefusalText,
  setupEndsInDays,
  suggestWorkerCode,
  unsavedOutcomeText,
} from './kiosk-admin';

const DAY = 24 * 60 * 60 * 1000;
const now = new Date('2026-12-07T00:00:00Z');
const at = (offsetMs: number) => new Date(now.getTime() + offsetMs).toISOString();

const device: AdminKioskDevice = {
  id: '10', name: 'Lobby Tablet', site_id: '5', site_name: 'Tamuning Clinic', status: 'paired',
  expired: false, pairing_expired: false, pairing_expires_at: null, paired_at: at(-10 * DAY), expires_at: at(20 * DAY),
  last_seen_at: null, revoked_at: null, revocation_reason: null, pin_locked_until: null,
  re_pair_required: false, active_session_present: false, lock: { state: 'open' },
};

function workerWithCode(code: string): AdminKioskWorkerRow {
  return {
    employee_id: code, full_name: code, status: 'active', assigned_sites: [],
    credential: { id: code, employee_id: code, worker_code: code, status: 'active', configured_at: at(0), disabled_at: null, locked_until: null },
  };
}

describe('kiosk admin helpers', () => {
  it('reads kiosk error codes and top-level details', () => {
    const err = new ApiError('Blocked', 409, undefined, { code: 'pin_only_blocked', missing_digest_count: 3 });
    expect(apiErrorCode(err)).toBe('pin_only_blocked');
    expect(apiErrorNumber(err, 'missing_digest_count')).toBe(3);
    expect(apiErrorNumber(err, 'duplicate_digest_count')).toBeNull();
    expect(apiErrorCode(new Error('plain'))).toBeNull();
  });

  it('suggests the next free 4-digit code', () => {
    expect(suggestWorkerCode([])).toBe('1001');
    expect(suggestWorkerCode([workerWithCode('W-7'), workerWithCode('1004'), workerWithCode('123456')])).toBe('1005');
    expect(suggestWorkerCode([workerWithCode('9999'), workerWithCode('1001')])).toBe('1002');
  });

  it('formats a 6-digit PIN for the slip', () => {
    expect(formatPin('246810')).toBe('246 810');
    expect(formatPin('1234')).toBe('1234');
  });

  it('shows the setup reminder only from 7 days out', () => {
    expect(setupEndsInDays({ ...device, expires_at: at(7 * DAY) }, now)).toBe(7);
    expect(setupEndsInDays({ ...device, expires_at: at(7 * DAY + 1) }, now)).toBeNull();
    expect(setupEndsInDays({ ...device, expires_at: at(60_000) }, now)).toBe(1);
    expect(setupEndsInDays({ ...device, expires_at: at(-60_000), expired: true }, now)).toBeNull();
    expect(setupEndsInDays({ ...device, expires_at: at(DAY), re_pair_required: true }, now)).toBeNull();
  });

  it('blocks Renew past the 90-day cap', () => {
    expect(renewBlockedReason(device, now)).toBeNull();
    expect(renewBlockedReason({ ...device, paired_at: at(-91 * DAY) }, now)).toMatch(/paired 90 days ago/);
    expect(renewBlockedReason({ ...device, paired_at: at(-80 * DAY), expires_at: at(10 * DAY) }, now)).toMatch(/90-day limit/);
    expect(renewBlockedReason({ ...device, expired: true }, now)).toMatch(/already ended/);
  });

  it('maps renew refusals to plain words and falls back to the server text', () => {
    expect(renewRefusalText(new ApiError('x', 422, undefined, { code: 'renew_not_allowed', reason: 'archived_site' })))
      .toMatch(/site is archived/);
    expect(renewRefusalText(new ApiError('Server says no.', 422, undefined, { code: 'renew_not_allowed', reason: 'other' })))
      .toBe('Server says no.');
  });

  it('finds the pause in force, including on older servers', () => {
    const company = { state: 'paused' as const, scope: 'company' as const, paused_until: null, retry_after_seconds: 3600, requires_manager: true };
    expect(devicePause(device, company, now)?.scope).toBe('company');
    expect(devicePause({ ...device, status: 'revoked' }, company, now)).toBeNull();
    expect(devicePause(device, { state: 'open' }, now)).toBeNull();
    expect(devicePause({ ...device, lock: undefined, pin_locked_until: at(60_000) }, null, now)?.paused_until).toBe(at(60_000));
    expect(devicePause({ ...device, lock: undefined, pin_locked_until: at(-60_000) }, null, now)).toBeNull();
    expect(pauseDetail(company)).toBe('Manager unlock required');
    expect(pauseCountText(1)).toBe('Paused 1 time in the last 24 hours');
    expect(pauseCountText(0)).toBeNull();
  });

  it('describes each Didn’t save outcome in plain words', () => {
    expect(unsavedOutcomeText({ outcome: 'unresolved', outcome_reason: 'sweep' })).toBe('It never reached Payroll');
    expect(unsavedOutcomeText({ outcome: 'dropped', outcome_reason: 'closed_mid_count' })).toBe('The time clock closed during the countdown');
    expect(unsavedOutcomeText({ outcome: 'refused', outcome_reason: 'already_clocked_in' }))
      .toBe('Not saved after the worker left: the worker was already clocked in');
    expect(unsavedOutcomeText({ outcome: 'refused', outcome_reason: 'some_new_code' }))
      .toBe('Not saved after the worker left: some new code');
  });
});
