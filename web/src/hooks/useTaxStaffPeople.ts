import { useEffect, useMemo, useState } from 'react';
import { taxPracticeApi, type TaxPersonReference, type TaxPracticeContext, type TaxReturnSummary } from '@/services/tax-practice';

function collectPeopleFromReturns(items: TaxReturnSummary[] | undefined): TaxPersonReference[] {
  const seen = new Map<number, string>();
  for (const item of items ?? []) {
    if (item.assigned_to?.id && !seen.has(item.assigned_to.id)) seen.set(item.assigned_to.id, item.assigned_to.name);
    if (item.reviewed_by?.id && !seen.has(item.reviewed_by.id)) seen.set(item.reviewed_by.id, item.reviewed_by.name);
  }
  return Array.from(seen.entries()).map(([id, name]) => ({ id, name }));
}

export interface UseTaxStaffPeopleOptions {
  /** Returns already loaded by the page; their preparers and reviewers stay pickable. */
  seedReturns?: TaxReturnSummary[];
  /** Skip the returns fallback even while `seedReturns` is still loading. */
  skipReturnsFetch?: boolean;
  /** Additional known person references (for example the currently open return's preparer/reviewer). */
  extras?: (TaxPersonReference | null | undefined)[];
}

/**
 * Resolves the firm's Tax staff so Preparer, Reviewer, and Send-for-review
 * pickers offer every colleague instead of only "Me". The list comes from
 * the Tax staff directory (/tax_practice/staff_members), which every Tax
 * staff role may read, tax_only included. People already on a return (or
 * passed as extras) stay in the list even after their grant ends, so a
 * picker never loses the current assignee. If the directory can't be read,
 * people seen on practice returns are the fallback.
 */
export function useTaxStaffPeople(
  context: TaxPracticeContext,
  options: UseTaxStaffPeopleOptions = {},
): TaxPersonReference[] {
  const { seedReturns, skipReturnsFetch = false, extras = [] } = options;
  const hasSeedReturns = Boolean(seedReturns);
  const [fetched, setFetched] = useState<TaxPersonReference[]>([]);

  useEffect(() => {
    const controller = new AbortController();
    const fromReturns = (): Promise<TaxPersonReference[]> => {
      if (skipReturnsFetch || hasSeedReturns || typeof taxPracticeApi?.listReturns !== 'function') return Promise.resolve([]);
      return Promise.resolve(taxPracticeApi.listReturns({ page: 1, per_page: 100 }, controller.signal))
        .then((page) => collectPeopleFromReturns(page?.items))
        .catch(() => []);
    };
    const directory = typeof taxPracticeApi?.listStaffMembers === 'function'
      ? Promise.resolve(taxPracticeApi.listStaffMembers(controller.signal))
        .then((members) => (Array.isArray(members) ? members : []).map(({ id, name }) => ({ id, name })))
        .catch(() => (controller.signal.aborted ? [] : fromReturns()))
      : fromReturns();

    directory
      .then((people) => {
        if (!controller.signal.aborted) setFetched(people);
      })
      .catch(() => undefined);

    return () => controller.abort();
  }, [context.organization_id, hasSeedReturns, skipReturnsFetch]);

  const extraKey = extras.map((person) => (person?.id ? `${person.id}:${person.name}` : '')).join('|');

  return useMemo(() => {
    const map = new Map<number, string>();
    for (const person of fetched) {
      if (person.id && person.name && !map.has(person.id)) map.set(person.id, person.name);
    }
    for (const person of collectPeopleFromReturns(seedReturns)) {
      if (person.id && person.name && !map.has(person.id)) map.set(person.id, person.name);
    }
    for (const person of extras) {
      if (person?.id && person.name && !map.has(person.id)) map.set(person.id, person.name);
    }
    return Array.from(map.entries())
      .map(([id, name]) => ({ id, name }))
      .sort((a, b) => a.name.localeCompare(b.name));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [fetched, seedReturns, extraKey]);
}
