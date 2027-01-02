import { useCallback, useEffect, useRef, useState } from 'react';
import { trackedFetch } from '@/lib/tracked-fetch';
import { clearTab, practicePass, PRACTICE_OVER_EVENT, PRACTICE_STOP_EVENT, rememberStaffSite, type PracticeDetails } from './practice';

/** ended: the server refused the pass, or its time ran out. failed: the server couldn't be asked. */
export type PracticeProblem = 'ended' | 'failed';

export interface PracticeState {
  details: PracticeDetails | null;
  problem: PracticeProblem | null;
  stopping: boolean;
  stopFailed: boolean;
  /** Ends the session on the server, then leaves or says it ended. False when the server couldn't be told. */
  stop: () => Promise<boolean>;
  retry: () => void;
}

// The pass goes only to this address, never through a redirect or a cache.
function practiceRequest(base: string, method: 'GET' | 'DELETE', signal: AbortSignal): Promise<Response> {
  return trackedFetch(new URL(`${base.replace(/\/$/, '')}/auth/practice_session`, window.location.origin), {
    method, signal, cache: 'no-store', credentials: 'omit', redirect: 'error',
    headers: { Authorization: `Bearer ${practicePass ?? ''}` },
  });
}

/**
 * Loads this tab's practice session and ends it: on Stop, when its time runs out, or when the server says it's over.
 * leave goes back to where practicing started, or returns false when there is nowhere to go.
 */
export function usePractice(base: string, leave: (details: PracticeDetails | null) => boolean): PracticeState {
  const [details, setDetails] = useState<PracticeDetails | null>(null);
  const [problem, setProblem] = useState<PracticeProblem | null>(null);
  const [stopping, setStopping] = useState(false);
  const [stopFailed, setStopFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const loaded = useRef(false);
  const latest = useRef({ details, leave });
  useEffect(() => { latest.current = { details, leave }; }, [details, leave]);

  useEffect(() => {
    const abort = new AbortController();
    const timeout = window.setTimeout(() => {
      // Once it has loaded, a slow re-check leaves the person where they are.
      if (!loaded.current) setProblem('failed');
      abort.abort();
    }, 15_000);
    void (async () => {
      try {
        const response = await practiceRequest(base, 'GET', abort.signal);
        if (response.status === 401) { setProblem('ended'); return; }
        if (!response.ok) throw new Error('Practice session not loaded');
        const next = await response.json() as PracticeDetails;
        if (abort.signal.aborted) return;
        rememberStaffSite(next.staff_url);
        loaded.current = true;
        setDetails(next);
      } catch {
        if (!abort.signal.aborted && !loaded.current) setProblem('failed');
      } finally {
        window.clearTimeout(timeout);
      }
    })();
    return () => {
      abort.abort();
      window.clearTimeout(timeout);
    };
  }, [base, attempt]);

  const expiresAt = details?.expires_at;
  useEffect(() => {
    if (!expiresAt) return undefined;
    const timer = window.setTimeout(() => setProblem('ended'), Math.max(0, Date.parse(expiresAt) - Date.now()));
    return () => window.clearTimeout(timer);
  }, [expiresAt]);

  useEffect(() => {
    const over = (event: Event): void => {
      if ((event as CustomEvent<{ certain: boolean }>).detail.certain) setProblem('ended');
      else setAttempt((count) => count + 1);
    };
    window.addEventListener(PRACTICE_OVER_EVENT, over);
    return () => window.removeEventListener(PRACTICE_OVER_EVENT, over);
  }, []);

  const stop = useCallback(async (): Promise<boolean> => {
    setStopping(true);
    setStopFailed(false);
    try {
      const response = await practiceRequest(base, 'DELETE', AbortSignal.timeout(15_000));
      // 401: it was already over.
      if (!response.ok && response.status !== 401) throw new Error('Practice session not stopped');
      if (!latest.current.leave(latest.current.details)) {
        clearTab();
        setStopping(false);
        setProblem('ended');
      }
      return true;
    } catch {
      setStopFailed(true);
      setStopping(false);
      return false;
    }
  }, [base]);

  useEffect(() => {
    const onStop = (): void => { void stop(); };
    window.addEventListener(PRACTICE_STOP_EVENT, onStop);
    return () => window.removeEventListener(PRACTICE_STOP_EVENT, onStop);
  }, [stop]);

  const retry = useCallback(() => { setProblem(null); setAttempt((count) => count + 1); }, []);

  return { details: problem ? null : details, problem, stopping, stopFailed, stop, retry };
}
