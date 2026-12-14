import { useCallback, useEffect, useRef, useState } from 'react';
import type { Paged } from '@/services/tax-practice';
import { taxWorkApi, type OperationAssignment } from '@/services/tax-practice-work';

export const ASSIGNMENTS_PER_PAGE = 200;

interface Loaded { items: OperationAssignment[]; page: number; total: number }

/**
 * Client assignments a page at a time, so assignments past the first page
 * are reached with "Load more" instead of silently left out. `reset` takes
 * the first page (or clears the list) and drops any "Load more" still in
 * flight, so a page for an older list never lands on the new one.
 */
export function useAssignmentPages(params: { active?: boolean } = {}) {
  const active = params.active;
  const [loaded, setLoaded] = useState<Loaded>();
  const [loadingMore, setLoadingMore] = useState(false);
  const request = useRef<AbortController | null>(null);

  const reset = useCallback((first?: Paged<OperationAssignment>) => {
    request.current?.abort();
    request.current = null;
    setLoadingMore(false);
    setLoaded(first && { items: first.items, page: first.page, total: first.total });
  }, []);

  useEffect(() => () => request.current?.abort(), []);

  /** A local change after a save or delete; totalChange keeps "Load more" honest. */
  const update = useCallback((change: (items: OperationAssignment[]) => OperationAssignment[], totalChange = 0) => {
    setLoaded((current) => current && { ...current, items: change(current.items), total: Math.max(0, current.total + totalChange) });
  }, []);

  const loadMore = useCallback((onError: (error: unknown) => void) => {
    if (!loaded || request.current) return;
    const controller = new AbortController();
    request.current = controller;
    setLoadingMore(true);
    taxWorkApi.listOperationAssignments({ active, page: loaded.page + 1, per_page: ASSIGNMENTS_PER_PAGE }, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        setLoaded((current) => {
          if (!current) return current;
          const seen = new Set(current.items.map((item) => item.id));
          const items = [...current.items, ...next.items.filter((item) => !seen.has(item.id))];
          // An empty page means the list shifted after a delete; stop offering more.
          return { items, page: next.page, total: next.items.length === 0 ? items.length : next.total };
        });
      })
      .catch((error: unknown) => { if (!controller.signal.aborted) onError(error); })
      .finally(() => {
        if (request.current !== controller) return;
        request.current = null;
        setLoadingMore(false);
      });
  }, [active, loaded]);

  const hasMore = Boolean(loaded && loaded.items.length < loaded.total);
  return { assignments: loaded?.items, total: loaded?.total ?? 0, hasMore, loadingMore, reset, loadMore, update };
}
