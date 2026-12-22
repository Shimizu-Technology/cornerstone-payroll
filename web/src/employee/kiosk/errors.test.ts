/** @vitest-environment node */
import { describe, expect, it } from 'vitest';
import { KioskApiError, KioskNetworkError } from '../kiosk-api';
import { classifyKioskError, KNOWN_ERROR_CODES, mapErrorCode, mapRetryable, setupErrorFrom, signInFailureFrom } from './errors';
import { STRINGS } from './strings.en';

const RAW = 'RAW SERVER TEXT that must never show';
const SILENT = new Set(['deliveryStops', 'dropNotice', 'checkView', 'reportLater']);

describe('errors.ts', () => {
  it.each(KNOWN_ERROR_CODES)('maps %s to a string key or a silent next step', (code) => {
    const mapping = mapErrorCode(code, { kind: 'clock_out', mode: 'pin_only' });
    if (mapping.titleKey === null) {
      expect(SILENT.has(mapping.next)).toBe(true);
    } else {
      expect(mapping.titleKey in STRINGS).toBe(true);
      if (mapping.bodyKey) expect(mapping.bodyKey in STRINGS).toBe(true);
    }
    expect(JSON.stringify(mapping)).not.toContain(RAW);
  });

  it('follows the spec table for the main codes', () => {
    expect(mapErrorCode('invalid_credentials', { mode: 'pin_only' })).toMatchObject({ titleKey: 'error.wrongPin.t', next: 'idle' });
    expect(mapErrorCode('invalid_credentials', { mode: 'pin_only', wrongInRow: 3 }).extraKey).toBe('error.nextWaits');
    expect(mapErrorCode('invalid_credentials_format', { mode: 'worker_code_and_pin' }).titleKey).toBe('error.wrongCodePin.t');
    expect(mapErrorCode('pin_retry_delay')).toMatchObject({ titleKey: 'lock.waitTitle', next: 'idleWait' });
    expect(mapErrorCode('kiosk_paused')).toMatchObject({ bodyKey: 'stop.paused.reason', stop: 'paused' });
    expect(mapErrorCode('kiosk_paused', { requiresManager: true }).bodyKey).toBe('stop.pausedHold.reason');
    expect(mapErrorCode('pin_attempts_limited').titleKey).toBe('lock.codeTitle');
    expect(mapErrorCode('identification_mode_changed').next).toBe('idleNewMode');
    expect(mapErrorCode('kiosk_session_expired', { view: 'actions' }).titleKey).toBe('exit.privacy.t');
    expect(mapErrorCode('kiosk_session_unauthorized', { view: 'mealQuestion' }).titleKey).toBe('exit.breakNotEnded.t');
    expect(mapErrorCode('kiosk_session_expired', { delivery: true }).next).toBe('deliveryStops');
    expect(mapErrorCode('session_extension_limit').titleKey).toBe('stillHere.limitTitle');
    expect(mapErrorCode('assignment_changed')).toMatchObject({ titleKey: 'notSaved.clock_in', bodyKey: 'notice.workListChanged.b' });
    expect(mapErrorCode('shift_on_break', { kind: 'clock_out' })).toMatchObject({ titleKey: 'notSaved.clock_out', bodyKey: 'notice.statusChanged.b' });
    expect(mapErrorCode('overlapping_break', { kind: 'break_start' }).bodyKey).toBe('notice.generic.b');
    expect(mapErrorCode('clock_action_key_reused').logged).toBe(true);
    expect(mapErrorCode('meal_relief_required')).toMatchObject({ titleKey: 'meal.over30', next: 'mealQuestion' });
    expect(mapErrorCode('worker_ineligible')).toMatchObject({ titleKey: 'error.noAccess.t', next: 'idleNoAccess' });
    expect(mapErrorCode('period_ownership_fence_blocked', { kind: 'clock_in' })).toMatchObject({ titleKey: 'notSaved.clock_in', bodyKey: 'notice.generic.b', next: 'sameScreen' });
    expect(mapErrorCode('kiosk_device_unauthorized')).toMatchObject({ stop: 'revoked', removeToken: true });
    expect(mapErrorCode('kiosk_device_expired')).toMatchObject({ stop: 'expired', removeToken: true });
    expect(mapErrorCode('module_switched_off')).toMatchObject({ stop: 'switchedOff', removeToken: true });
    expect(mapErrorCode('site_archived')).toMatchObject({ stop: 'siteClosed', removeToken: false, next: 'stopTokenKept' });
  });

  it.each([
    ['clock_in_too_early', 'notice.tooEarly.b'],
    ['scheduled_shift_ended', 'notice.shiftEnded.b'],
    ['schedule_required', 'notice.scheduleRequired.b'],
  ] as const)('explains the scheduled clocking refusal %s without the server text', (code, bodyKey) => {
    expect(mapErrorCode(code, { kind: 'clock_in' })).toEqual({ titleKey: 'notSaved.clock_in', bodyKey, next: 'worker' });
    expect(STRINGS[bodyKey]).not.toBe(STRINGS['notice.generic.b']);
  });

  it('gives an unknown code the generic copy, never the server text', () => {
    const mapping = mapErrorCode('something_new_from_the_server', { kind: 'break_end' });
    expect(mapping).toEqual({ titleKey: 'notSaved.break_end', bodyKey: 'notice.generic.b', next: 'sameScreen' });
  });

  it('sends network errors, timeouts, 5xx and throttled 429s down the retry path', () => {
    expect(classifyKioskError(new TypeError('Network request failed'))).toEqual({ type: 'retryable' });
    expect(classifyKioskError(new KioskNetworkError('aborted', true))).toEqual({ type: 'retryable' });
    expect(classifyKioskError(new KioskApiError(RAW, 503, 'service_unavailable'))).toEqual({ type: 'retryable' });
    expect(classifyKioskError(new KioskApiError(RAW, 429, 'rate_limited'))).toEqual({ type: 'retryable' });
    expect(classifyKioskError(new KioskApiError(RAW, 429, 'pin_retry_delay', 10))).toMatchObject({ type: 'api', code: 'pin_retry_delay' });
    expect(mapRetryable({ at: 'signIn' }).titleKey).toBe('error.signInOffline.t');
    expect(mapRetryable({ at: 'action', kind: 'clock_out' }).titleKey).toBe('unconf.clock_out');
    expect(mapRetryable({ at: 'status' }).stop).toBe('offline');
  });

  it('turns sign-in errors into idle outcomes using details, never the message', () => {
    expect(signInFailureFrom(new KioskApiError(RAW, 401, 'invalid_credentials'))).toEqual({ kind: 'wrong' });
    // A PIN that is also an unmoved AIRE worker's: neither worker gets in, and the tablet says to ask a manager.
    expect(signInFailureFrom(new KioskApiError(RAW, 403, 'shared_pin_needs_manager'))).toEqual({ kind: 'noAccess' });
    expect(mapErrorCode('shared_pin_needs_manager')).toMatchObject({ titleKey: 'error.noAccess.t', bodyKey: 'error.noAccess.b' });
    expect(signInFailureFrom(new KioskApiError(RAW, 429, 'pin_retry_delay', 10))).toEqual({ kind: 'wait', seconds: 10 });
    expect(signInFailureFrom(new KioskApiError(RAW, 429, 'kiosk_paused', 2140, {
      paused_until: '2026-12-07T13:05:00+10:00', requires_manager: false, scope: 'device',
    }))).toEqual({ kind: 'paused', until: '2026-12-07T13:05:00+10:00', requiresManager: false, managerLock: false });
    expect(signInFailureFrom(new KioskApiError(RAW, 429, 'kiosk_paused', undefined, { paused_until: null, requires_manager: true })))
      .toEqual({ kind: 'paused', until: null, requiresManager: true, managerLock: false });
    // A manager's Lock all (AP-2) is told apart by its trigger, never by the message.
    expect(signInFailureFrom(new KioskApiError(RAW, 429, 'kiosk_paused', undefined, {
      paused_until: null, requires_manager: true, scope: 'company', trigger: 'manager_lock',
    }))).toEqual({ kind: 'paused', until: null, requiresManager: true, managerLock: true });
    expect(signInFailureFrom(new KioskApiError(RAW, 429, 'pin_attempts_limited', 900, { locked_until: '2026-12-07T07:20:00+10:00' })))
      .toEqual({ kind: 'codeLocked', until: '2026-12-07T07:20:00+10:00', retryAfterSeconds: 900 });
    expect(signInFailureFrom(new KioskApiError(RAW, 422, 'identification_mode_changed', undefined, {
      identification: { mode: 'pin_only', pin_length: 6 },
    }))).toEqual({ kind: 'modeChanged', identification: { mode: 'pin_only', pin_length: 6 } });
    expect(signInFailureFrom(new KioskApiError(RAW, 403, 'site_access_denied'))).toEqual({ kind: 'noAccess' });
    expect(signInFailureFrom(new KioskApiError(RAW, 401, 'kiosk_device_expired'))).toEqual({ kind: 'stop', reason: 'expired' });
    expect(signInFailureFrom(new TypeError('offline'))).toEqual({ kind: 'offline' });
    expect(signInFailureFrom(new KioskApiError(RAW, 422, 'brand_new_code'))).toEqual({ kind: 'again' });
  });

  it('maps a failed pairing to its setup banner (4.17)', () => {
    expect(setupErrorFrom(new KioskApiError(RAW, 401, 'pairing_code_expired'))).toBe('codeExpired');
    expect(setupErrorFrom(new KioskApiError(RAW, 401, 'invalid_pairing_code'))).toBe('codeInvalid');
    expect(setupErrorFrom(new KioskApiError(RAW, 403, 'site_archived'))).toBe('siteClosed');
    expect(setupErrorFrom(new KioskApiError(RAW, 403, 'module_switched_off'))).toBe('switchedOff');
    expect(setupErrorFrom(new KioskApiError(RAW, 422, 'brand_new_code'))).toBe('codeInvalid');
    expect(setupErrorFrom(new KioskApiError(RAW, 503, 'service_unavailable'))).toBe('offline');
    expect(setupErrorFrom(new KioskNetworkError(RAW, true))).toBe('offline');
  });
});
