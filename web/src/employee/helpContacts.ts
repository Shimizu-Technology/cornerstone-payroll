// The company's Help contacts and the person a worker tells, shared by Help,
// the pay stub, Tax forms, the W-4 and My info (whoToTell.tsx shows them).
import { EmployeeApiError } from './api';
import type { EmployeeBrand } from './brand';
import type { HelpContact } from './contracts';
import { useBrand, useIsContractor } from './contexts';
import { useEmployeeData, type DataState } from './useEmployeeData';

/**
 * The company's Help contacts. A 404 means none yet (never "access ended").
 * Help reads them fresh on every visit; other screens reuse what's in session memory.
 */
export function useHelpContacts({ fresh = false }: { fresh?: boolean } = {}): { state: DataState<HelpContact[]>; reload: () => void } {
  const { state, reload } = useEmployeeData<HelpContact[]>('help-contacts', (api, linkId, signal) => api.helpContacts(linkId, signal)
    .catch((error: unknown) => {
      if (error instanceof EmployeeApiError && error.kind === 'not_found') return [];
      throw error;
    }), { refreshOnEntry: fresh, keepCachedWhileRefreshing: true });
  return { state, reload };
}

/** "Ana Cruz (Office manager)", or "your manager at Harbor Finch" (a contractor: "Harbor Finch") with no contacts. */
export function whoToTell(contacts: HelpContact[] | null, brand: EmployeeBrand, contractor: boolean): string {
  const first = contacts?.[0];
  if (first) return first.role ? `${first.name} (${first.role})` : first.name;
  if (contractor) return brand.isFallback ? 'the company' : brand.name;
  return brand.isFallback ? 'your manager' : `your manager at ${brand.name}`;
}

/** The person to tell, from the Help contacts once loaded; the fallback until then and when they can't load. */
export function useWhoToTell(): string {
  const brand = useBrand();
  const contractor = useIsContractor();
  const { state } = useHelpContacts();
  return whoToTell(state.status === 'ready' ? state.data : null, brand, contractor);
}

