import { useEffect, useState } from 'react';
import { EmployeeApiError } from './api';
import type { AskedSources } from './askedFor';
import type { EmployeeProfile } from './contracts';
import { useReadySession } from './contexts';
import type { EntryChangesState } from './entry-changes-contracts';
import { isSessionError } from './useEmployeeData';

/** Coming back to Home, or to the app, reads the answers again once they are this old. The server logs each read. */
export const HOME_ANSWERS_MAX_AGE_MS = 60_000;

/** Time changes go with the phone clock. Closed in a support view, and nothing to read for a former job. */
export function useTimeChangesOn(): boolean {
  const { state: session, isFormer, isViewOnly } = useReadySession();
  return session.info.features.phoneClock === true && !isFormer && !isViewOnly;
}

/** The connection or the server failed. Anything else said this part is closed to them now. */
function temporary(error: unknown): boolean {
  return !(error instanceof EmployeeApiError) || ['offline', 'network', 'rate_limited', 'server'].includes(error.kind);
}

/** One try at reading Home's answers, shared by every visit to Home for this employer. */
interface Attempt {
  startedAt: number;
  /** Already on Home, or replaced by a newer copy. */
  landed: boolean;
  controller: AbortController;
  /** Each part, with the copy there was when the read began. */
  parts: { key: string; before: unknown }[];
  results: Promise<PromiseSettledResult<unknown>[]>;
  /** The same answers, once they are in. */
  settled: PromiseSettledResult<unknown>[] | null;
}

/**
 * What Home's one line is built from. Both parts are read together and shown
 * together, so the line appears once; what was there stays until the new
 * answers are in. A read that fails for now changes nothing, and one that says
 * the part is gone takes it off Home. The copies are the ones the time clock
 * and My info use, so a change made there shows here at once.
 *
 * Leaving Home doesn't stop a read, and coming back picks up the same one, so
 * there is one try a minute at most. Its answers land only while Home is open,
 * and never over a copy another screen read or saved since it began.
 */
export function useHomeAnswers(): AskedSources {
  const { api, state: session, memory, reportError } = useReadySession();
  const linkId = session.link.id;
  const timesOn = useTimeChangesOn();
  const profileOn = session.info.features.profileRequests;
  const [timesKey, profileKey, attemptKey, readyKey] = ['entry-changes', 'profile', 'home-answers-attempt', 'home-answers-ready'].map((key) => `${linkId}:${key}`);
  const [, redraw] = useState(0);

  useEffect(() => {
    if (!timesOn && !profileOn) return undefined;
    let here = true;

    const start = (): Attempt => {
      const controller = new AbortController();
      const reads = [
        ...(timesOn ? [{ key: timesKey, read: api.entryChanges(linkId, controller.signal) }] : []),
        ...(profileOn ? [{ key: profileKey, read: api.profile(linkId, controller.signal) }] : []),
      ];
      const attempt: Attempt = {
        startedAt: Date.now(),
        landed: false,
        controller,
        parts: reads.map(({ key }) => ({ key, before: memory.get(key) })),
        results: Promise.allSettled<unknown>(reads.map(({ read }) => read)),
        settled: null,
      };
      void attempt.results.then((results) => { attempt.settled = results; });
      return attempt;
    };

    const put = (attempt: Attempt, results: PromiseSettledResult<unknown>[]): void => {
      if (!here || attempt.landed || memory.get(attemptKey) !== attempt) return;
      attempt.landed = true;
      results.forEach((result, index) => {
        const { key, before } = attempt.parts[index];
        if (memory.has(key) && memory.get(key) !== before) return;
        if (result.status === 'fulfilled') memory.set(key, result.value);
        else if (!temporary(result.reason)) memory.delete(key);
      });
      memory.set(readyKey, true);
      redraw((n) => n + 1);
      const ended = results.find((result) => result.status === 'rejected' && isSessionError(result.reason));
      if (ended?.status === 'rejected') reportError(ended.reason);
    };

    const land = async (attempt: Attempt): Promise<void> => { put(attempt, await attempt.results); };

    const refresh = (): void => {
      if (document.visibilityState === 'hidden') return;
      let attempt = memory.get(attemptKey) as Attempt | undefined;
      if (!attempt || Date.now() - attempt.startedAt >= HOME_ANSWERS_MAX_AGE_MS) {
        // Answers that came in while Home was closed go up first, so a failed new read can't lose them.
        if (attempt?.settled) put(attempt, attempt.settled);
        else attempt?.controller.abort();
        attempt = start();
        memory.set(attemptKey, attempt);
      }
      if (!attempt.landed) void land(attempt);
    };
    refresh();
    window.addEventListener('focus', refresh);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      here = false;
      window.removeEventListener('focus', refresh);
      document.removeEventListener('visibilitychange', refresh);
    };
  }, [api, attemptKey, linkId, memory, profileKey, profileOn, readyKey, reportError, timesKey, timesOn]);

  // Until Home's first read is in, a part another screen already read doesn't show on its own.
  const shown = <T,>(on: boolean, key: string): T | null => (on && memory.has(readyKey) ? (memory.get(key) as T | undefined) ?? null : null);
  return { entryChanges: shown<EntryChangesState>(timesOn, timesKey), profile: shown<EmployeeProfile>(profileOn, profileKey) };
}
