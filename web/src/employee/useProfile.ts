import { useCallback, useEffect, useRef } from 'react';
import type { EmployeeProfile } from './contracts';
import { useReadySession } from './contexts';
import { isSessionError, useEmployeeData, type EmployeeData } from './useEmployeeData';

/**
 * The worker's contact details and their address request, for My info and the
 * W-4 (Home keeps the same copy fresh for its own line). A screen that opens on
 * a copy already read shows it at once and quietly reads it again, so an address
 * change decided meanwhile shows its answer; a failed recheck leaves the copy on screen.
 */
export function useProfile({ enabled }: { enabled: boolean }): EmployeeData<EmployeeProfile> {
  const { api, state: session, memory, reportError } = useReadySession();
  const linkId = session.link.id;
  const { state, reload, update: put } = useEmployeeData<EmployeeProfile>(enabled ? 'profile' : null, (client, id, signal) => client.profile(id, signal));
  const rechecking = useRef<AbortController | null>(null);

  useEffect(() => {
    if (!enabled || !memory.has(`${linkId}:profile`)) return undefined;
    const controller = new AbortController();
    rechecking.current = controller;
    api.profile(linkId, controller.signal).then(
      (fresh) => { if (!controller.signal.aborted) put(fresh); },
      (error: unknown) => { if (!controller.signal.aborted && isSessionError(error)) reportError(error); },
    );
    return () => controller.abort();
  }, [api, enabled, linkId, memory, put, reportError]);

  const update = useCallback((profile: EmployeeProfile) => {
    // A recheck that started before a save must not land late and put the old details back.
    rechecking.current?.abort();
    put(profile);
  }, [put]);
  return { state, reload, update };
}
