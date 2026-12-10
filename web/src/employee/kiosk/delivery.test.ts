// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KIOSK_REQUEST_TIMEOUT_MS, kioskApi, KioskApiError, type KioskClockActionResponse } from '../kiosk-api';
import { DeliveryQueue, FAIL_BANNER_MS, RETRY_STEPS_S, SAVED_BANNER_MS, type DeliveryEvent, type DeliveryInit } from './delivery';

const okResult = { action: 'clock_in', action_key: 'kiosk-in-1' } as KioskClockActionResponse;

async function advance(ms: number) {
  await vi.advanceTimersByTimeAsync(ms);
}

describe('DeliveryQueue (4.15, 8.10, 11.1)', () => {
  let queue: DeliveryQueue;
  let events: DeliveryEvent[];

  function init(overrides: Partial<DeliveryInit> = {}): DeliveryInit {
    const now = performance.now();
    return {
      actionKey: 'kiosk-in-1',
      kind: 'clock_in',
      body: { workCategoryId: '41', assignmentVersion: 3 },
      workerId: 'w-luis',
      sessionToken: 'ses-1',
      sessionDeadline: now + 120_000,
      grant: { token: 'grant-1', expiresAt: now + 20 * 60_000 },
      committedAt: now,
      atServerMs: Date.parse('2026-12-07T07:00:05+10:00'),
      ...overrides,
    };
  }

  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] });
    vi.restoreAllMocks();
    queue = new DeliveryQueue(() => 'dev-1');
    events = [];
    queue.subscribe((event) => events.push(event));
  });

  afterEach(() => {
    queue.dispose();
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it('retries a network failure after 2, 4, 8, 15, 30 and then every 30 s with the same key and body', async () => {
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new TypeError('Network request failed'));
    queue.start(init());
    await advance(0);
    expect(clockIn).toHaveBeenCalledTimes(1);
    const expected = [...RETRY_STEPS_S, 30, 30];
    let calls = 1;
    for (const step of expected) {
      await advance(step * 1000 - 1);
      expect(clockIn).toHaveBeenCalledTimes(calls);
      await advance(1);
      calls += 1;
      expect(clockIn).toHaveBeenCalledTimes(calls);
    }
    const keys = new Set(clockIn.mock.calls.map(([, , params]) => params.actionKey));
    expect([...keys]).toEqual(['kiosk-in-1']);
    for (const [, , params] of clockIn.mock.calls) expect(params).toMatchObject({ workCategoryId: '41', assignmentVersion: 3 });
    // queued_ms is 0 on the first try and the monotonic time since the count ended after that.
    expect(clockIn.mock.calls[0][2].queuedMs).toBe(0);
    expect(clockIn.mock.calls[1][2].queuedMs).toBe(2_000);
    expect(events.filter((e) => e.type === 'failed')).toHaveLength(calls);
  });

  it('leaving sets attended false and switches to the commit grant, while the retries continue', async () => {
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new TypeError('Network request failed'));
    queue.start(init());
    await advance(0);
    expect(clockIn.mock.calls[0][1]).toBe('ses-1');
    expect(clockIn.mock.calls[0][2]).toMatchObject({ commitGrant: null, attended: true });
    queue.leave('kiosk-in-1');
    expect(queue.banners().sending).toEqual({ kind: 'clock_in', atServerMs: Date.parse('2026-12-07T07:00:05+10:00') });
    await advance(2_000);
    expect(clockIn).toHaveBeenCalledTimes(2);
    expect(clockIn.mock.calls[1][1]).toBeNull();
    expect(clockIn.mock.calls[1][2]).toMatchObject({ commitGrant: 'grant-1', attended: false });

    // It lands: the saved banner for 10 minutes, naming no one, and the sending banner goes.
    clockIn.mockResolvedValueOnce(okResult);
    await advance(4_000);
    expect(events.some((e) => e.type === 'saved')).toBe(true);
    const banners = queue.banners();
    expect(banners.sending).toBeNull();
    expect(banners.saved).toMatchObject({ kind: 'clock_in' });
    await advance(SAVED_BANNER_MS);
    expect(queue.banners().saved).toBeNull();
  });

  it('stops at the grant\'s expiry: the couldn\'t-save banner for 12 h and a failure report, resent while the grant is live', async () => {
    vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new TypeError('Network request failed'));
    const report = vi.spyOn(kioskApi, 'reportFailed')
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockResolvedValueOnce({ state: 'grant_live' })
      .mockResolvedValueOnce({});
    queue.start(init({ grant: { token: 'grant-1', expiresAt: performance.now() + 60_000 } }));
    queue.leave('kiosk-in-1');
    await advance(60_000);
    expect(events.some((e) => e.type === 'gaveUp')).toBe(true);
    expect(queue.list()).toHaveLength(0);
    expect(queue.banners().fail).toEqual({ atServerMs: Date.parse('2026-12-07T07:00:05+10:00') });
    expect(queue.banners().sending).toBeNull();
    expect(report).toHaveBeenCalledTimes(1);
    expect(report.mock.calls[0][1]).toEqual({ commitGrant: 'grant-1' });
    expect(report.mock.calls[0][2]).toMatchObject({ actionKey: 'kiosk-in-1', kind: 'clock_in' });
    // Offline: retried in memory. Then the server says the grant is still live: sent again later.
    await advance(2_000);
    expect(report).toHaveBeenCalledTimes(2);
    await advance(4_000);
    expect(report).toHaveBeenCalledTimes(3);
    await advance(60_000);
    expect(report).toHaveBeenCalledTimes(3);
    await advance(FAIL_BANNER_MS);
    expect(queue.banners().fail).toBeNull();
  });

  it('gives up once per action: a failure report whose request times out is the same report resent, not a second one', async () => {
    // The CI flake on the walk-away journey: the first /failed POST got no answer within the 10 s
    // request timeout (a fake clock runs ahead of the mock's real-time reply), so it was sent again.
    vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new TypeError('Network request failed'));
    const posts: { path: string; body: Record<string, unknown> }[] = [];
    const fetchMock = vi.fn((url: string, init: RequestInit) => {
      posts.push({ path: new URL(url, 'http://kiosk.test').pathname.replace(/^.*\/kiosk\//, '/'), body: JSON.parse(String(init.body)) });
      // The first try hangs until the client's timeout aborts it; the resend is answered.
      if (posts.length > 1) return Promise.resolve(new Response('{}', { status: 202, headers: { 'Content-Type': 'application/json' } }));
      return new Promise<Response>((_, reject) => {
        init.signal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError')));
      });
    });
    vi.stubGlobal('fetch', fetchMock);
    try {
      // Tapped 2.1 s after sign-in, with the grant 20 minutes from sign-in.
      queue.start(init({ grant: { token: 'grant-1', expiresAt: performance.now() + 1_197_900 } }));
      queue.leave('kiosk-in-1');
      await advance(1_197_900);
      expect(events.filter((e) => e.type === 'gaveUp')).toHaveLength(1);
      expect(posts).toEqual([{ path: '/actions/kiosk-in-1/failed', body: { kind: 'clock_in', queued_ms: 1_197_900 } }]);
      // No answer in 10 s: the try is aborted and the same report goes again 2 s later, capped at 20 minutes.
      await advance(KIOSK_REQUEST_TIMEOUT_MS + 2_000);
      expect(posts).toEqual([
        { path: '/actions/kiosk-in-1/failed', body: { kind: 'clock_in', queued_ms: 1_197_900 } },
        { path: '/actions/kiosk-in-1/failed', body: { kind: 'clock_in', queued_ms: 1_200_000 } },
      ]);
      await advance(10 * 60_000);
      expect(posts).toHaveLength(2);
      expect(events.filter((e) => e.type === 'gaveUp')).toHaveLength(1);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('a grant refusal stops the delivery and reports it; any other 4xx is final with no report', async () => {
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockRejectedValueOnce(new KioskApiError('x', 409, 'commit_grant_used'));
    const report = vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
    queue.start(init());
    await advance(0);
    expect(events.map((e) => e.type)).toContain('gaveUp');
    expect(report).toHaveBeenCalledTimes(1);

    events = [];
    clockIn.mockRejectedValueOnce(new KioskApiError('x', 409, 'already_clocked_in', undefined, { worker_status: 'working' }));
    queue.start(init({ actionKey: 'kiosk-in-2' }));
    await advance(0);
    expect(events.map((e) => e.type)).toEqual(['attempt', 'refused']);
    expect(report).toHaveBeenCalledTimes(1);
    await advance(60_000);
    expect(clockIn).toHaveBeenCalledTimes(2);
  });

  it('Try now resends at once with the same key, unless a try is already in flight', async () => {
    let fail!: (err: unknown) => void;
    const clockIn = vi.spyOn(kioskApi, 'clockIn')
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockImplementationOnce(() => new Promise((_, reject) => { fail = reject; }));
    queue.start(init());
    await advance(0);
    expect(queue.retryNow('kiosk-in-1')).toBe(true);
    expect(queue.retryNow('kiosk-in-1')).toBe(false);
    expect(clockIn).toHaveBeenCalledTimes(2);
    expect(clockIn.mock.calls[1][2].actionKey).toBe('kiosk-in-1');
    fail(new TypeError('Network request failed'));
    await advance(0);
  });

  it('sends the intent at the count\'s start and the cancel notice, retrying both in memory', async () => {
    const intent = vi.spyOn(kioskApi, 'sendIntent').mockRejectedValueOnce(new TypeError('offline')).mockResolvedValue({});
    const cancel = vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({});
    const start = performance.now();
    queue.sendIntent({ actionKey: 'k1', kind: 'clock_out', sessionToken: 'ses-1', sessionDeadline: start + 120_000, countdownStartedAt: start });
    await advance(0);
    expect(intent).toHaveBeenCalledWith('dev-1', 'ses-1', { actionKey: 'k1', kind: 'clock_out', elapsedMs: 0 });
    await advance(2_000);
    expect(intent).toHaveBeenCalledTimes(2);
    expect(intent.mock.calls[1][2].elapsedMs).toBe(2_000);

    queue.cancelIntent({ actionKey: 'k1', reason: 'canceled', sessionToken: 'ses-1', sessionDeadline: start + 120_000, grant: null, sessionLive: true });
    await advance(0);
    expect(cancel).toHaveBeenCalledWith('dev-1', { sessionToken: 'ses-1' }, { actionKey: 'k1', reason: 'canceled' });
    // After a clear, a notice uses the grant.
    queue.cancelIntent({
      actionKey: 'k2', reason: 'slept', sessionToken: 'ses-1', sessionDeadline: start + 120_000, grant: { token: 'g', expiresAt: start + 1_200_000 }, sessionLive: false,
    });
    await advance(0);
    expect(cancel).toHaveBeenLastCalledWith('dev-1', { commitGrant: 'g' }, { actionKey: 'k2', reason: 'slept' });
  });

  it('finds a delivery still in memory by the opaque worker id or the shift, never by a shared display name (4.15)', async () => {
    vi.spyOn(kioskApi, 'clockOut').mockRejectedValue(new TypeError('offline'));
    vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new TypeError('offline'));
    queue.start(init({ kind: 'clock_out', actionKey: 'k-out', body: { shiftId: '201' } }));
    queue.start(init({ actionKey: 'k-in', workerId: 'w-luis' }));
    await advance(0);
    expect(queue.forWorker({ workerId: 'w-luis', shiftId: null })?.actionKey).toBe('k-in');
    expect(queue.forWorker({ workerId: null, shiftId: '201' })?.actionKey).toBe('k-out');
    expect(queue.forWorker({ workerId: 'w-ana', shiftId: '999' })).toBeUndefined();
    // A namesake with no id and no shift of its own matches nothing: the server's news speaks.
    expect(queue.forWorker({ workerId: null, shiftId: null })).toBeUndefined();
    // A clock-in carries no shift, so a worker with no id never matches it.
    expect(queue.forWorker({ workerId: null, shiftId: '999' })).toBeUndefined();
  });

  it('a session-token refusal on a punch with a live grant carries on with the grant, and only a grant refusal gives up (8.10)', async () => {
    const clockIn = vi.spyOn(kioskApi, 'clockIn')
      .mockRejectedValueOnce(new KioskApiError('x', 401, 'kiosk_session_expired'))
      .mockResolvedValueOnce(okResult);
    const report = vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
    queue.start(init());
    await advance(0);
    expect(clockIn).toHaveBeenCalledTimes(2);
    expect(clockIn.mock.calls[0][1]).toBe('ses-1');
    expect(clockIn.mock.calls[1][1]).toBeNull();
    expect(clockIn.mock.calls[1][2]).toMatchObject({ commitGrant: 'grant-1', actionKey: 'kiosk-in-1' });
    expect(events.map((e) => e.type)).toContain('saved');
    expect(events.map((e) => e.type)).not.toContain('gaveUp');
    expect(report).not.toHaveBeenCalled();

    // The grant itself refused: stop and report. No third try on the same key.
    events = [];
    clockIn.mockReset();
    clockIn.mockRejectedValueOnce(new KioskApiError('x', 401, 'kiosk_session_unauthorized'))
      .mockRejectedValueOnce(new KioskApiError('x', 409, 'commit_grant_used'));
    queue.start(init({ actionKey: 'kiosk-in-2' }));
    await advance(0);
    expect(clockIn).toHaveBeenCalledTimes(2);
    expect(events.map((e) => e.type)).toContain('gaveUp');
    expect(report).toHaveBeenCalledTimes(1);
  });

  it('a session-token refusal with no live grant gives up at once', async () => {
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new KioskApiError('x', 401, 'kiosk_session_expired'));
    const report = vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
    queue.start(init({ grant: null }));
    await advance(0);
    expect(clockIn).toHaveBeenCalledTimes(1);
    expect(events.map((e) => e.type)).toContain('gaveUp');
    expect(report).toHaveBeenCalledTimes(1);
  });

  describe('"I\'m going home now" (8.10)', () => {
    const leavingInit = () => init({ kind: 'leaving', actionKey: 'kiosk-leaving-1', body: {} });

    it('has no grant path: it stops with the session and never sends /failed', async () => {
      const leaving = vi.spyOn(kioskApi, 'reportLeaving').mockRejectedValue(new TypeError('offline'));
      const report = vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
      const d = queue.start(leavingInit());
      expect(d.grant).toBeNull();
      expect(d.stopAt).toBe(d.sessionDeadline);
      await advance(0);
      expect(leaving).toHaveBeenCalledTimes(1);
      expect(leaving.mock.calls[0][1]).toBe('ses-1');
      await advance(120_000);
      expect(events.map((e) => e.type)).toContain('gaveUp');
      expect(queue.list()).toHaveLength(0);
      expect(report).not.toHaveBeenCalled();
      // Every try used the real session token, never an empty one.
      for (const [, sessionToken] of leaving.mock.calls) expect(sessionToken).toBe('ses-1');
    });

    it('an ended session stops the retries cleanly, with no report and no empty token', async () => {
      const leaving = vi.spyOn(kioskApi, 'reportLeaving').mockRejectedValue(new TypeError('offline'));
      const report = vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
      queue.start(leavingInit());
      await advance(0);
      queue.endSession('ses-1');
      expect(queue.list()).toHaveLength(0);
      await advance(60_000);
      expect(leaving).toHaveBeenCalledTimes(1);
      expect(report).not.toHaveBeenCalled();
      expect(queue.banners().fail).toBeNull();
    });

    it('a session refusal gives up without falling back to a grant it never had', async () => {
      const leaving = vi.spyOn(kioskApi, 'reportLeaving').mockRejectedValue(new KioskApiError('x', 401, 'kiosk_session_expired'));
      const report = vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
      queue.start(leavingInit());
      await advance(0);
      expect(leaving).toHaveBeenCalledTimes(1);
      expect(report).not.toHaveBeenCalled();
      expect(events.map((e) => e.type)).toContain('gaveUp');
    });
  });

  describe('intent and cancel ordering (8.10)', () => {
    const base = () => ({ sessionToken: 'ses-1', sessionDeadline: performance.now() + 120_000 });

    it('a cancel never overtakes an intent that failed and is waiting to resend: the intent is dropped instead', async () => {
      const intent = vi.spyOn(kioskApi, 'sendIntent').mockRejectedValueOnce(new TypeError('offline')).mockResolvedValue({});
      const cancel = vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({});
      queue.sendIntent({ actionKey: 'k1', kind: 'clock_out', ...base(), countdownStartedAt: performance.now() });
      await advance(500);
      expect(intent).toHaveBeenCalledTimes(1);
      queue.cancelIntent({ actionKey: 'k1', reason: 'canceled', ...base(), grant: null, sessionLive: true });
      await advance(60_000);
      // The server never saw the intent and now never will: no retry, and no cancel for an intent it doesn't have.
      expect(intent).toHaveBeenCalledTimes(1);
      expect(cancel).not.toHaveBeenCalled();
    });

    it('a cancel waits behind an intent that is still in flight, whichever way it ends', async () => {
      const order: string[] = [];
      let settle!: (ok: boolean) => void;
      vi.spyOn(kioskApi, 'sendIntent').mockImplementation(() => new Promise((resolve, reject) => {
        settle = (ok) => { order.push('intent'); if (ok) resolve({}); else reject(new TypeError('offline')); };
      }));
      vi.spyOn(kioskApi, 'cancelIntent').mockImplementation(async () => { order.push('cancel'); return {}; });
      queue.sendIntent({ actionKey: 'k1', kind: 'clock_out', ...base(), countdownStartedAt: performance.now() });
      await advance(0);
      queue.cancelIntent({ actionKey: 'k1', reason: 'canceled', ...base(), grant: null, sessionLive: true });
      await advance(100);
      expect(order).toEqual([]);
      settle(false);
      await advance(0);
      expect(order).toEqual(['intent', 'cancel']);
      // The failed intent is not retried after the cancel went out.
      await advance(60_000);
      expect(order).toEqual(['intent', 'cancel']);
    });

    it('an intent that already went through is followed by its cancel', async () => {
      const intent = vi.spyOn(kioskApi, 'sendIntent').mockResolvedValue({});
      const cancel = vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({});
      queue.sendIntent({ actionKey: 'k1', kind: 'clock_out', ...base(), countdownStartedAt: performance.now() });
      await advance(0);
      queue.cancelIntent({ actionKey: 'k1', reason: 'canceled', ...base(), grant: null, sessionLive: true });
      await advance(0);
      expect(intent).toHaveBeenCalledTimes(1);
      expect(cancel).toHaveBeenCalledTimes(1);
    });
  });

  it('never touches browser storage', async () => {
    const setItem = vi.spyOn(Storage.prototype, 'setItem');
    const getItem = vi.spyOn(Storage.prototype, 'getItem');
    vi.spyOn(kioskApi, 'clockIn').mockRejectedValue(new TypeError('offline'));
    vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
    queue.start(init({ grant: { token: 'g', expiresAt: performance.now() + 30_000 } }));
    queue.leave('kiosk-in-1');
    await advance(40_000);
    expect(setItem).not.toHaveBeenCalled();
    expect(getItem).not.toHaveBeenCalled();
  });

  it('reset invalidates in-flight deliveries and notices so they never restore banners or fire follow-ups on a new device', async () => {
    let settlePunch!: (res: KioskClockActionResponse) => void;
    let settleIntent!: () => void;
    vi.spyOn(kioskApi, 'clockIn').mockImplementation(() => new Promise((resolve) => { settlePunch = resolve; }));
    vi.spyOn(kioskApi, 'sendIntent').mockImplementation(() => new Promise((resolve) => { settleIntent = () => resolve({}); }));
    const cancel = vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({});

    queue.start(init({ actionKey: 'kiosk-old-1' }));
    queue.leave('kiosk-old-1');
    queue.sendIntent({ actionKey: 'k1', kind: 'clock_out', sessionToken: 'ses-1', sessionDeadline: performance.now() + 120_000, countdownStartedAt: performance.now() });
    queue.cancelIntent({ actionKey: 'k1', reason: 'canceled', sessionToken: 'ses-1', sessionDeadline: performance.now() + 120_000, grant: null, sessionLive: true });
    await advance(0);

    events.length = 0;
    queue.reset();

    settlePunch({ action: 'clock_in' } as KioskClockActionResponse);
    settleIntent();
    await advance(100);

    expect(queue.banners()).toEqual({ fail: null, sending: null, saved: null });
    expect(events.map((e) => e.type)).toEqual(['banners']);
    expect(cancel).not.toHaveBeenCalled();
  });
});
