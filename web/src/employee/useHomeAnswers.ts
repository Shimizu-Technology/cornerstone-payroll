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

/**
 * What Home's one line is built from. Both parts are read together and shown
 * together, so the line appears once; what was there stays until the new
 * answers are in. A read that fails for now changes nothing, and one that says
 * the part is gone takes it off Home. The copies are the ones the time clock
 * and My info use, so a change made there shows here at once.
 */
export function useHomeAnswers(): AskedSources {
  const { api, state: session, memory, reportError } = useReadySession();
  const linkId = session.link.id;
  const timesOn = useTimeChangesOn();
  const profileOn = session.info.features.profileRequests;
  const [timesKey, profileKey, readAtKey] = ['entry-changes', 'profile', 'home-answers-read-at'].map((key) => `${linkId}:${key}`);
  const [, redraw] = useState(0);

  useEffect(() => {
    if (!timesOn && !profileOn) return undefined;
    let startedAt = 0;
    let reading: AbortController | null = null;
    const refresh = async (): Promise<void> => {
      if (document.visibilityState === 'hidden') return;
      const readAt = (memory.get(readAtKey) as number | undefined) ?? 0;
      if (Date.now() - Math.max(readAt, startedAt) < HOME_ANSWERS_MAX_AGE_MS) return;
      startedAt = Date.now();
      reading?.abort();
      const { signal } = (reading = new AbortController());
      const parts = [
        ...(timesOn ? [{ key: timesKey, read: api.entryChanges(linkId, signal) }] : []),
        ...(profileOn ? [{ key: profileKey, read: api.profile(linkId, signal) }] : []),
      ];
      const results = await Promise.allSettled(parts.map((part) => part.read));
      if (signal.aborted) return;
      results.forEach((result, index) => {
        if (result.status === 'fulfilled') memory.set(parts[index].key, result.value);
        else if (!temporary(result.reason)) memory.delete(parts[index].key);
      });
      memory.set(readAtKey, Date.now());
      redraw((n) => n + 1);
      const ended = results.find((result) => result.status === 'rejected' && isSessionError(result.reason));
      if (ended?.status === 'rejected') reportError(ended.reason);
    };
    const onReturn = (): void => { void refresh(); };
    onReturn();
    window.addEventListener('focus', onReturn);
    document.addEventListener('visibilitychange', onReturn);
    return () => {
      reading?.abort();
      window.removeEventListener('focus', onReturn);
      document.removeEventListener('visibilitychange', onReturn);
    };
  }, [api, linkId, memory, profileKey, profileOn, readAtKey, reportError, timesKey, timesOn]);

  // Until Home's first read is in, a part another screen already read doesn't show on its own.
  const shown = <T,>(on: boolean, key: string): T | null => (on && memory.has(readAtKey) ? (memory.get(key) as T | undefined) ?? null : null);
  return { entryChanges: shown<EntryChangesState>(timesOn, timesKey), profile: shown<EmployeeProfile>(profileOn, profileKey) };
}
