/** @vitest-environment node */
import { describe, expect, it } from 'vitest';
import type { KioskClockActionResponse, KioskSessionResponse } from '../kiosk-api';
import {
  initialModel,
  isKeyBounce,
  kioskReducer,
  PARTIAL_CLEAR_MS,
  type DeviceSnapshot,
  type KioskEvent,
  type KioskModel,
  type PendingAction,
  type Session,
} from './state';

const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: 'Pacific/Guam', paired_at: '2026-12-05T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};
const pinOnly: DeviceSnapshot = {
  device, timezone: 'Pacific/Guam', server_now: '2026-12-07T07:04:00+10:00',
  identification: { mode: 'pin_only', pin_length: 6 }, lock: { state: 'open' }, phone_clock_allowed: true,
};
const codeMode: DeviceSnapshot = {
  ...pinOnly,
  identification: { mode: 'worker_code_and_pin', pin_min: 4, pin_max: 8, code_max: 24, code_digits_only: true },
};

function run(model: KioskModel, ...events: KioskEvent[]): KioskModel {
  return events.reduce(kioskReducer, model);
}
function ready(snapshot: DeviceSnapshot = pinOnly, now = 0): KioskModel {
  return run(initialModel(), { type: 'DEVICE_READY', snapshot, now });
}
function digits(model: KioskModel, value: string, now = 0): KioskModel {
  return [...value].reduce((m, d, i) => kioskReducer(m, { type: 'DIGIT', digit: d, now: now + i * 200 }), model);
}
function idle(model: KioskModel) {
  if (model.state.kind !== 'idle') throw new Error(`expected idle, got ${model.state.kind}`);
  return model.state;
}
function session(status: 'clocked_out' | 'working' = 'clocked_out'): Session {
  const data = {
    session_token: 'ses', expires_at: '2026-12-07T07:06:00+10:00', ttl_seconds: 120, timezone: 'Pacific/Guam',
    server_now: '2026-12-07T07:04:00+10:00', local_date: '2026-12-07', site: { id: '5', name: 'Kitchen Main', timezone: 'Pacific/Guam' },
    worker: { display_name: 'Luis R.', status, active_shift: null, assignment_version: 3, allowed_work_categories: [] },
  } as KioskSessionResponse;
  return { token: 'ses', data, deadline: 120_000, maxDeadline: null, grant: null };
}
function signedIn(status: 'clocked_out' | 'working' = 'clocked_out'): KioskModel {
  const m = run(digits(ready(), '246810'), { type: 'CONTINUE', now: 2_000 });
  return kioskReducer(m, { type: 'SIGN_IN_OK', session: session(status), now: 2_500 });
}
const pending: PendingAction = { epoch: 1, kind: 'clock_out', actionKey: 'kiosk-out-1', body: {}, countdownStartedAt: 3_000 };

