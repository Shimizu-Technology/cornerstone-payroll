// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import type { AdminKioskDevice, AdminKioskWorkerRow } from '@/services/timekeeping-kiosks';
import {
  apiErrorCode,
  apiErrorNumber,
  devicePause,
  MAX_PAIRING_DAYS,
  formatPin,
  pairingDurationDays,
  pairingDurationLabel,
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

  it('defaults pairingDurationDays to 90 and maps labels for 30, 90, 180, and 365', () => {
    expect(MAX_PAIRING_DAYS).toBe(365);
    expect(pairingDurationDays({ settings: undefined })).toBe(90);
    expect(pairingDurationDays({ settings: { identification_mode: 'pin_only', break_types: [] } })).toBe(90);
    expect(pairingDurationDays({ settings: { identification_mode: 'pin_only', break_types: [], pairing_duration_days: 30 } })).toBe(30);
    expect(pairingDurationDays({ settings: { identification_mode: 'pin_only', break_types: [], pairing_duration_days: 180 } })).toBe(180);
    expect(pairingDurationDays({ settings: { identification_mode: 'pin_only', break_types: [], pairing_duration_days: 365 } })).toBe(365);
    expect(pairingDurationLabel(30)).toBe('30-day');
    expect(pairingDurationLabel(90)).toBe('90-day');
    expect(pairingDurationLabel(180)).toBe('6-month');
    expect(pairingDurationLabel(365)).toBe('1-year');
  });

  it('allows one-click renew up to the 1-year token-rotation ceiling and blocks at 1 year or expiry', () => {
    expect(renewBlockedReason(device, now)).toBeNull();
    // Past 90 days is still renewable while below the 365-day ceiling.
    expect(renewBlockedReason({ ...device, paired_at: at(-91 * DAY), expires_at: at(5 * DAY) }, now)).toBeNull();
    // At the 365-day ceiling (including 365-day setups once paired), Renew is blocked.
    expect(renewBlockedReason({ ...device, paired_at: at(-10 * DAY), expires_at: at(355 * DAY), renewable: false }, now))
      .toMatch(/Set up again by .* with a new code \(1-year limit\)\./);
    expect(renewBlockedReason({ ...device, paired_at: at(-366 * DAY), expires_at: at(5 * DAY) }, now))
      .toMatch(/reached its 1-year limit/);
    expect(renewBlockedReason({ ...device, expired: true }, now)).toMatch(/already ended/);
  });

  it('maps renew refusals to plain words and falls back to the server text', () => {
    const refuse = (reason: string) => renewRefusalText(new ApiError('Server says no.', 422, undefined, { code: 'renew_not_allowed', reason }));
    // The reason codes B4a sends.
    expect(refuse('site_archived')).toMatch(/site is archived/);
    expect(refuse('pairing_age_limit')).toMatch(/reached its 1-year limit/);
    expect(refuse('re_pair_required')).toMatch(/pair the tablet again/);
    expect(refuse('revoked')).toMatch(/was revoked/);
    expect(refuse('pending')).toMatch(/hasn’t been paired yet/);
    expect(refuse('expired')).toMatch(/Setup already ended/);
    // Codes B4a never sends fall back to the server's words.
    expect(refuse('max_age')).toBe('Server says no.');
    expect(refuse('archived_site')).toBe('Server says no.');
    expect(renewRefusalText(new ApiError('Server says no.', 422, undefined, { code: 'renew_not_allowed', reason: 'other' })))
      .toBe('Server says no.');
  });

  it('honors renew_limit_at from the server over the 1-year fallback', () => {
    const paired = { ...device, paired_at: at(-80 * DAY), expires_at: at(5 * DAY) };
    expect(renewBlockedReason(paired, now)).toBeNull();
    expect(renewBlockedReason({ ...paired, renew_limit_at: at(5 * DAY) }, now)).toMatch(/Set up again by .* \(1-year limit\)/);
    expect(renewBlockedReason({ ...paired, renew_limit_at: at(-DAY) }, now)).toMatch(/reached its 1-year limit/);
  });

  it('shows a manager-only device pause ahead of a timed company pause', () => {
    const timedCompany = { state: 'paused' as const, scope: 'company' as const, paused_until: at(60_000), retry_after_seconds: 60, requires_manager: false };
    const managerDevice = { ...device, lock: { state: 'paused' as const, scope: 'device' as const, paused_until: null, retry_after_seconds: 3600, requires_manager: true } };
    expect(devicePause(managerDevice, timedCompany, now)?.scope).toBe('device');
    const timedDevice = { ...device, lock: { ...managerDevice.lock, requires_manager: false, paused_until: at(30_000) } };
    expect(devicePause(timedDevice, timedCompany, now)?.scope).toBe('company');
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
