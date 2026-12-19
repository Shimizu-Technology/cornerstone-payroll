import { useCallback, useEffect, useRef } from 'react';
import { useReadySession } from './contexts';
import { useEmployeeData, type DataState } from './useEmployeeData';
import type { EntryChangesState } from './entry-changes-contracts';

/** The worker's entry-change state, loaded beside the phone clock. */
export function useEntryChanges(enabled: boolean): {
  state: DataState<EntryChangesState>;
  /** Reads the list again in place: what is on screen stays until the new list arrives. */
  refresh: () => Promise<void>;
} {
  const { api, state: session } = useReadySession();
  const linkId = session.link.id;
  const { state, reload, update } = useEmployeeData<EntryChangesState>(
    enabled ? 'entry-changes' : null,
    (client, id, signal) => client.entryChanges(id, signal),
    { refreshOnEntry: true },
  );
  // Only the newest read counts, and none once the screen closes or the employer changes.
  // `update` also cancels the ordinary load if that is still running.
  const seqRef = useRef(0);
  useEffect(() => () => { seqRef.current += 1; }, [linkId, enabled]);
  const refresh = useCallback(async (): Promise<void> => {
    const seq = ++seqRef.current;
    try {
      const fresh = await api.entryChanges(linkId);
      if (seqRef.current === seq) update(fresh);
    } catch {
      // The ordinary load has the error handling: try again, or a session screen.
      if (seqRef.current === seq) reload();
    }
  }, [api, linkId, reload, update]);
  return { state, refresh };
}
