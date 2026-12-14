import { useCallback, useEffect, useRef, useState } from 'react';

const DEFAULT_MIN_REFOCUS_GAP_MS = 5_000;
const DEFAULT_MAX_BACKOFF_MS = 300_000;

export interface UseLiveRefreshOptions {
  /** Base polling interval in milliseconds while visible, online, enabled, and not paused. */
  intervalMs: number;
  /** Silent background refresh callback. Throw or reject on failure to trigger exponential backoff. */
  onRefresh: (signal: AbortSignal) => Promise<void> | void;
  /** Master toggle. When false, pending timers are cleared and no refreshes run. Default: true. */
  enabled?: boolean;
  /** Suppresses background ticks and refocus refreshes (e.g., while a modal/drawer is open or editing). Default: false. */
  paused?: boolean;
  /** Minimum elapsed ms between refreshes before visibility/focus/online triggers a silent catch-up refresh. Default: 5_000. */
  minRefocusGapMs?: number;
  /** Maximum backoff delay in ms after consecutive failures. Default: 300_000. */
  maxBackoffMs?: number;
  /** Changing this key cancels stale completions, resets error backoff, and restarts the polling schedule. */
  resetKey?: string | number | null;
  /** Optional observer for background refresh failures (failures remain silent by default). */
  onError?: (error: unknown) => void;
}

export interface UseLiveRefreshResult {
  /** Epoch milliseconds of the last completed refresh, or null before any refresh succeeds. */
  lastUpdatedAt: number | null;
  /** True only while a refresh managed by this hook is in flight. */
  isRefreshing: boolean;
  /** Triggers an immediate refresh, resetting error backoff. Shares the active promise if already in flight. */
  refreshNow: () => Promise<void>;
}

function isDocumentVisible(): boolean {
  return typeof document === 'undefined' || document.visibilityState === 'visible';
}

function isBrowserOnline(): boolean {
  return typeof navigator === 'undefined' || navigator.onLine !== false;
}

/**
 * Visibility-aware, non-overlapping silent polling hook for staff console views.
 *
 * - Schedules the next tick with `setTimeout` only after the previous refresh settles.
 * - Pauses timers when hidden, offline, disabled, or `paused` (e.g. open modal/drawer or unsaved edits).
 * - Triggers a throttled catch-up refresh when returning to visible/focused/online after `minRefocusGapMs`.
 * - Applies exponential backoff (`2^n`) up to `maxBackoffMs` on consecutive failures and resets on success or `refreshNow()`.
 * - Staff-console-only: do not import from `web/src/employee/` or `web/src/EmployeeApp.tsx`.
 */
