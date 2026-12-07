// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { kioskApi, KioskApiError, type KioskClockActionResponse } from '../kiosk-api';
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
      workerName: 'Luis R.',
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

  it('finds a delivery still in memory for the worker who signs in again (4.15)', async () => {
    vi.spyOn(kioskApi, 'clockOut').mockRejectedValue(new TypeError('offline'));
    queue.start(init({ kind: 'clock_out', actionKey: 'k-out', body: { shiftId: '201' } }));
    await advance(0);
    expect(queue.forWorker('Luis R.', '201')?.actionKey).toBe('k-out');
    expect(queue.forWorker('Luis R.', '999')).toBeUndefined();
    expect(queue.forWorker('Ana C.', '201')).toBeUndefined();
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
});
