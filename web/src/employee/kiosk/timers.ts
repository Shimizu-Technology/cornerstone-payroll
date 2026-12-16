// Time on the tablet comes from the server plus monotonic time (kiosk spec 7.1).
// The tablet's wall clock is never read for a deadline, so changing it can't
// stretch a session or move a countdown.

import { useEffect, useRef, useState } from 'react';

export const SLEEP_GAP_MS = 2_000;
export const TICK_MS = 250;

export function monotonicNow(): number {
  return performance.now();
}

/**
 * A server deadline as a monotonic instant. The whole round trip counts against
 * the lifetime: `requestStartedAt` is when the request left, since the server
 * may have issued the response at any point after it. Returns null for unusable
 * timestamps or a deadline that has already passed (the expired-on-arrival guard).
 */
export function deadlineFromServer(params: {
  serverNow: string | null | undefined;
  target: string | null | undefined;
  requestStartedAt: number;
  now?: number;
}): number | null {
  if (!params.serverNow || !params.target) return null;
  const issued = Date.parse(params.serverNow);
  const target = Date.parse(params.target);
  const lifetime = target - issued;
  if (!Number.isFinite(lifetime) || lifetime <= 0) return null;
  const deadline = params.requestStartedAt + lifetime;
  const now = params.now ?? monotonicNow();
  return deadline > now ? deadline : null;
}

/** The server's current time from one server timestamp and the monotonic instant it was read. */
export function serverNowMs(clock: { serverMs: number; atMono: number } | null, now: number = monotonicNow()): number | null {
  if (!clock) return null;
  return clock.serverMs + (now - clock.atMono);
}

/** Re-renders every `intervalMs` while enabled and returns monotonic now. */
export function useMonotonicTick(intervalMs = 1_000, enabled = true): number {
  const [now, setNow] = useState(() => monotonicNow());
  useEffect(() => {
    if (!enabled) return undefined;
    setNow(monotonicNow());
    const id = window.setInterval(() => setNow(monotonicNow()), intervalMs);
    return () => window.clearInterval(id);
  }, [intervalMs, enabled]);
  return now;
}

/** Remaining ms until a monotonic deadline built by deadlineFromServer, ticking; null without one. */
export function useServerDeadline(deadline: number | null, intervalMs = TICK_MS): number | null {
  const now = useMonotonicTick(intervalMs, deadline !== null);
  if (deadline === null) return null;
  return Math.max(0, deadline - now);
}

/** Remaining ms until a monotonic `end`, calling `onEnd` once when it passes. */
export function useCountdown(end: number | null, onEnd?: () => void, intervalMs = TICK_MS): number | null {
  const remaining = useServerDeadline(end, intervalMs);
  const onEndRef = useRef(onEnd);
  onEndRef.current = onEnd;
  const firedFor = useRef<number | null>(null);
  useEffect(() => {
    if (end === null || remaining === null || remaining > 0 || firedFor.current === end) return;
    firedFor.current = end;
    onEndRef.current?.();
  }, [end, remaining]);
  return remaining;
}

/**
 * Calls `onIdle` after `timeoutMs` without activity. Any change to `activityKey`
 * restarts it; `deadlineCap` (monotonic) brings it forward, so "Still here?"
 * always opens before the server session ends (4.13).
 */
export function useIdle(params: {
  enabled: boolean;
  timeoutMs: number;
  activityKey: unknown;
  onIdle: () => void;
  deadlineCap?: number | null;
}): void {
  const { enabled, timeoutMs, activityKey, deadlineCap } = params;
  const onIdleRef = useRef(params.onIdle);
  onIdleRef.current = params.onIdle;
  useEffect(() => {
    if (!enabled) return undefined;
    const now = monotonicNow();
    const base = now + timeoutMs;
    const due = deadlineCap != null ? Math.min(base, deadlineCap) : base;
    const id = window.setTimeout(() => onIdleRef.current(), Math.max(0, due - now));
    return () => window.clearTimeout(id);
  }, [enabled, timeoutMs, activityKey, deadlineCap]);
}

/**
 * A tick that arrives more than 2 s late means the tablet slept or the tab was
 * hidden (4.10). `onGap` gets the gap in ms; it also runs when the tab becomes
 * visible again, so a countdown that should have ended is never committed late.
 */
export function useSleepGap(
  onGap: (gapMs: number) => void,
  enabled = true,
  gapMs = SLEEP_GAP_MS,
  /** Kept at the time of the latest tick, so a one-shot timer can tell the tablet slept even if it fires before the tick. */
  lastTickRef?: { current: number },
): void {
  const onGapRef = useRef(onGap);
  onGapRef.current = onGap;
  useEffect(() => {
    if (!enabled) return undefined;
    let last = monotonicNow();
    if (lastTickRef) lastTickRef.current = last;
    const check = () => {
      const now = monotonicNow();
      const gap = now - last;
      last = now;
      if (gap > gapMs) onGapRef.current(gap);
      // After the handler: during it, the ref still shows when the tablet last ran.
      if (lastTickRef) lastTickRef.current = now;
    };
    const id = window.setInterval(check, TICK_MS);
    const onVisible = () => {
      if (document.visibilityState === 'visible') check();
    };
    document.addEventListener('visibilitychange', onVisible);
    return () => {
      window.clearInterval(id);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, [enabled, gapMs, lastTickRef]);
}
