import { useEffect, useMemo, useState } from 'react';
import { taxPracticeAdminApi } from '@/services/tax-practice-admin';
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
  /** Returns already loaded by the page, so the hook doesn't issue a duplicate returns request. */
  seedReturns?: TaxReturnSummary[];
  /** Skip fetching returns even while `seedReturns` is still loading. */
  skipReturnsFetch?: boolean;
  /** Additional known person references (for example the currently open return's preparer/reviewer). */
  extras?: (TaxPersonReference | null | undefined)[];
}

/**
 * Resolves known Tax Practice staff members so Preparer, Reviewer, and Send-for-review
 * pickers can offer colleagues instead of only "Me".
 * Uses active Tax staff grants when the signed-in user is a payroll-staff Tax admin
 * (falling back gracefully on 403) and merges people seen on practice returns so
 * non-admin preparers and tax-only staff also see their teammates.
 */
export function useTaxStaffPeople(
  context: TaxPracticeContext,
  options: UseTaxStaffPeopleOptions = {},
): TaxPersonReference[] {
  const { seedReturns, skipReturnsFetch = false, extras = [] } = options;
  const [fetched, setFetched] = useState<TaxPersonReference[]>([]);

  useEffect(() => {
    const controller = new AbortController();
    const promises: Promise<TaxPersonReference[]>[] = [];

    if (context.tax_role === 'admin' && typeof taxPracticeAdminApi?.grants === 'function') {
      promises.push(
        Promise.resolve(taxPracticeAdminApi.grants(context.organization_id, controller.signal))
          .then((grants) => (Array.isArray(grants) ? grants : [])
            .filter((grant) => grant.status === 'active' && !grant.revoked_at && grant.user_active !== false)
            .map((grant) => ({ id: grant.user_id, name: grant.user_name || grant.user_email || `Staff #${grant.user_id}` })))
          .catch(() => []),
      );
    }

    if (!skipReturnsFetch && !seedReturns && typeof taxPracticeApi?.listReturns === 'function') {
      promises.push(
        Promise.resolve(taxPracticeApi.listReturns({ page: 1, per_page: 100 }, controller.signal))
          .then((page) => collectPeopleFromReturns(page?.items))
          .catch(() => []),
      );
    }

    if (promises.length === 0) return () => controller.abort();

    Promise.all(promises)
      .then((groups) => {
        if (controller.signal.aborted) return;
        const map = new Map<number, string>();
        for (const group of groups) {
          for (const person of group) {
            if (person.id && person.name && !map.has(person.id)) map.set(person.id, person.name);
          }
        }
        setFetched(Array.from(map.entries()).map(([id, name]) => ({ id, name })));
      })
      .catch(() => undefined);

    return () => controller.abort();
  }, [context.organization_id, context.tax_role, seedReturns, skipReturnsFetch]);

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