export function useLiveRefresh({
  intervalMs,
  onRefresh,
  enabled = true,
  paused = false,
  minRefocusGapMs = DEFAULT_MIN_REFOCUS_GAP_MS,
  maxBackoffMs = DEFAULT_MAX_BACKOFF_MS,
  resetKey,
  onError,
}: UseLiveRefreshOptions): UseLiveRefreshResult {
  const [lastUpdatedAt, setLastUpdatedAt] = useState<number | null>(null);
  const [isRefreshing, setIsRefreshing] = useState(false);

  const onRefreshRef = useRef(onRefresh);
  const onErrorRef = useRef(onError);
  const enabledRef = useRef(enabled);
  const pausedRef = useRef(paused);
  const intervalMsRef = useRef(intervalMs);
  const minRefocusGapMsRef = useRef(minRefocusGapMs);
  const maxBackoffMsRef = useRef(maxBackoffMs);

  onRefreshRef.current = onRefresh;
  onErrorRef.current = onError;
  enabledRef.current = enabled;
  pausedRef.current = paused;
  intervalMsRef.current = intervalMs;
  minRefocusGapMsRef.current = minRefocusGapMs;
  maxBackoffMsRef.current = maxBackoffMs;

  const mountedRef = useRef(true);
  const generationRef = useRef(0);
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const abortControllerRef = useRef<AbortController | null>(null);
  const inFlightPromiseRef = useRef<Promise<void> | null>(null);
  const consecutiveErrorsRef = useRef(0);
  const lastAttemptAtRef = useRef<number>(Date.now());
  const prevResetKeyRef = useRef<string | number | null | undefined>(resetKey);

  const clearTimer = useCallback(() => {
    if (timerRef.current !== null) {
      clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  }, []);

  const currentDelayMs = useCallback((): number => {
    const base = intervalMsRef.current;
    const cap = Math.max(base, maxBackoffMsRef.current);
    const errors = consecutiveErrorsRef.current;
    if (errors <= 0) return base;
    return Math.min(cap, base * 2 ** errors);
  }, []);

  const runRefreshRef = useRef<(source: 'poll' | 'refocus' | 'manual') => Promise<void>>(async () => undefined);

  const scheduleTimer = useCallback((delayMs: number) => {
    clearTimer();
    if (
      !mountedRef.current
      || !enabledRef.current
      || pausedRef.current
      || !Number.isFinite(intervalMsRef.current)
      || intervalMsRef.current <= 0
    ) {
      return;
    }
    const scheduledGen = generationRef.current;
    timerRef.current = setTimeout(() => {
      timerRef.current = null;
      if (!mountedRef.current || scheduledGen !== generationRef.current) return;
      if (!enabledRef.current || pausedRef.current) return;
      if (!isDocumentVisible() || !isBrowserOnline()) {
        // Handles synthetic visibility/online toggles where no browser event was dispatched.
        scheduleTimer(currentDelayMs());
        return;
      }
      void runRefreshRef.current('poll');
    }, Math.max(0, delayMs));
  }, [clearTimer, currentDelayMs]);

  const scheduleNext = useCallback(() => {
    if (!mountedRef.current || !enabledRef.current || pausedRef.current) return;
    if (!isDocumentVisible() || !isBrowserOnline()) return;
    scheduleTimer(currentDelayMs());
  }, [currentDelayMs, scheduleTimer]);

  const runRefresh = useCallback((source: 'poll' | 'refocus' | 'manual'): Promise<void> => {
    if (!mountedRef.current || !enabledRef.current) {
      return Promise.resolve();
    }
    if (source !== 'manual' && (pausedRef.current || !isDocumentVisible() || !isBrowserOnline())) {
      return Promise.resolve();
    }
    if (inFlightPromiseRef.current) {
      return source === 'manual' ? inFlightPromiseRef.current : Promise.resolve();
    }

    clearTimer();
    if (source === 'manual') {
      consecutiveErrorsRef.current = 0;
    }

    const controller = new AbortController();
    abortControllerRef.current = controller;
    const reqGen = generationRef.current;
    lastAttemptAtRef.current = Date.now();
    setIsRefreshing(true);

    let run: Promise<void> | null = null;
    const execute = async (): Promise<void> => {
      try {
        await onRefreshRef.current(controller.signal);
        if (!mountedRef.current || reqGen !== generationRef.current || controller.signal.aborted) {
          return;
        }
        consecutiveErrorsRef.current = 0;
        const completedAt = Date.now();
        lastAttemptAtRef.current = completedAt;
        setLastUpdatedAt(completedAt);
      } catch (error) {
        if (!mountedRef.current || reqGen !== generationRef.current || controller.signal.aborted) {
          return;
        }
        consecutiveErrorsRef.current += 1;
        lastAttemptAtRef.current = Date.now();
        onErrorRef.current?.(error);
      } finally {
        if (abortControllerRef.current === controller) {
          abortControllerRef.current = null;
        }
        if (inFlightPromiseRef.current === run) {
          inFlightPromiseRef.current = null;
        }
        if (mountedRef.current && reqGen === generationRef.current) {
          setIsRefreshing(false);
          scheduleNext();
        }
      }
    };

    run = execute();
    inFlightPromiseRef.current = run;
    return run;
  }, [clearTimer, scheduleNext]);

  runRefreshRef.current = runRefresh;

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      generationRef.current += 1;
      clearTimer();
      abortControllerRef.current?.abort();
      abortControllerRef.current = null;
      inFlightPromiseRef.current = null;
    };
  }, [clearTimer]);

  useEffect(() => {
    if (prevResetKeyRef.current !== resetKey) {
      prevResetKeyRef.current = resetKey;
      consecutiveErrorsRef.current = 0;
      lastAttemptAtRef.current = Date.now();
    }

    setIsRefreshing(false);

    if (!enabled || paused || !Number.isFinite(intervalMs) || intervalMs <= 0) {
      return undefined;
    }

    const handleResume = () => {
      if (!mountedRef.current || !enabledRef.current || pausedRef.current) return;
      if (!isDocumentVisible() || !isBrowserOnline()) return;
      if (inFlightPromiseRef.current) return;

      const elapsed = Date.now() - lastAttemptAtRef.current;
      if (elapsed >= minRefocusGapMsRef.current) {
        void runRefresh('refocus');
      } else if (timerRef.current === null) {
        const remaining = Math.max(0, currentDelayMs() - Math.max(0, elapsed));
        scheduleTimer(remaining);
      }
    };

    const handleVisibilityChange = () => {
      if (!isDocumentVisible()) {
        clearTimer();
        return;
      }
      handleResume();
    };

    const handleOffline = () => {
      clearTimer();
    };

    scheduleNext();

    if (typeof document !== 'undefined') {
      document.addEventListener('visibilitychange', handleVisibilityChange);
    }
    if (typeof window !== 'undefined') {
      window.addEventListener('focus', handleResume);
      window.addEventListener('online', handleResume);
      window.addEventListener('offline', handleOffline);
    }

    return () => {
      generationRef.current += 1;
      clearTimer();
      abortControllerRef.current?.abort();
      abortControllerRef.current = null;
      inFlightPromiseRef.current = null;
      if (typeof document !== 'undefined') {
        document.removeEventListener('visibilitychange', handleVisibilityChange);
      }
      if (typeof window !== 'undefined') {
        window.removeEventListener('focus', handleResume);
        window.removeEventListener('online', handleResume);
        window.removeEventListener('offline', handleOffline);
      }
    };
  }, [
    enabled,
    paused,
    intervalMs,
    minRefocusGapMs,
    maxBackoffMs,
    resetKey,
    clearTimer,
    currentDelayMs,
    runRefresh,
    scheduleNext,
    scheduleTimer,
  ]);

  const refreshNow = useCallback((): Promise<void> => runRefresh('manual'), [runRefresh]);

  return { lastUpdatedAt, isRefreshing, refreshNow };
}
