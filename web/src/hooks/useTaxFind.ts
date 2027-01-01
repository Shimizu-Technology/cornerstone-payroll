import { useCallback, useEffect, useMemo, useState } from 'react';
import { hasTaxNumber } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxClientSummary, type TaxReturnSummary } from '@/services/tax-practice';

/** How many clients, and how many returns or letters, one search shows. */
export const TAX_FIND_LIMIT = 5;
const WAIT_MS = 250;
const MAX_QUERY = 100;
/** What every Tax search says instead of looking for a tax number. */
export const NO_TAX_NUMBERS = 'You can’t search by tax number. Use a name, phone or letter number.';

/**
 * Whether what was typed has a tax number in it. blocked is the answer now:
 * don't search for it. taxNumber waits for a pause before saying so, since a
 * phone number passes through nine digits on its way to ten.
 */
export function useTaxNumberCheck(typed: string, enabled = true): { blocked: boolean; taxNumber: boolean } {
  const blocked = enabled && hasTaxNumber(typed);
  const [pausedAt, setPausedAt] = useState<string>();
  useEffect(() => {
    if (!blocked) return undefined;
    const timer = globalThis.setTimeout(() => setPausedAt(typed), WAIT_MS);
    return () => globalThis.clearTimeout(timer);
  }, [blocked, typed]);
  return { blocked, taxNumber: blocked && pausedAt === typed };
}

interface TaxFindRequest { query: string; organization: number | undefined; userId: number }

export interface TaxFindAnswer {
  query: string;
  clients: TaxClientSummary[];
  returns: TaxReturnSummary[];
  failed?: boolean;
}

export interface UseTaxFindOptions {
  /** What was typed: a name in any order, a business, part of a phone number, or a letter number. */
  typed: string;
  enabled: boolean;
  organization: number | null | undefined;
  userId: number | undefined;
  /** Each client also comes with their open return and what it needs next (Tax Home). */
  withOpenReturn?: boolean;
}

/**
 * The one Tax search, shared by Find (⌘K) and Tax Home: the clients, returns
 * and letters that match what was typed. An answer only counts for the exact
 * search that asked for it, including its firm and login. Text with a tax
 * number in it is never sent: the search is part of a web address.
 */
export function useTaxFind({ typed, enabled, organization, userId, withOpenReturn = false }: UseTaxFindOptions): {
  /** Something was typed and the answer isn't here yet. */
  searching: boolean;
  /** What was typed has a tax number in it, so it wasn't searched for and can't be used to add someone. */
  taxNumber: boolean;
  answer: TaxFindAnswer | null;
  retry: () => void;
} {
  const query = typed.trim().slice(0, MAX_QUERY);
  const [attempt, setAttempt] = useState(0);
  const { blocked, taxNumber } = useTaxNumberCheck(typed, enabled);
  const request = useMemo<TaxFindRequest | null>(() => (
    enabled && !blocked && userId && query ? { query, organization: organization ?? undefined, userId } : null
    // A new attempt is a new request, so a failed answer doesn't stay.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  ), [enabled, blocked, organization, query, userId, attempt]);
  const [found, setFound] = useState<{ request: TaxFindRequest; answer: TaxFindAnswer }>();

  useEffect(() => {
    if (!request) return;
    const controller = new AbortController();
    const timer = globalThis.setTimeout(() => {
      const q = request.query;
      Promise.all([
        taxPracticeApi.listClients({ q, archived: 'all', per_page: TAX_FIND_LIMIT, ...(withOpenReturn ? { with_open_return: true } : {}) }, controller.signal),
        taxPracticeApi.listReturns({ q, state: 'all', per_page: TAX_FIND_LIMIT }, controller.signal),
      ]).then(([clients, returns]) => {
        if (controller.signal.aborted) return;
        setFound({
          request,
          answer: { query: q, clients: clients.items.slice(0, TAX_FIND_LIMIT), returns: returns.items.slice(0, TAX_FIND_LIMIT) },
        });
      }).catch(() => {
        if (!controller.signal.aborted) setFound({ request, answer: { query: q, clients: [], returns: [], failed: true } });
      });
    }, WAIT_MS);
    return () => {
      globalThis.clearTimeout(timer);
      controller.abort();
    };
  }, [request, withOpenReturn]);

  const answer = request && found?.request === request ? found.answer : null;
  const retry = useCallback(() => setAttempt((value) => value + 1), []);
  return { searching: blocked ? !taxNumber : Boolean(request && !answer), taxNumber, answer, retry };
}
