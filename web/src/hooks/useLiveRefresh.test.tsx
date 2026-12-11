// @vitest-environment jsdom
import { act, cleanup, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useLiveRefresh } from './useLiveRefresh';

function setVisibility(state: DocumentVisibilityState): void {
  Object.defineProperty(document, 'visibilityState', {
    configurable: true,
    get: () => state,
  });
}

function setOnline(online: boolean): void {
  Object.defineProperty(navigator, 'onLine', {
    configurable: true,
    get: () => online,
  });
}

async function advance(ms: number): Promise<void> {
  await act(async () => {
    await vi.advanceTimersByTimeAsync(ms);
  });
}

function deferred<T = void>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

describe('useLiveRefresh', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-12-11T10:00:00Z'));
    setVisibility('visible');
    setOnline(true);
  });

  afterEach(() => {
    cleanup();
    setVisibility('visible');
    setOnline(true);
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it('polls on the configured interval and updates lastUpdatedAt and isRefreshing', async () => {
    const first = deferred();
    const onRefresh = vi.fn().mockImplementationOnce(() => first.promise).mockResolvedValue(undefined);

    const { result } = renderHook(() => useLiveRefresh({ intervalMs: 30_000, onRefresh }));

    expect(result.current.lastUpdatedAt).toBeNull();
    expect(result.current.isRefreshing).toBe(false);

    await advance(29_999);
    expect(onRefresh).not.toHaveBeenCalled();

    await advance(1);
    expect(onRefresh).toHaveBeenCalledTimes(1);
    expect(result.current.isRefreshing).toBe(true);
    expect(result.current.lastUpdatedAt).toBeNull();

    await act(async () => {
      first.resolve();
      await first.promise;
    });

    expect(result.current.isRefreshing).toBe(false);
    expect(result.current.lastUpdatedAt).toBe(Date.now());

    await advance(30_000);
    expect(onRefresh).toHaveBeenCalledTimes(2);
  });

  it('never overlaps requests while a refresh promise is still pending', async () => {
    const slow = deferred();
    const onRefresh = vi.fn().mockImplementationOnce(() => slow.promise).mockResolvedValue(undefined);

    renderHook(() => useLiveRefresh({ intervalMs: 10_000, onRefresh }));

    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Advance well past multiple intervals while first request is still pending.
    await advance(45_000);
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Focus/online bursts while in flight must also not overlap.
    await act(async () => {
      window.dispatchEvent(new Event('focus'));
      window.dispatchEvent(new Event('online'));
    });
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Resolve slow request; next tick schedules *after* completion (10s later).
    await act(async () => {
      slow.resolve();
      await slow.promise;
    });

    await advance(9_999);
    expect(onRefresh).toHaveBeenCalledTimes(1);

    await advance(1);
    expect(onRefresh).toHaveBeenCalledTimes(2);
  });

  it('pauses when hidden and throttles refocus refreshes with minRefocusGapMs', async () => {
    const onRefresh = vi.fn().mockResolvedValue(undefined);

    renderHook(() => useLiveRefresh({ intervalMs: 30_000, minRefocusGapMs: 5_000, onRefresh }));

    // Hide tab after 2s; return after 1s (total 3s < 5s gap) -> no immediate refresh.
    await advance(2_000);
    act(() => {
      setVisibility('hidden');
      document.dispatchEvent(new Event('visibilitychange'));
    });

    await advance(1_000);
    act(() => {
      setVisibility('visible');
      document.dispatchEvent(new Event('visibilitychange'));
      window.dispatchEvent(new Event('focus'));
    });
    expect(onRefresh).not.toHaveBeenCalled();

    // Hide again for 10s (beyond minRefocusGapMs) -> single catch-up refresh on return.
    act(() => {
      setVisibility('hidden');
      document.dispatchEvent(new Event('visibilitychange'));
    });
    await advance(60_000);
    expect(onRefresh).not.toHaveBeenCalled();

    await act(async () => {
      setVisibility('visible');
      document.dispatchEvent(new Event('visibilitychange'));
      // Rapid focus right behind visibilitychange should not trigger a duplicate call.
      window.dispatchEvent(new Event('focus'));
    });
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Rapid alt-tab within 2s should be throttled.
    await advance(2_000);
    await act(async () => {
      setVisibility('hidden');
      document.dispatchEvent(new Event('visibilitychange'));
      setVisibility('visible');
      document.dispatchEvent(new Event('visibilitychange'));
      window.dispatchEvent(new Event('focus'));
    });
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Normal schedule still resumes after the throttled refocus.
    await advance(28_000);
    expect(onRefresh).toHaveBeenCalledTimes(2);
  });

  it('suppresses background polling and refocus refreshes while paused and resumes cleanly', async () => {
    const pending = deferred();
    let capturedSignal: AbortSignal | undefined;
    const onRefresh = vi.fn((signal: AbortSignal) => {
      capturedSignal = signal;
      return onRefresh.mock.calls.length === 1 ? pending.promise : Promise.resolve();
    });

    const { result, rerender } = renderHook(
      ({ paused }) => useLiveRefresh({ intervalMs: 15_000, paused, onRefresh }),
      { initialProps: { paused: false } },
    );

    // Start first request at 15s, then pause while it is still in flight.
    await advance(15_000);
    expect(onRefresh).toHaveBeenCalledTimes(1);
    expect(result.current.isRefreshing).toBe(true);
    expect(capturedSignal?.aborted).toBe(false);

    rerender({ paused: true });
    expect(capturedSignal?.aborted).toBe(true);
    expect(result.current.isRefreshing).toBe(false);

    // Stale completion after pausing must not update lastUpdatedAt or schedule ticks.
    await act(async () => {
      pending.resolve();
      await pending.promise;
    });
    expect(result.current.lastUpdatedAt).toBeNull();

    await advance(60_000);
    await act(async () => {
      window.dispatchEvent(new Event('focus'));
      document.dispatchEvent(new Event('visibilitychange'));
    });
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Unpausing schedules the next tick cleanly without an immediate duplicate burst.
    rerender({ paused: false });
    expect(onRefresh).toHaveBeenCalledTimes(1);

    await advance(15_000);
    expect(onRefresh).toHaveBeenCalledTimes(2);
    expect(result.current.lastUpdatedAt).toBe(Date.now());
  });

  it('pauses while offline and refreshes when coming back online after minRefocusGapMs', async () => {
    const onRefresh = vi.fn().mockResolvedValue(undefined);

    renderHook(() => useLiveRefresh({ intervalMs: 30_000, minRefocusGapMs: 5_000, onRefresh }));

    act(() => {
      setOnline(false);
      window.dispatchEvent(new Event('offline'));
    });

    await advance(90_000);
    expect(onRefresh).not.toHaveBeenCalled();

    await act(async () => {
      setOnline(true);
      window.dispatchEvent(new Event('online'));
    });
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Regular schedule continues once online.
    await advance(30_000);
    expect(onRefresh).toHaveBeenCalledTimes(2);
  });

  it('applies exponential backoff up to maxBackoffMs on consecutive errors and resets on recovery', async () => {
    const onError = vi.fn();
    const onRefresh = vi.fn()
      .mockRejectedValueOnce(new Error('fail 1'))
      .mockRejectedValueOnce(new Error('fail 2'))
      .mockRejectedValueOnce(new Error('fail 3'))
      .mockResolvedValue(undefined);

    const { result } = renderHook(() => useLiveRefresh({
      intervalMs: 10_000,
      maxBackoffMs: 35_000,
      onRefresh,
      onError,
    }));

    // 1st attempt at 10s fails -> next delay 20s (2x)
    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(1);
    expect(onError).toHaveBeenCalledTimes(1);
    expect(result.current.lastUpdatedAt).toBeNull();

    await advance(19_999);
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // 2nd attempt at +20s fails -> next delay min(35s, 40s) = 35s
    await advance(1);
    expect(onRefresh).toHaveBeenCalledTimes(2);
    expect(onError).toHaveBeenCalledTimes(2);

    await advance(34_999);
    expect(onRefresh).toHaveBeenCalledTimes(2);

    // 3rd attempt at +35s fails -> still capped at 35s
    await advance(1);
    expect(onRefresh).toHaveBeenCalledTimes(3);
    expect(onError).toHaveBeenCalledTimes(3);

    // 4th attempt at +35s succeeds -> resets backoff to 10s
    await advance(35_000);
    expect(onRefresh).toHaveBeenCalledTimes(4);
    expect(result.current.lastUpdatedAt).toBe(Date.now());

    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(5);
  });

  it('resets backoff on manual refreshNow and does not overlap concurrent calls', async () => {
    const manualDeferred = deferred();
    const onRefresh = vi.fn()
      .mockRejectedValueOnce(new Error('transient'))
      .mockImplementationOnce(() => manualDeferred.promise)
      .mockResolvedValue(undefined);

    const { result } = renderHook(() => useLiveRefresh({ intervalMs: 10_000, onRefresh }));

    // Trigger failure so backoff moves to 20s.
    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Call refreshNow twice concurrently -> only one call starts.
    let p1!: Promise<void>;
    let p2!: Promise<void>;
    act(() => {
      p1 = result.current.refreshNow();
      p2 = result.current.refreshNow();
    });
    expect(onRefresh).toHaveBeenCalledTimes(2);
    expect(result.current.isRefreshing).toBe(true);

    await act(async () => {
      manualDeferred.resolve();
      await Promise.all([p1, p2]);
    });

    expect(result.current.isRefreshing).toBe(false);
    expect(result.current.lastUpdatedAt).toBe(Date.now());

    // Backoff reset to base 10s.
    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(3);
  });

  it('ignores stale completions when resetKey changes and cleans up on unmount', async () => {
    const stale = deferred();
    let firstSignal: AbortSignal | undefined;
    const onRefresh = vi.fn((signal: AbortSignal) => {
      if (!firstSignal) {
        firstSignal = signal;
        return stale.promise;
      }
      return Promise.resolve();
    });

    const { result, rerender, unmount } = renderHook(
      ({ resetKey }) => useLiveRefresh({ intervalMs: 10_000, resetKey, onRefresh }),
      { initialProps: { resetKey: 'company-1' } },
    );

    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(1);

    // Switch context before stale request finishes.
    rerender({ resetKey: 'company-2' });
    expect(firstSignal?.aborted).toBe(true);

    await act(async () => {
      stale.resolve();
      await stale.promise;
    });
    expect(result.current.lastUpdatedAt).toBeNull();

    // New context polls cleanly after 10s.
    await advance(10_000);
    expect(onRefresh).toHaveBeenCalledTimes(2);
    expect(result.current.lastUpdatedAt).toBe(Date.now());

    // Unmount stops all future timers and ignores focus/visibility/online events.
    unmount();
    await advance(60_000);
    act(() => {
      window.dispatchEvent(new Event('focus'));
      window.dispatchEvent(new Event('online'));
      document.dispatchEvent(new Event('visibilitychange'));
    });
    expect(onRefresh).toHaveBeenCalledTimes(2);
  });

  it('does nothing when enabled is false', async () => {
    const onRefresh = vi.fn().mockResolvedValue(undefined);
    const { result } = renderHook(() => useLiveRefresh({ intervalMs: 5_000, enabled: false, onRefresh }));

    await advance(30_000);
    await act(async () => {
      window.dispatchEvent(new Event('focus'));
      await result.current.refreshNow();
    });
    expect(onRefresh).not.toHaveBeenCalled();
  });
});
