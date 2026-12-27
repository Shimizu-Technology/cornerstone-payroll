/** @vitest-environment node */
import { describe, expect, it } from 'vitest';
import type { KioskBreakEndResponse, KioskClockActionResponse, KioskSessionResponse, KioskWorker } from '../kiosk-api';
import {
  entryReady,
  firstView,
  initialModel,
  isKeyBounce,
  kioskReducer,
  PARTIAL_CLEAR_MS,
  pinMax,
  pinNeeded,
  screenKey,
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

  it('says a half-typed entry was cleared, and says nothing when nothing was typed (round 1, N2)', () => {
    const cleared = run(digits(ready(), '24', 0), { type: 'PARTIAL_TIMEOUT', now: 200 + PARTIAL_CLEAR_MS });
    expect(idle(cleared)).toMatchObject({ message: { kind: 'partialCleared' }, messageUntil: 200 + PARTIAL_CLEAR_MS + 15_000 });
    // The next digit starts fresh and takes the message away.
    expect(idle(run(cleared, { type: 'DIGIT', digit: '1', now: 20_000 }))).toMatchObject({ message: null, entry: { digits: '1' } });

    // Typed, then deleted back to nothing: the clear has nothing to say.
    const emptied = run(digits(ready(), '2', 0), { type: 'DELETE', now: 300 });
    expect(idle(run(emptied, { type: 'PARTIAL_TIMEOUT', now: 300 + PARTIAL_CLEAR_MS })).message).toBeNull();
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
    [{ kind: 'keepTrying', action: 'clock_in', actionKey: 'kiosk-in-1' }],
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

    it('a status anchors the server clock where its request left, not at the reply (review 2, point 4)', () => {
      const booted = run(setup(), { type: 'DEVICE_READY', snapshot: pinOnly, sentAt: 1_000, now: 6_000 });
      expect(booted.config.serverClock).toEqual({ serverMs: Date.parse(pinOnly.server_now!), atMono: 1_000 });
      const checked = run(booted, { type: 'STATUS_OK', snapshot: pinOnly, sentAt: 20_000, now: 24_000 });
      expect(checked.config.serverClock).toEqual({ serverMs: Date.parse(pinOnly.server_now!), atMono: 20_000 });
      // Without a send time it falls back to the reply, as before.
      expect(run(booted, { type: 'STATUS_OK', snapshot: pinOnly, now: 30_000 }).config.serverClock?.atMono).toBe(30_000);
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

    it('saving → success, → saveFailed that keeps trying, → unconfirmed only when retries run out (4.15)', () => {
      const saving = run(counting(), { type: 'COMMIT', now: 8_000 });
      const result = { action: 'clock_out' } as KioskClockActionResponse;
      expect(run(saving, { type: 'SAVE_OK', result, now: 8_500 }).state).toMatchObject({ kind: 'success', clearsAt: 23_500 });
      let m = run(saving, { type: 'SAVE_FAILED', nextAt: 20_000, now: 18_000 });
      expect(m.state).toMatchObject({ kind: 'saveFailed', inFlight: false, nextAt: 20_000 });
      // Try now and the automatic retries stay on the card, saying they're trying.
      m = run(m, { type: 'RETRY_NOW', now: 19_000 });
      expect(m.state).toMatchObject({ kind: 'saveFailed', inFlight: true, attempts: 2 });
      expect(run(m, { type: 'RETRY_NOW', now: 19_100 })).toBe(m);
      m = run(m, { type: 'SAVE_FAILED', nextAt: 33_000, now: 29_000 }, { type: 'DELIVERY_ATTEMPT', actionKey: 'kiosk-out-1' });
      expect(m.state).toMatchObject({ kind: 'saveFailed', inFlight: true, attempts: 3 });
      m = run(m, { type: 'SAVE_FAILED', nextAt: 50_000, now: 40_000 });
      expect(m.state.kind).toBe('saveFailed');
      // Another action's result never touches this card.
      expect(run(m, { type: 'GIVE_UP', actionKey: 'someone-else', now: 41_000 })).toBe(m);
      m = run(m, { type: 'GIVE_UP', actionKey: 'kiosk-out-1', now: 42_000 });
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

  describe('worker flow (W2, 11.1)', () => {
    const staleShift = {
      id: '201', status: 'working', timezone: 'Pacific/Guam', clocked_in_at: '2026-12-06T07:02:00+10:00', clocked_out_at: null,
      clock_in_work_date: '2026-12-06', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false,
      worked_seconds: null, open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_000, occurrence: null },
    } as const;
    const longBreak = { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T02:25:00+10:00', open_check: { state: 'long', open_seconds: 16_500, threshold_seconds: 5_400 } } as const;

    function withWorker(patch: Partial<KioskWorker>): KioskModel {
      const base = session('working');
      const s: Session = { ...base, data: { ...base.data, worker: { ...base.data.worker, ...patch } } };
      const m = run(digits(ready(), '246810'), { type: 'CONTINUE', now: 2_000 });
      return kioskReducer(m, { type: 'SIGN_IN_OK', session: s, now: 2_500 });
    }

    it('takes the first view from the server: a stale shift first, working or on a break, then a long break', () => {
      expect(firstView({ ...session('working').data.worker, active_shift: staleShift })).toBe('shiftCheck');
      expect(firstView({ ...session('working').data.worker, status: 'on_break', active_shift: staleShift, active_break: longBreak })).toBe('shiftCheck');
      expect(firstView({ ...session('working').data.worker, status: 'on_break', active_break: longBreak })).toBe('breakCheck');
      expect(firstView(session('clocked_out').data.worker)).toBe('actions');
      expect(withWorker({ active_shift: staleShift }).state).toMatchObject({ kind: 'worker', view: 'shiftCheck' });
    });

    it('"Yes, still working" on a long break opens the long-break check, chained; either break answer sets its notice', () => {
      let m = withWorker({ status: 'on_break', active_shift: staleShift, active_break: longBreak });
      m = run(m, { type: 'CHECK_ANSWER', answer: 'still_working' });
      expect(m.state).toMatchObject({ view: 'breakCheck', chained: true, shiftCheck: 'still_working' });
      const still = run(m, { type: 'CHECK_ANSWER', answer: 'still_on_break' });
      expect(still.state).toMatchObject({ view: 'actions', breakCheck: 'still_on_break', chained: false, notice: { titleKey: 'notice.longBreak.t' } });
      const forgot = run(m, { type: 'CHECK_ANSWER', answer: 'forgot_break_end' });
      expect(forgot.state).toMatchObject({ view: 'actions', breakCheck: 'forgot_break_end', notice: { titleKey: 'notice.forgotBreak.t' } });
      // Working, the same answer goes straight to the actions.
      expect(run(withWorker({ active_shift: staleShift }), { type: 'CHECK_ANSWER', answer: 'still_working' }).state)
        .toMatchObject({ view: 'actions', shiftCheck: 'still_working', chained: false });
    });

    it('pages, opens question steps and goes back; a page change is a screen change', () => {
      let m = signedIn();
      const before = m.screenSeq;
      m = run(m, { type: 'PAGE', delta: 1 });
      expect(m.state).toMatchObject({ page: 1 });
      expect(m.screenSeq).toBe(before + 1);
      expect(screenKey(m.state)).toBe('worker:actions:1');
      m = run(m, { type: 'SHOW_VIEW', view: 'shortCheck' });
      expect(m.state).toMatchObject({ view: 'shortCheck' });
      m = run(m, { type: 'BACK' });
      expect(m.state).toMatchObject({ view: 'actions' });
    });

    it('Cancel keeps the check answers, so the worker picks again without a PIN', () => {
      const m = run(
        withWorker({ active_shift: staleShift }),
        { type: 'CHECK_ANSWER', answer: 'still_working' },
        { type: 'START_COUNTDOWN', pending: { ...pending, body: { shiftCheck: 'still_working', breakCheck: 'still_on_break' } }, now: 3_000 },
        { type: 'CANCEL_COUNTDOWN', now: 3_100 },
      );
      expect(m.state).toMatchObject({ kind: 'worker', view: 'actions', shiftCheck: 'still_working', breakCheck: 'still_on_break', notice: { titleKey: 'notice.canceled.t' } });
    });

    it('Still here blocks every step underneath it until it closes', () => {
      let m = run(signedIn(), { type: 'STILL_HERE_OPEN', until: 30_000 });
      expect(run(m, { type: 'SHOW_VIEW', view: 'breakType' })).toBe(m);
      expect(run(m, { type: 'START_COUNTDOWN', pending, now: 3_000 })).toBe(m);
      m = run(m, { type: 'STILL_HERE_CLOSE' });
      expect(m.state).toMatchObject({ stillHere: null });
      expect(run(m, { type: 'STILL_HERE_OPEN', until: 40_000, limit: true }).state).toMatchObject({ stillHere: { until: 40_000, limit: true } });
    });

    it('an extend moves the deadline on whatever screen holds the session', () => {
      const m = run(signedIn('working'), { type: 'START_COUNTDOWN', pending, now: 3_000 }, { type: 'SESSION_EXTENDED', token: 'ses', deadline: 240_000, maxDeadline: 900_000 });
      expect(m.state).toMatchObject({ kind: 'countdown', session: { deadline: 240_000, maxDeadline: 900_000 } });
      expect(run(m, { type: 'SESSION_EXTENDED', token: 'other', deadline: 1, maxDeadline: 1 })).toEqual(m);
    });

    it('a result reaches the screen only for its own action, including on the final card (P11)', () => {
      const saving = run(signedIn('working'), { type: 'START_COUNTDOWN', pending, now: 3_000 }, { type: 'COMMIT', now: 8_000, atServerMs: 1 });
      const result = { action: 'clock_out' } as KioskClockActionResponse;
      expect(run(saving, { type: 'SAVE_OK', actionKey: 'someone-else', result, now: 9_000 })).toBe(saving);
      const final = run(saving, { type: 'GIVE_UP', actionKey: 'kiosk-out-1', now: 9_000 });
      expect(final.state.kind).toBe('unconfirmed');
      expect(run(final, { type: 'SAVE_OK', actionKey: 'kiosk-out-1', result, now: 10_000 }).state).toMatchObject({ kind: 'success', session: null });
    });

    it('a refusal returns to the worker with fresh details, or to the meal question with the over-30 copy and a fresh key', () => {
      const saving = run(signedIn('working'), { type: 'START_COUNTDOWN', pending, now: 3_000 }, { type: 'COMMIT', now: 8_000 });
      const patched = run(saving, { type: 'SAVE_REFUSED', bodyKey: 'notice.statusChanged.b', workerPatch: { status: 'clocked_out', active_shift: null }, now: 9_000 });
      expect(patched.state).toMatchObject({ kind: 'worker', notice: { titleKey: 'notSaved.clock_out', bodyKey: 'notice.statusChanged.b' } });
      expect(patched.state.kind === 'worker' && patched.state.session.data.worker.status).toBe('clocked_out');
      const mealPending = { ...pending, kind: 'break_end' as const, actionKey: 'kiosk-break-end-1' };
      const meal = run(
        signedIn('working'),
        { type: 'START_COUNTDOWN', pending: mealPending, now: 3_000 },
        { type: 'COMMIT', now: 8_000 },
        { type: 'SAVE_REFUSED', bodyKey: 'notice.generic.b', view: 'mealQuestion', over30: true, now: 9_000 },
      );
      expect(meal.state).toMatchObject({ kind: 'worker', view: 'mealQuestion', over30: true, mealKind: 'break_end', notice: null });
    });

    it('a delivery that lands after Exit turns the showing keep-trying message into the saved-late one, for its own key only', () => {
      const keep = run(signedIn(), { type: 'CLEAR', message: { kind: 'keepTrying', action: 'clock_in', actionKey: 'k1' }, now: 10_000 });
      expect(run(keep, { type: 'DELIVERY_SAVED_LATE', actionKey: 'k2', now: 12_000 })).toBe(keep);
      const late = run(keep, { type: 'DELIVERY_SAVED_LATE', actionKey: 'k1', now: 12_000 });
      expect(idle(late)).toMatchObject({ message: { kind: 'savedLate', action: 'clock_in' }, messageUntil: 27_000 });
      expect(run(keep, { type: 'DELIVERY_ENDED_LATE', actionKey: 'k2', now: 12_000 })).toBe(keep);
      const ended = run(keep, { type: 'DELIVERY_ENDED_LATE', actionKey: 'k1', now: 12_000 });
      expect(idle(ended)).toMatchObject({ message: { kind: 'unconfirmed', action: 'clock_in' }, messageUntil: 27_000 });
    });

    it('Clock in for a new shift opens the actions on the fresh session, with no PIN', () => {
      const next: Session = { ...session('clocked_out'), token: 'ses-new' };
      const m = run(
        signedIn('working'),
        { type: 'START_COUNTDOWN', pending: { ...pending, body: { shiftCheck: 'forgot_clock_out' } }, now: 3_000 },
        { type: 'COMMIT', now: 8_000 },
        { type: 'SAVE_OK', actionKey: 'kiosk-out-1', result: { action: 'clock_out' } as KioskClockActionResponse, nextSession: next, now: 8_500 },
      );
      expect(m.state).toMatchObject({ kind: 'success', keepSession: true });
      expect(run(m, { type: 'NEW_SHIFT', now: 9_000 }).state).toMatchObject({ kind: 'worker', view: 'actions', session: { token: 'ses-new' } });
    });

    it('a success tap shows "More time added" only when it adds time', () => {
      const result = { action: 'clock_in' } as KioskClockActionResponse;
      let m = run(signedIn(), { type: 'START_COUNTDOWN', pending, now: 3_000 }, { type: 'COMMIT', now: 8_000 }, { type: 'SAVE_OK', result, now: 10_000 });
      m = run(m, { type: 'SUCCESS_TAP', now: 15_000 });
      expect(m.state).toMatchObject({ clearsAt: 30_000, bumpUntil: 16_200 });
      m = run(m, { type: 'SUCCESS_TAP', now: 60_000 }, { type: 'SUCCESS_TAP', now: 69_000 });
      expect(m.state).toMatchObject({ clearsAt: 70_000 });
      expect(run(m, { type: 'SUCCESS_TAP', now: 69_500 })).toBe(m);
    });

    it('an Undo after Back to work names what was taken back and says the worker is still on break', () => {
      // The restored buttons match the screen before the tap, so the notice has to say the Undo worked.
      const endBreak: PendingAction = { epoch: 1, kind: 'break_end', actionKey: 'kiosk-break-end-1', body: {}, countdownStartedAt: 3_000 };
      const saving = run(signedIn('working'), { type: 'BEGIN_SAVE', pending: endBreak, now: 3_000 });
      const result = { action: 'break_end' } as KioskBreakEndResponse;
      const m = run(
        saving,
        { type: 'SAVE_OK', result, canUndo: true, undoUntil: 15_000, now: 3_500 },
        { type: 'UNDO_START' },
        {
          type: 'UNDO_OK',
          undoneAction: 'break_end',
          worker: { status: 'on_break', active_break: { id: '9', break_type: 'paid_rest', started_at: '2026-12-07T07:00:00+10:00' } } as Partial<KioskWorker>,
          serverNow: '2026-12-07T07:04:05+10:00',
          now: 4_800,
        },
      );
      expect(m.state).toMatchObject({
        kind: 'worker',
        notice: { tone: 'info', titleKey: 'notice.undone.t', titleParams: { action: 'break end' }, bodyKey: 'still.rest' },
      });
    });

    it('Undo hides at its deadline however often taps keep the screen up, and a failed Undo never outlasts the 60 s cap', () => {
      const result = { action: 'clock_out' } as KioskClockActionResponse;
      const saving = run(signedIn('working'), { type: 'BEGIN_SAVE', pending, now: 3_000 });
      // Undo is offered until 15 s; it shows at 4 s, and the screen stays up at least until Undo ends (round 1, N2).
      let m = run(saving, { type: 'SAVE_OK', result, canUndo: true, undoUntil: 15_000, now: 4_000 });
      expect(m.state).toMatchObject({ kind: 'success', canUndo: true, undoUntil: 15_000, windowMs: 11_000, clearsAt: 15_000 });
      m = run(m, { type: 'SUCCESS_TAP', now: 8_000 }, { type: 'SUCCESS_TAP', now: 12_000 });
      expect(m.state).toMatchObject({ canUndo: true, clearsAt: 23_000 });
      expect(run(m, { type: 'UNDO_CLOSE', now: 14_999 })).toBe(m);
      const closed = run(m, { type: 'UNDO_CLOSE', now: 15_000 });
      // Nothing else needs the session once Undo is gone, so the controller ends it now (review 1, 4).
      expect(closed.state).toMatchObject({ kind: 'success', canUndo: false, keepSession: false, clearsAt: 23_000 });
      // Taps keep restarting the same window the bar shows.
      expect(run(closed, { type: 'SUCCESS_TAP', now: 16_000 }).state).toMatchObject({ clearsAt: 27_000 });
      // A lunch report on the same screen still needs the session after Undo closes.
      const withReport = run(saving, { type: 'SAVE_OK', result, canUndo: true, undoUntil: 15_000, lunchReport: { breakId: '9', endedAt: null }, now: 4_000 });
      expect(run(withReport, { type: 'UNDO_CLOSE', now: 15_000 }).state).toMatchObject({ canUndo: false, keepSession: true });

      // An Undo with only a few seconds left still gets the screen's usual 10 s.
      expect(run(saving, { type: 'SAVE_OK', result, canUndo: true, undoUntil: 6_000, now: 4_000 }).state)
        .toMatchObject({ canUndo: true, windowMs: 10_000, clearsAt: 14_000 });

      // An Undo answered past its deadline doesn't bring the button back, and the screen still ends by shownAt + 60 s.
      const late = run(m, { type: 'UNDO_START' }, { type: 'UNDO_FAILED', errorKey: 'success.undoFailed', now: 62_000 });
      expect(late.state).toMatchObject({ canUndo: false, undoError: 'success.undoFailed', clearsAt: 64_000, windowMs: 10_000 });

      // A save that landed after the deadline never offers Undo.
      const tooLate = run(saving, { type: 'SAVE_OK', result, canUndo: true, undoUntil: 15_000, now: 15_000 });
      expect(tooLate.state).toMatchObject({ canUndo: false, keepSession: false, undoUntil: null, windowMs: 15_000 });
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

  it('opens setup from idle without dropping config and returns to idle on Back', () => {
    const m = ready();
    const inSetup = run(m, { type: 'OPEN_SETUP' });
    expect(inSetup.state).toMatchObject({ kind: 'setup', fromStop: null, fromIdle: true });
    expect(inSetup.config.device?.name).toBe('Counter Tablet');
    const back = run(inSetup, { type: 'SETUP_BACK', now: 20_000 });
    expect(back.state.kind).toBe('idle');
    expect(back.config.device?.name).toBe('Counter Tablet');
  });

  it('ignores stale STATUS_OK while on setupReady', () => {
    const paired = run(ready(), { type: 'OPEN_SETUP' }, { type: 'PAIRED', snapshot: pinOnly, now: 10_000 });
    const stale = { ...pinOnly, device: { ...pinOnly.device, name: 'Old Tablet' } };
    const after = run(paired, { type: 'STATUS_OK', snapshot: stale, now: 11_000 });
    expect(after).toBe(paired);
  });

  it('lands a saved work switch even after Back, but only for the same session', () => {
    const switched = { name: 'Front counter', at: '2026-12-07T07:05:00+10:00' };
    const workSwitch = { current_work_category: { id: '2', name: 'Front counter' }, segment_started_at: switched.at, min_segment_seconds: 60 };
    const backed = run(signedIn('working'), { type: 'SHOW_VIEW', view: 'switchWork' }, { type: 'BACK' });
    if (backed.state.kind !== 'worker') throw new Error('expected worker');
    expect(backed.state.view).toBe('actions');

    const other = run(backed, { type: 'SWITCH_WORK_OK', token: 'someone-else', switched, workSwitch });
    expect(other).toBe(backed);

    const after = run(backed, { type: 'SWITCH_WORK_OK', token: 'ses', switched, workSwitch });
    if (after.state.kind !== 'worker') throw new Error('expected worker');
    expect(after.state.view).toBe('switchWork');
    expect(after.state.switched).toEqual(switched);
    expect(after.state.session.data.worker.work_switch).toEqual(workSwitch);
  });
});

describe('PIN only with a company range of 6 to 8 digits', () => {
  // A company whose minimum is 6 but where some PIN is 7 or 8 digits.
  const longer = { mode: 'pin_only', pin_length: 6, pin_min: 6, pin_max: 8 } as const;
  const snapshot: DeviceSnapshot = { ...pinOnly, identification: longer };

  it('waits for Continue at 6 instead of submitting, and takes an 8-digit PIN', () => {
    let model = digits(ready(snapshot), '58203');
    expect(entryReady(idle(model).entry, longer)).toBe(false);
    model = digits(model, '9', 1_000);
    expect(entryReady(idle(model).entry, longer)).toBe(true);
    expect(model.state.kind).toBe('idle');
    model = digits(model, '1745', 2_000);
    expect(idle(model).entry.digits).toBe('58203917');
    expect(model.state.kind).toBe('idle');
    expect([pinNeeded(longer), pinMax(longer)]).toEqual([6, 8]);
  });
});

describe('PIN only with AIRE PINs of 4 to 8 digits', () => {
  const range = { mode: 'pin_only', pin_length: 6, pin_min: 4, pin_max: 8 } as const;
  const fixed = { mode: 'pin_only', pin_length: 6 } as const;
  const variable: DeviceSnapshot = { ...pinOnly, identification: range };

  it('turns Continue on at 4 digits, takes up to 8, and never submits by itself', () => {
    let model = digits(ready(variable), '482');
    expect(entryReady(idle(model).entry, range)).toBe(false);
    model = digits(model, '6', 1_000);
    expect(entryReady(idle(model).entry, range)).toBe(true);
    model = digits(model, '9123456', 2_000);
    expect(idle(model).entry.digits).toBe('48269123');
    expect(model.state.kind).toBe('idle');
  });

  it('keeps the fixed 6 when the server sends no range', () => {
    expect([pinNeeded(fixed), pinMax(fixed)]).toEqual([6, 6]);
    expect([pinNeeded(range), pinMax(range)]).toEqual([4, 8]);
  });
});