describe('kioskReducer', () => {
  it('boots to idle in PIN-only mode and to the number step in number + PIN mode', () => {
    expect(idle(ready()).entry.step).toBe('pin');
    expect(idle(ready(codeMode)).entry.step).toBe('code');
    expect(ready().config.phoneClockAllowed).toBe(true);
    expect(run(initialModel(), { type: 'NO_DEVICE' }).state.kind).toBe('setup');
  });

  it('goes idle → checking → worker', () => {
    let m = digits(ready(), '24681');
    expect(run(m, { type: 'CONTINUE', now: 1_000 }).state.kind).toBe('idle'); // 5 of 6: Continue stays off
    m = digits(m, '0', 1_000);
    m = run(m, { type: 'CONTINUE', now: 1_500 });
    expect(m.state.kind).toBe('checking');
    m = run(m, { type: 'SIGN_IN_OK', session: session(), now: 2_000 });
    expect(m.state.kind).toBe('worker');
    expect(m.wrongInRow).toBe(0);
  });

  it('caps the PIN at its length and a worker number at 24 digits', () => {
    expect(idle(digits(ready(), '12345678')).entry.digits).toBe('123456');
    const number = '1'.repeat(30);
    expect(idle(digits(ready(codeMode), number)).entry.code).toHaveLength(24);
  });

  it('clears the PIN after a wrong one and warns on the 3rd wrong PIN in a row', () => {
    let m = ready();
    for (let attempt = 1; attempt <= 3; attempt += 1) {
      m = run(digits(m, '135792'), { type: 'CONTINUE', now: attempt * 10_000 });
      m = run(m, { type: 'SIGN_IN_FAILED', failure: { kind: 'wrong' }, now: attempt * 10_000 + 500 });
      const s = idle(m);
      expect(s.entry.digits).toBe('');
      expect(s.message).toEqual({ kind: 'wrong', nextWaitSeconds: attempt === 3 ? 5 : null });
    }
    expect(m.wrongInRow).toBe(3);
    expect(m.shake).toBe(3);
  });

  it('keeps the worker number once after a wrong PIN, then starts over', () => {
    let m = run(digits(ready(codeMode), '1042'), { type: 'CONTINUE', now: 1_000 });
    m = run(digits(m, '2468', 1_100), { type: 'CONTINUE', now: 2_000 }, { type: 'SIGN_IN_FAILED', failure: { kind: 'wrong' }, now: 2_500 });
    expect(idle(m).entry).toEqual({ step: 'pin', code: '1042', digits: '', codeKept: true });
    m = run(digits(m, '1357', 3_000), { type: 'CONTINUE', now: 4_000 }, { type: 'SIGN_IN_FAILED', failure: { kind: 'wrong' }, now: 4_500 });
    expect(idle(m).entry).toEqual({ step: 'code', code: '', digits: '', codeKept: false });
  });

  it('Change returns to the number step with the number kept for editing', () => {
    let m = run(digits(ready(codeMode), '1042'), { type: 'CONTINUE', now: 1_000 });
    m = run(m, { type: 'CHANGE_CODE', now: 1_200 });
    expect(idle(m).entry).toEqual({ step: 'code', code: '1042', digits: '', codeKept: false });
  });

  it('a wait blocks keys and Continue until it ends, then returns to idle', () => {
    let m = run(digits(ready(), '135792'), { type: 'CONTINUE', now: 1_000 });
    m = run(m, { type: 'SIGN_IN_FAILED', failure: { kind: 'wait', seconds: 10 }, now: 1_000 });
    expect(idle(m).wait).toBe(11_000);
    expect(idle(run(m, { type: 'DIGIT', digit: '1', now: 5_000 })).entry.digits).toBe('');
    m = run(m, { type: 'WAIT_TICK', now: 10_999 });
    expect(idle(m).wait).toBe(11_000);
    m = run(m, { type: 'WAIT_TICK', now: 11_000 });
    expect(idle(m).wait).toBeNull();
    expect(idle(run(m, { type: 'DIGIT', digit: '1', now: 11_100 })).entry.digits).toBe('1');
  });

  it('paused → stop, and a status with the lock open returns to idle', () => {
    let m = run(digits(ready(), '135792'), { type: 'CONTINUE', now: 1_000 });
    m = run(m, { type: 'SIGN_IN_FAILED', failure: { kind: 'paused', until: '2026-12-07T13:05:00+10:00', requiresManager: false }, now: 1_100 });
    expect(m.state).toMatchObject({ kind: 'stop', reason: 'paused', until: '2026-12-07T13:05:00+10:00', requiresManager: false });
    const stillPaused = run(m, {
      type: 'STATUS_OK', now: 11_000,
      snapshot: { ...pinOnly, lock: { state: 'paused', scope: 'device', paused_until: null, retry_after_seconds: null, requires_manager: true } },
    });
    expect(stillPaused.state).toMatchObject({ kind: 'stop', reason: 'paused', requiresManager: true });
    expect(run(m, { type: 'STATUS_OK', snapshot: pinOnly, now: 21_000 }).state.kind).toBe('idle');
  });

  it('a typed-number lock and a mode change show their idle messages', () => {
    let m = run(digits(ready(codeMode), '1042'), { type: 'CONTINUE', now: 1 }, ...[...'2468'].map((d, i) => ({ type: 'DIGIT' as const, digit: d, now: 10 + i * 200 })), { type: 'CONTINUE', now: 2_000 });
    m = run(m, { type: 'SIGN_IN_FAILED', failure: { kind: 'codeLocked', until: '2026-12-07T07:20:00+10:00', retryAfterSeconds: 900 }, now: 2_100 });
    expect(idle(m).message).toEqual({ kind: 'codeLocked', code: '1042', until: '2026-12-07T07:20:00+10:00' });
    m = run(m, { type: 'DIGIT', digit: '5', now: 3_000 });
    expect(idle(m).message).toBeNull();
    m = run(m, { type: 'ERASE', now: 3_100 }, ...[...'99'].map((d, i) => ({ type: 'DIGIT' as const, digit: d, now: 3_200 + i * 200 })), { type: 'CONTINUE', now: 3_800 });
    m = run(m, ...[...'1357'].map((d, i) => ({ type: 'DIGIT' as const, digit: d, now: 4_000 + i * 200 })), { type: 'CONTINUE', now: 5_000 });
    m = run(m, { type: 'SIGN_IN_FAILED', failure: { kind: 'modeChanged', identification: { mode: 'pin_only', pin_length: 6 } }, now: 5_100 });
    expect(m.config.identification.mode).toBe('pin_only');
    expect(idle(m)).toMatchObject({ message: { kind: 'modeChanged' }, entry: { step: 'pin', digits: '' } });
  });

  it('clears any partial entry 10 s after the last key, in both steps', () => {
    let m = digits(ready(), '24', 0);
    m = run(m, { type: 'PARTIAL_TIMEOUT', now: 200 + PARTIAL_CLEAR_MS - 1 });
    expect(idle(m).entry.digits).toBe('24');
    m = run(m, { type: 'PARTIAL_TIMEOUT', now: 200 + PARTIAL_CLEAR_MS });
    expect(idle(m).entry.digits).toBe('');
    expect(idle(m).keyedAt).toBeNull();

    let c = run(digits(ready(codeMode), '1042'), { type: 'CONTINUE', now: 1_000 }, { type: 'DIGIT', digit: '7', now: 1_500 });
    c = run(c, { type: 'PARTIAL_TIMEOUT', now: 11_499 });
    expect(idle(c).entry).toMatchObject({ step: 'pin', code: '1042', digits: '7' });
    c = run(c, { type: 'PARTIAL_TIMEOUT', now: 11_500 });
    expect(idle(c).entry).toEqual({ step: 'code', code: '', digits: '', codeKept: false });
  });

  it('exit messages last 15 s and clear on the next digit', () => {
    let m = run(signedIn(), { type: 'CLEAR', message: { kind: 'done', still: 'still.clocked_out' }, now: 10_000 });
    expect(idle(m).message).toEqual({ kind: 'done', still: 'still.clocked_out' });
    expect(idle(m).messageUntil).toBe(25_000);
    expect(idle(run(m, { type: 'MESSAGE_TIMEOUT', now: 24_999 })).message).not.toBeNull();
    expect(idle(run(m, { type: 'MESSAGE_TIMEOUT', now: 25_000 })).message).toBeNull();
    m = run(m, { type: 'DIGIT', digit: '4', now: 12_000 });
    expect(idle(m).message).toBeNull();
  });

  it.each([
    [{ kind: 'notMe' }],
    [{ kind: 'privacy', still: 'still.working' }],
    [{ kind: 'breakNotEnded' }],
    [{ kind: 'keepTrying', action: 'clock_in' }],
    [{ kind: 'unconfirmed', action: 'clock_in' }],
  ] as const)('every exit path lands on idle with its message: %o', (message) => {
    const m = run(signedIn(), { type: 'CLEAR', message, now: 5_000 });
    expect(idle(m).message).toEqual(message);
    expect(idle(m).entry.digits).toBe('');
  });

  it('offline: retries at 5, 10, 20, then every 30 s; a good status returns to idle', () => {
    let m = run(ready(), { type: 'OFFLINE', now: 0 });
    expect(m.state).toMatchObject({ kind: 'stop', reason: 'offline', nextRetryAt: 5_000 });
    const steps = [10_000, 20_000, 30_000, 30_000];
    for (const step of steps) {
      m = run(m, { type: 'OFFLINE_RETRY_START' }, { type: 'OFFLINE', now: 100_000 });
      expect(m.state).toMatchObject({ busy: false, nextRetryAt: 100_000 + step });
    }
    expect(run(m, { type: 'STATUS_OK', snapshot: pinOnly, now: 200_000 }).state.kind).toBe('idle');
  });

  it('device stops: revoked, expired, switched off and site closed', () => {
    for (const reason of ['revoked', 'expired', 'switchedOff', 'siteClosed'] as const) {
      expect(run(ready(), { type: 'STOP', reason }).state).toMatchObject({ kind: 'stop', reason });
    }
    const setup = run(ready(), { type: 'STOP', reason: 'revoked' }, { type: 'OPEN_SETUP' });
    expect(setup.state).toEqual({ kind: 'setup', fromStop: 'revoked', busy: false, error: null });
  });

  describe('setup and Time clock ready (4.17, 4.18)', () => {
    const setup = () => run(initialModel(), { type: 'NO_DEVICE' });

    it('submits once, shows the error on failure, and clears it on the next edit', () => {
      const busy = run(setup(), { type: 'SETUP_SUBMIT' });
      expect(busy.state).toEqual({ kind: 'setup', fromStop: null, busy: true, error: null });
      expect(run(busy, { type: 'SETUP_SUBMIT' })).toBe(busy);
      const failed = run(busy, { type: 'SETUP_FAILED', error: 'codeExpired' });
      expect(failed.state).toMatchObject({ busy: false, error: 'codeExpired' });
      expect(failed.screenSeq).toBe(busy.screenSeq);
      expect(run(failed, { type: 'SETUP_EDIT' }).state).toMatchObject({ error: null });
      expect(run(setup(), { type: 'SETUP_EDIT' })).toEqual(setup());
    });

    it('Back returns to the stop screen it came from, but not while pairing', () => {
      const fromStop = run(ready(), { type: 'STOP', reason: 'expired' }, { type: 'OPEN_SETUP' });
      expect(run(fromStop, { type: 'SETUP_BACK', now: 0 }).state).toMatchObject({ kind: 'stop', reason: 'expired' });
      const busy = run(fromStop, { type: 'SETUP_SUBMIT' });
      expect(run(busy, { type: 'SETUP_BACK', now: 0 })).toBe(busy);
      expect(run(setup(), { type: 'SETUP_BACK', now: 0 }).state.kind).toBe('setup');
    });

    it('a pairing shows ready once, then Start opens idle on its own blocks', () => {
      const paired = run(setup(), { type: 'SETUP_SUBMIT' }, { type: 'PAIRED', snapshot: pinOnly, now: 1_000 });
      expect(paired.state).toMatchObject({ kind: 'setupReady', device, pairedAt: 1_000 });
      expect(paired.config).toMatchObject({ device, identification: pinOnly.identification, phoneClockAllowed: true });
      expect(paired.config.serverClock).toEqual({ serverMs: Date.parse(pinOnly.server_now!), atMono: 1_000 });
      const started = run(paired, { type: 'START_CLOCK' });
      expect(idle(started).entry.step).toBe('pin');
      expect(started.screenSeq).toBe(paired.screenSeq + 1);
      expect(run(started, { type: 'START_CLOCK' })).toBe(started);
    });

    it("Start honours pair's lock: a delay waits from the pairing, a pause opens the stop screen", () => {
      const delayed = run(setup(), { type: 'PAIRED', snapshot: { ...pinOnly, lock: { state: 'delay', retry_after_seconds: 15 } }, now: 1_000 }, { type: 'START_CLOCK' });
      expect(idle(delayed).wait).toBe(16_000);
      const paused = run(setup(), {
        type: 'PAIRED',
        snapshot: { ...pinOnly, lock: { state: 'paused', scope: 'device', paused_until: null, retry_after_seconds: null, requires_manager: true } },
        now: 1_000,
      }, { type: 'START_CLOCK' });
      expect(paused.state).toMatchObject({ kind: 'stop', reason: 'paused', requiresManager: true });
    });
  });

  describe('countdown (ready for W2)', () => {
    function counting(): KioskModel {
      return run(signedIn('working'), { type: 'START_COUNTDOWN', pending, now: 3_000 });
    }

    it('an action starts the count, and COMMIT twice moves to saving once', () => {
      const m = counting();
      expect(m.state).toMatchObject({ kind: 'countdown', commitAt: 8_000 });
      const once = run(m, { type: 'COMMIT', now: 8_000 });
      expect(once.state).toMatchObject({ kind: 'saving', attempts: 1 });
      expect(run(once, { type: 'COMMIT', now: 8_001 })).toBe(once);
    });

    it('Cancel returns to the worker with the canceled notice', () => {
      const m = run(counting(), { type: 'CANCEL_COUNTDOWN', now: 3_200 });
      expect(m.state).toMatchObject({ kind: 'worker', notice: { titleKey: 'notice.canceled.t', bodyKey: 'still.working' } });
      expect(run(m, { type: 'COMMIT', now: 8_000 })).toBe(m);
    });

    it('a clear or a sleep during the count says it was NOT saved', () => {
      expect(idle(run(counting(), { type: 'DROP_COUNTDOWN', slept: false, now: 4_000 })).message)
        .toEqual({ kind: 'closedMidCount', action: 'clock_out', slept: false });
      expect(idle(run(counting(), { type: 'DROP_COUNTDOWN', slept: true, now: 40_000 })).message)
        .toEqual({ kind: 'closedMidCount', action: 'clock_out', slept: true });
      expect(run(counting(), { type: 'STOP', reason: 'revoked' }).state).toMatchObject({ kind: 'stop', interrupted: 'clock_out' });
    });

    it('saving → success, → saveFailed, → unconfirmed on the 3rd failure', () => {
      const saving = run(counting(), { type: 'COMMIT', now: 8_000 });
      const result = { action: 'clock_out' } as KioskClockActionResponse;
      expect(run(saving, { type: 'SAVE_OK', result, now: 8_500 }).state).toMatchObject({ kind: 'success', clearsAt: 23_500 });
      let m = run(saving, { type: 'SAVE_FAILED', now: 18_000 });
      expect(m.state.kind).toBe('saveFailed');
      m = run(m, { type: 'RETRY_NOW', now: 20_000 }, { type: 'SAVE_FAILED', now: 30_000 });
      expect(m.state.kind).toBe('saveFailed');
      m = run(m, { type: 'RETRY_NOW', now: 32_000 }, { type: 'SAVE_FAILED', now: 42_000 });
      expect(m.state).toMatchObject({ kind: 'unconfirmed', clearsAt: 102_000 });
      expect(idle(run(m, { type: 'UNCONFIRMED_TIMEOUT', now: 102_000 })).message).toEqual({ kind: 'unconfirmed', action: 'clock_out' });
    });

    it('success clears at 15 s; a tap restarts it, up to 60 s in all', () => {
      const result = { action: 'clock_out' } as KioskClockActionResponse;
      let m = run(counting(), { type: 'COMMIT', now: 8_000 }, { type: 'SAVE_OK', result, now: 10_000 });
      m = run(m, { type: 'SUCCESS_TAP', now: 20_000 });
      expect(m.state).toMatchObject({ clearsAt: 35_000 });
      m = run(m, { type: 'SUCCESS_TAP', now: 65_000 });
      expect(m.state).toMatchObject({ clearsAt: 70_000 });
      expect(run(m, { type: 'SUCCESS_TIMEOUT', now: 70_000 }).state.kind).toBe('idle');
    });
  });

  it('counts a screen change only when the screen changes, not on each digit', () => {
    const m = ready();
    const typed = digits(m, '123');
    expect(typed.screenSeq).toBe(m.screenSeq);
    expect(run(typed, { type: 'CONTINUE', now: 1 }).screenSeq).toBe(m.screenSeq);
    expect(run(m, { type: 'OFFLINE', now: 0 }).screenSeq).toBe(m.screenSeq + 1);
  });

  it('treats the same key within 150 ms as one press, 200 ms apart as two', () => {
    expect(isKeyBounce({ key: '5', at: 1_000 }, '5', 1_149)).toBe(true);
    expect(isKeyBounce({ key: '5', at: 1_000 }, '5', 1_200)).toBe(false);
    expect(isKeyBounce({ key: '5', at: 1_000 }, '6', 1_010)).toBe(false);
    expect(isKeyBounce(null, '5', 0)).toBe(false);
  });

  it('recovers from siteClosed to idle when STATUS_OK arrives', () => {
    const closed = run(ready(), { type: 'STOP', reason: 'siteClosed' });
    expect(closed.state).toMatchObject({ kind: 'stop', reason: 'siteClosed' });
    const recovered = run(closed, { type: 'STATUS_OK', snapshot: pinOnly, now: 5_000 });
    expect(recovered.state.kind).toBe('idle');
  });

  it('resets wrongInRow when re-pairing a tablet', () => {
    let m = ready();
    m = run(digits(m, '135792'), { type: 'CONTINUE', now: 10_000 }, { type: 'SIGN_IN_FAILED', failure: { kind: 'wrong' }, now: 10_500 });
    m = run(digits(m, '135792', 20_000), { type: 'CONTINUE', now: 30_000 }, { type: 'SIGN_IN_FAILED', failure: { kind: 'wrong' }, now: 30_500 });
    expect(m.wrongInRow).toBe(2);
    const rePaired = run(m, { type: 'STOP', reason: 'revoked' }, { type: 'OPEN_SETUP' }, { type: 'PAIRED', snapshot: pinOnly, now: 40_000 });
    expect(rePaired.wrongInRow).toBe(0);
  });
});
