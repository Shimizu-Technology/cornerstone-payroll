import { useEmployeeData, type DataState } from './useEmployeeData';
import type { EntryChangesState } from './entry-changes-contracts';

/** The worker's entry-change state, loaded beside the phone clock. */
export function useEntryChanges(enabled: boolean): {
  state: DataState<EntryChangesState>;
  reload: () => void;
} {
  const { state, reload } = useEmployeeData<EntryChangesState>(
    enabled ? 'entry-changes' : null,
    (client, id, signal) => client.entryChanges(id, signal),
    { refreshOnEntry: true },
  );
  return { state, reload };
}
