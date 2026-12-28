import { useEffect, useRef, useState } from 'react';

/**
 * Live running durations ("In for 3h 12m", "12m on lunch") that move on screen between reads.
 *
 * Every duration is anchored to a server reading, never to the device's wall clock: a server
 * `elapsed_seconds` plus the monotonic time since that answer arrived, or a server time offset.
 * A phone set to the wrong time still shows the right number.
 */

/** Milliseconds from a clock that never jumps when the device time is changed. */
export function monotonicNowMs(): number {
  return typeof performance !== 'undefined' && typeof performance.now === 'function' ? performance.now() : Date.now();
}

export type LiveResolution = 'second' | 'minute';

/** A small margin so the re-render lands just after the boundary, never just before it. */
const BOUNDARY_SLACK_MS = 50;

/** How long until `seconds` next crosses a whole second or minute, so the display never lags. */
export function msUntilNextBoundary(seconds: number, resolution: LiveResolution): number {
  const stepMs = resolution === 'second' ? 1_000 : 60_000;
  if (!Number.isFinite(seconds)) return stepMs;
  const elapsedMs = Math.max(0, seconds * 1000);
  const intoStep = elapsedMs % stepMs;
  return stepMs - intoStep + BOUNDARY_SLACK_MS;
}

function documentHidden(): boolean {
  return typeof document !== 'undefined' && document.visibilityState === 'hidden';
}

/**
 * Re-renders the calling component each time `read()` crosses the next whole second or minute.
 * `read` returns the duration in seconds right now, or null when nothing is running (no timer).
 * The timer stops while the tab is hidden and re-reads the moment it is visible again.
 * Only the component that calls this re-renders, so put it on the small duration text.
 */
export function useLiveSeconds(read: () => number | null, resolution: LiveResolution = 'minute', ticking = true): number | null {
  const [, setTick] = useState(0);
  const value = read();
  const running = ticking && value !== null;

  // Rescheduled after every render, so a fresh reading (a poll) moves the next turnover with it.
  useEffect(() => {
    if (!running || value === null || documentHidden()) return undefined;
    const timer = setTimeout(() => setTick((n) => n + 1), msUntilNextBoundary(value, resolution));
    return () => clearTimeout(timer);
  });

  // Hidden: the render it causes sets no timer. Visible again: re-read at once.
  useEffect(() => {
    if (!running) return undefined;
    const onVisibility = () => setTick((n) => n + 1);
    document.addEventListener('visibilitychange', onVisibility);
    return () => document.removeEventListener('visibilitychange', onVisibility);
  }, [running]);

  return value;
}

/**
 * How far behind what is shown a fresh server reading may be and still count as request latency.
 * Anything further back is a real correction and shows at once.
 */
export const LIVE_REBASE_TOLERANCE_SECONDS = 15;

interface LiveElapsedOptions {
  /** Seconds the server reported at the moment its answer arrived, or null when nothing is running. */
  baseSeconds: number | null | undefined;
  /** `monotonicNowMs()` when that answer arrived. */
  baseAtMs: number;
  /** False holds the duration at `baseSeconds` (for example worked time during an unpaid lunch). Default true. */
  running?: boolean;
  /**
   * What this duration counts from: the shift and its clock-in time, or the break and its start.
   * A change (another shift, a new break, or a manager moving the start) starts it afresh.
   */
  identity: string;
  resolution?: LiveResolution;
}

/**
 * A server elapsed time that keeps counting between polls. A new poll rebases it; when the new
 * reading is a few seconds behind what is already shown (request latency), the shown value holds
 * until the clock catches up, so the number never steps backwards. A larger drop is a real
 * correction (a manager fixed the shift) and shows at once, as does any reading while held still.
 */
export function useLiveElapsedSeconds({ baseSeconds, baseAtMs, running = true, identity, resolution = 'minute' }: LiveElapsedOptions): number | null {
  const shownRef = useRef<{ identity: string; seconds: number } | null>(null);
  const value = useLiveSeconds(() => {
    if (baseSeconds == null || !Number.isFinite(baseSeconds)) return null;
    const drift = running ? Math.max(0, monotonicNowMs() - baseAtMs) / 1000 : 0;
    return Math.max(0, baseSeconds + drift);
  }, resolution, running);

  const last = shownRef.current;
  let shown = value;
  if (
    value !== null && running && last && last.identity === identity
    && value < last.seconds && last.seconds - value <= LIVE_REBASE_TOLERANCE_SECONDS
  ) {
    shown = last.seconds;
  }
  useEffect(() => {
    shownRef.current = shown === null ? null : { identity, seconds: shown };
  });
  return shown;
}
