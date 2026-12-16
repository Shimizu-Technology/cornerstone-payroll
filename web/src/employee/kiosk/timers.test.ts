// @vitest-environment jsdom
import { act, renderHook } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { deadlineFromServer, serverNowMs, useCountdown, useIdle, useSleepGap } from './timers';

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('deadlineFromServer', () => {
  it('builds the deadline from server_now and monotonic time, counting the round trip', () => {
    expect(deadlineFromServer({
      serverNow: '2026-12-07T07:04:00+10:00', target: '2026-12-07T07:06:00+10:00', requestStartedAt: 1_000, now: 91_000,
    })).toBe(121_000);
  });

  it('ignores the tablet wall clock entirely', () => {
    const args = { serverNow: '2026-12-07T07:04:00+10:00', target: '2026-12-07T07:06:00+10:00', requestStartedAt: 1_000, now: 2_000 };
    const before = deadlineFromServer(args);
    vi.spyOn(Date, 'now').mockReturnValue(Date.parse('2031-01-01T00:00:00Z'));
    expect(deadlineFromServer(args)).toBe(before);
  });

  it('rejects an already-expired session and unusable timestamps', () => {
    expect(deadlineFromServer({ serverNow: '2026-12-07T07:04:00+10:00', target: '2026-12-07T07:06:00+10:00', requestStartedAt: 0, now: 120_001 })).toBeNull();
    expect(deadlineFromServer({ serverNow: '2026-12-07T07:06:00+10:00', target: '2026-12-07T07:05:59+10:00', requestStartedAt: 0, now: 0 })).toBeNull();
    expect(deadlineFromServer({ serverNow: 'nope', target: 'nope', requestStartedAt: 0, now: 0 })).toBeNull();
    expect(deadlineFromServer({ serverNow: null, target: '2026-12-07T07:06:00+10:00', requestStartedAt: 0, now: 0 })).toBeNull();
  });

  it('keeps the server clock ticking on monotonic time', () => {
    const clock = { serverMs: Date.parse('2026-12-07T07:04:00+10:00'), atMono: 500 };
    expect(serverNowMs(clock, 60_500)).toBe(clock.serverMs + 60_000);
    expect(serverNowMs(null, 1)).toBeNull();
  });
});

describe('timer hooks', () => {
  it('useCountdown counts down on monotonic time and fires once at the end', () => {
    vi.useFakeTimers({ toFake: ['setInterval', 'clearInterval', 'setTimeout', 'clearTimeout', 'performance'] });
    const onEnd = vi.fn();
    const end = performance.now() + 1_000;
    const { result } = renderHook(() => useCountdown(end, onEnd));
    expect(result.current).toBeGreaterThan(900);
    act(() => { vi.advanceTimersByTime(1_250); });
    expect(result.current).toBe(0);
    act(() => { vi.advanceTimersByTime(1_000); });
    expect(onEnd).toHaveBeenCalledTimes(1);
  });

  it('useIdle fires after the timeout, restarts on activity, and never later than the cap', () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'performance'] });
    const onIdle = vi.fn();
    const { rerender } = renderHook(({ key, cap }) => useIdle({ enabled: true, timeoutMs: 45_000, activityKey: key, onIdle, deadlineCap: cap }), {
      initialProps: { key: 1, cap: null as number | null },
    });
    act(() => { vi.advanceTimersByTime(40_000); });
    rerender({ key: 2, cap: null });
    act(() => { vi.advanceTimersByTime(40_000); });
    expect(onIdle).not.toHaveBeenCalled();
    act(() => { vi.advanceTimersByTime(5_000); });
    expect(onIdle).toHaveBeenCalledTimes(1);
    rerender({ key: 3, cap: performance.now() + 10_000 });
    act(() => { vi.advanceTimersByTime(10_000); });
    expect(onIdle).toHaveBeenCalledTimes(2);
  });

  it('useSleepGap reports a tick that arrives more than 2 s late', () => {
    vi.useFakeTimers({ toFake: ['setInterval', 'clearInterval', 'performance'] });
    const onGap = vi.fn();
    renderHook(() => useSleepGap(onGap));
    act(() => { vi.advanceTimersByTime(1_000); });
    expect(onGap).not.toHaveBeenCalled();
    // A paused tab: monotonic time jumps 30 s with no ticks in between.
    const now = performance.now();
    vi.spyOn(performance, 'now').mockReturnValue(now + 30_000);
    act(() => { vi.advanceTimersByTime(250); });
    expect(onGap).toHaveBeenCalledTimes(1);
    expect(onGap.mock.calls[0][0]).toBeGreaterThan(2_000);
  });
});
