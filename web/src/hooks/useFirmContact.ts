import { useEffect, useState } from 'react';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { firmContactApi, type FirmContact } from '@/services/firm-contact';

export interface FirmContactState {
  /** False until the answer for the open company is in, so nothing flashes "no number" first. */
  ready: boolean;
  /** The open company's own firm; null when it couldn't be read. */
  contact: FirmContact | null;
}

// One read per login and company for the life of the page.
const cache = new Map<string, Promise<FirmContact | null>>();

function read(key: string, companyId: number): Promise<FirmContact | null> {
  let pending = cache.get(key);
  if (!pending) {
    pending = Promise.resolve()
      .then(() => firmContactApi.get(companyId))
      .catch(() => null);
    cache.set(key, pending);
    // A failed read is tried again next time instead of being remembered.
    void pending.then((value) => { if (value === null) cache.delete(key); });
  }
  return pending;
}

/** Forget every answer: on sign-out and when another user signs in (AuthContext, beside the brand logo cache), and in tests. */
export function resetFirmContactCache(): void {
  cache.clear();
}

/**
 * Who a client calls or emails with a question: the firm that runs the
 * company open now, never another firm's. Staff screens get nothing.
 */
export function useFirmContact(): FirmContactState {
  const auth = useOptionalAuth();
  const { activeCompanyId } = useCompany();
  const userId = auth?.user?.id ?? null;
  const eligible = auth?.isClient === true && userId !== null && Boolean(activeCompanyId);
  const key = eligible ? `${userId}:${activeCompanyId}` : null;
  const [state, setState] = useState<{ key: string | null; contact: FirmContact | null }>({ key: null, contact: null });

  useEffect(() => {
    if (!key || !activeCompanyId) return;
    let active = true;
    void read(key, activeCompanyId).then((contact) => { if (active) setState({ key, contact }); });
    return () => { active = false; };
  }, [key, activeCompanyId]);

  if (!key) return { ready: true, contact: null };
  // An answer for another company never shows while this one loads.
  return state.key === key ? { ready: true, contact: state.contact } : { ready: false, contact: null };
}
