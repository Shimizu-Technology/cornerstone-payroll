import { useCallback, useEffect, useLayoutEffect, useRef, useState, type Dispatch, type RefObject, type SetStateAction } from 'react';
import { useInUse } from '@/hooks/useInUse';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { ApiError } from '@/services/api';
import type { TaxReturnPage, TaxReturnSummary } from '@/services/tax-practice';

/** How often an open Returns list reads itself again. */
export const RETURNS_REFRESH_MS = 60_000;
const ROW = '[data-return-row]';

/** What a row shows, to tell a changed one from the same one read again. */
const shownIn = (row?: TaxReturnSummary) => JSON.stringify([row?.stage?.id, row?.assigned_to?.id, row?.next_step?.text, row?.due_on, row?.late]);
const order = (items: TaxReturnSummary[]) => items.map((item) => item.id).join(',');

/**
 * The newest answer, without moving anything: the same rows in the same order,
 * each with what it says now. The row whose picker is open keeps what it had,
 * and the total goes with the rows, so it only changes when they do.
 */
export function updateInPlace(current: TaxReturnPage, next: TaxReturnPage, pickingId?: number): { page: TaxReturnPage; waiting: boolean } {
  const latest = new Map(next.items.map((item) => [item.id, item]));
  const items = current.items.map((item) => (item.id === pickingId ? item : latest.get(item.id) ?? item));
  const picking = current.items.find((item) => item.id === pickingId);
  const sameRows = order(current.items) === order(next.items);
  const waiting = !sameRows || Boolean(picking && shownIn(picking) !== shownIn(latest.get(picking.id)));
  return { page: { ...next, page: current.page, total: sameRows ? next.total : current.total, items }, waiting };
}

/** The element that scrolls around this one: the page's own on a phone, the main column on a computer. */
function scrollerOf(element: HTMLElement): Element {
  for (let parent = element.parentElement; parent; parent = parent.parentElement) {
    if (/auto|scroll/.test(getComputedStyle(parent).overflowY) && parent.scrollHeight > parent.clientHeight) return parent;
  }
  return element.ownerDocument.scrollingElement ?? element.ownerDocument.documentElement;
}

interface Place { scroller: Element; rows: { id: string; top: number }[] }

/** Where each row in view is, so the first one still there afterwards can be put back in the same spot. */
function rememberPlace(list: HTMLElement | null): Place | null {
  if (!list) return null;
  const scroller = scrollerOf(list);
  // At the very top, stay at the top.
  if (scroller.scrollTop <= 0) return null;
  const rows = Array.from(list.querySelectorAll<HTMLElement>(ROW))
    .map((row) => ({ id: row.dataset.returnRow ?? '', rect: row.getBoundingClientRect() }))
    .filter(({ rect }) => rect.height > 0 && rect.top >= 0)
    .map(({ id, rect }) => ({ id, top: rect.top }));
  return rows.length > 0 ? { scroller, rows } : null;
}

function restorePlace(list: HTMLElement | null, place: Place): void {
  for (const { id, top } of place.rows) {
    const row = Array.from(list?.querySelectorAll<HTMLElement>(`[data-return-row="${id}"]`) ?? []).find((element) => element.getBoundingClientRect().height > 0);
    if (!row) continue;
    place.scroller.scrollTop += row.getBoundingClientRect().top - top;
    return;
  }
}

export interface UseLiveReturnsOptions {
  /** The rows on screen. */
  listRef: RefObject<HTMLElement | null>;
  result: TaxReturnPage | undefined;
  setResult: Dispatch<SetStateAction<TaxReturnPage | undefined>>;
  /** Reads the same list and page again. */
  read: (signal: AbortSignal) => Promise<TaxReturnPage>;
  /** Names the list and page; a different one starts over. */
  listKey: string;
  /** Loading, saving, a form open, or every return chosen: leave the list alone. */
  paused: boolean;
  /** Returns are chosen, so the list is in use whoever touches it. */
  choosing: boolean;
  /** The server refused the refresh, so what's shown may not be theirs to see: load the list again. */
  onRefused: () => void;
}

/**
 * Keeps an open Returns list current without moving it under anyone. While
 * nobody is using the rows a refresh shows at once, at the same place on the
 * page. While somebody is, rows change only where they stand, and the new
 * order waits until they're done or ask for it.
 */
export function useLiveReturns({ listRef, result, setResult, read, listKey, paused, choosing, onRefused }: UseLiveReturnsOptions): {
  /** A newer order is waiting. */
  waiting: boolean;
  /** The last check failed. */
  outOfDate: boolean;
  checking: boolean;
  showLatest: () => void;
  checkNow: () => void;
} {
  const loaded = result !== undefined;
  const touched = useInUse(listRef, loaded && result.items.length > 0);
  const inUse = touched || choosing;
  const [next, setNext] = useState<TaxReturnPage>();
  const [outOfDate, setOutOfDate] = useState(false);
  const place = useRef<Place | null>(null);
  const resultRef = useRef(result);
  const inUseRef = useRef(inUse);
  useLayoutEffect(() => {
    resultRef.current = result;
    inUseRef.current = inUse;
  });

  const show = useCallback((page: TaxReturnPage) => {
    place.current = rememberPlace(listRef.current);
    setNext(undefined);
    setResult(page);
  }, [listRef, setResult]);

  // Another list, or this one loaded again: what was waiting is old.
  useEffect(() => {
    if (!paused) return;
    setNext(undefined);
    setOutOfDate(false);
  }, [paused, listKey]);

  useEffect(() => {
    if (next && !inUse && !paused) show(next);
  }, [next, inUse, paused, show]);

  useLayoutEffect(() => {
    const kept = place.current;
    if (!kept) return undefined;
    place.current = null;
    restorePlace(listRef.current, kept);
    // Once more after the browser's own scroll anchoring has had its turn.
    const frame = requestAnimationFrame(() => restorePlace(listRef.current, kept));
    return () => cancelAnimationFrame(frame);
  }, [result, listRef]);

  const live = useLiveRefresh({
    intervalMs: RETURNS_REFRESH_MS,
    enabled: loaded,
    paused,
    resetKey: listKey,
    onRefresh: async (signal) => {
      const page = await read(signal);
      if (signal.aborted || !resultRef.current) return;
      setOutOfDate(false);
      if (!inUseRef.current) {
        show(page);
        return;
      }
      const picker = document.activeElement instanceof HTMLSelectElement ? document.activeElement.closest<HTMLElement>(ROW) : null;
      const update = updateInPlace(resultRef.current, page, picker ? Number(picker.dataset.returnRow) : undefined);
      setResult(update.page);
      setNext(update.waiting ? page : undefined);
    },
    onError: (error) => {
      if (error instanceof ApiError && [401, 403, 404, 422].includes(error.status)) onRefused();
      else setOutOfDate(true);
    },
  });

  const showLatest = useCallback(() => {
    if (!next) return;
    show(next);
    listRef.current?.focus({ preventScroll: true });
  }, [next, show, listRef]);

  return { waiting: next !== undefined, outOfDate, checking: live.isRefreshing, showLatest, checkNow: () => { void live.refreshNow(); } };
}
