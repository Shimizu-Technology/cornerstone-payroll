import { useCallback, useEffect, useRef, useState, type Dispatch, type SetStateAction } from 'react';
import { order, scrollerOf, shownIn, type LiveShape } from '@/hooks/useLiveReturns';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxBoardCard, type TaxBoardLane, type TaxReturnsBoardData, type TaxReturnDetail, type TaxReturnSummary } from '@/services/tax-practice';

/** How a lane is named in the address and in requests. */
export const laneKey = (lane: { stage_id: number | null }): string => String(lane.stage_id ?? 'none');

/** The lane where most of this person's own work is, or else the first one with any return in it. */
export function startingLane(lanes: TaxBoardLane[]): TaxBoardLane | undefined {
  const own = lanes.reduce<TaxBoardLane | undefined>((most, lane) => (lane.waiting_on_me > (most?.waiting_on_me ?? 0) ? lane : most), undefined);
  return own ?? lanes.find((lane) => lane.total > 0) ?? lanes[0];
}

const cardShows = (card?: TaxBoardCard) => `${shownIn(card)}${card?.new_paper}${card?.days_in_stage}`;

/** The newest answer with every card left where it stands; what has to move waits. */
function updateBoardInPlace(current: TaxReturnsBoardData, next: TaxReturnsBoardData, pickingId?: number): { page: TaxReturnsBoardData; waiting: boolean } {
  const latest = new Map(next.lanes.flatMap((lane) => lane.returns.map((card) => [card.id, card])));
  const nextLanes = new Map(next.lanes.map((lane) => [laneKey(lane), lane]));
  let waiting = current.lanes.map(laneKey).join() !== next.lanes.map(laneKey).join();
  const lanes = current.lanes.map((lane) => {
    const now = nextLanes.get(laneKey(lane));
    const sameCards = now !== undefined && order(lane.returns) === order(now.returns);
    const returns = lane.returns.map((card) => {
      const newest = latest.get(card.id) ?? card;
      if (card.id !== pickingId) return newest;
      if (cardShows(card) !== cardShows(newest)) waiting = true;
      return card;
    });
    if (!sameCards) waiting = true;
    // A lane's count goes with its cards, so it only changes when they do.
    return sameCards ? { ...now, returns } : { ...lane, returns };
  });
  return { page: { ...next, lanes }, waiting };
}

const CARD = '[data-board-card]';

/** Where the cards in view are, so the first one still in its lane can go back to the same spot. */
function rememberBoardPlace(list: HTMLElement | null): (() => void) | null {
  if (!list) return null;
  const down = scrollerOf(list);
  const across = list.closest<HTMLElement>('[data-board-scroll]');
  if (down.scrollTop <= 0 && (across?.scrollLeft ?? 0) <= 0) return null;
  const atTop = down.scrollTop <= 0;
  const view = across?.getBoundingClientRect();
  const cards = Array.from(list.querySelectorAll<HTMLElement>(CARD))
    .map((card) => ({ key: card.dataset.boardCard, rect: card.getBoundingClientRect() }))
    .filter(({ rect }) => rect.height > 0 && rect.top >= Math.max(0, view?.top ?? 0) && rect.left >= Math.max(0, view?.left ?? 0));
  return () => {
    const shown = new Map(Array.from(list.querySelectorAll<HTMLElement>(CARD)).map((card) => [card.dataset.boardCard, card]));
    const same = cards.find(({ key }) => shown.has(key));
    const rect = same && shown.get(same.key)?.getBoundingClientRect();
    if (!same || !rect) return;
    if (!atTop) down.scrollTop += rect.top - same.rect.top;
    if (across) across.scrollLeft += rect.left - same.rect.left;
  };
}

export const BOARD_SHAPE: LiveShape<TaxReturnsBoardData> = {
  hasRows: (board) => board.lanes.some((lane) => lane.returns.length > 0),
  updateInPlace: updateBoardInPlace,
  rememberPlace: rememberBoardPlace,
};

export interface ReturnsBoard {
  board?: TaxReturnsBoardData;
  setBoard: Dispatch<SetStateAction<TaxReturnsBoardData | undefined>>;
  /** The filters the lanes on screen were read with. */
  loadedKey?: string;
  loading: boolean;
  error?: string;
  /** The lane more is being read for, and the one where that failed. */
  loadingLane?: string;
  failedLane?: string;
  showMore: (lane: TaxBoardLane) => void;
  /** Reads the same Board again. */
  read: (signal: AbortSignal) => Promise<TaxReturnsBoardData>;
  /** Puts a saved move on screen at once; the next read settles the order. */
  applyMove: (item: TaxReturnSummary, saved: TaxReturnDetail) => void;
  /** How many cards each lane was asked for, to come back to. */
  sizes: () => Record<string, number>;
}

/** The Board's data: every lane in one request, and more of one lane when asked. */
export function useReturnsBoard({ enabled, filterKey, attempt, startWith }: {
  enabled: boolean;
  /** The filters, as JSON. */
  filterKey: string;
  /** Goes up to read again. */
  attempt: number;
  /** The lane sizes to come back to, for these filters. */
  startWith?: Record<string, number>;
}): ReturnsBoard {
  const [board, setBoard] = useState<TaxReturnsBoardData>();
  const [loadedKey, setLoadedKey] = useState<string>();
  const [loading, setLoading] = useState(enabled);
  const [error, setError] = useState<string>();
  const [loadingLane, setLoadingLane] = useState<string>();
  const [failedLane, setFailedLane] = useState<string>();
  // What belongs to these filters only: how much of each lane to show, and the return just moved.
  const own = useRef<{ key: string; sizes: Record<string, number>; movedId?: number }>({ key: filterKey, sizes: startWith ?? {} });
  const more = useRef<AbortController | null>(null);

  const options = useCallback(() => {
    if (own.current.key !== filterKey) own.current = { key: filterKey, sizes: {} };
    return { show: own.current.sizes, first: own.current.movedId };
  }, [filterKey]);

  const read = useCallback((signal: AbortSignal) => taxPracticeApi.getReturnsBoard(
    JSON.parse(filterKey) as Parameters<typeof taxPracticeApi.getReturnsBoard>[0], { ...options(), refresh: true }, signal), [filterKey, options]);

  useEffect(() => {
    if (!enabled) {
      own.current = { key: '', sizes: {} };
      setBoard(undefined);
      setError(undefined);
      return undefined;
    }
    const controller = new AbortController();
    setLoading(true);
    setError(undefined);
    setFailedLane(undefined);
    taxPracticeApi.getReturnsBoard(JSON.parse(filterKey) as Parameters<typeof taxPracticeApi.getReturnsBoard>[0], options(), controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        setBoard(next);
        setLoadedKey(filterKey);
      })
      .catch((failure: unknown) => {
        if (controller.signal.aborted) return;
        setBoard(undefined);
        setError(failure instanceof ApiError && failure.status === 422
          ? 'One of the filters isn’t valid any more. Clear the filters and try again.'
          : 'The Board couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => {
      controller.abort();
      more.current?.abort();
      setLoadingLane(undefined);
    };
  }, [enabled, filterKey, attempt, options]);

  function showMore(lane: TaxBoardLane): void {
    if (!board || loadingLane) return;
    const key = laneKey(lane);
    const size = Math.min(Math.max(own.current.sizes[key] ?? 0, lane.returns.length) + board.perLane, board.maxPerLane);
    const controller = new AbortController();
    more.current = controller;
    setLoadingLane(key);
    setFailedLane(undefined);
    taxPracticeApi.getReturnsBoard(JSON.parse(filterKey) as Parameters<typeof taxPracticeApi.getReturnsBoard>[0],
      { show: { [key]: size }, lane: key, first: own.current.movedId }, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        own.current.sizes = { ...own.current.sizes, [key]: size };
        const found = next.lanes.find((entry) => laneKey(entry) === key);
        setBoard((current) => current && {
          ...current,
          lanes: current.lanes.map((entry) => {
            if (laneKey(entry) !== key) return entry;
            if (!found) return { ...entry, total: 0, returns: [] };
            // The cards already there stay in their order; the rest go below them.
            const byId = new Map(found.returns.map((card) => [card.id, card]));
            const kept = entry.returns.flatMap((card) => byId.get(card.id) ?? []);
            const keptIds = new Set(kept.map((card) => card.id));
            return { ...found, returns: [...kept, ...found.returns.filter((card) => !keptIds.has(card.id))] };
          }),
        });
      })
      .catch(() => { if (!controller.signal.aborted) setFailedLane(key); })
      .finally(() => { if (!controller.signal.aborted) setLoadingLane(undefined); });
  }

  function applyMove(item: TaxReturnSummary, saved: TaxReturnDetail): void {
    own.current.movedId = item.id;
    const card: TaxBoardCard = { ...item, stage: saved.stage, late: saved.late, next_step: saved.next_step, new_paper: false, days_in_stage: 0 };
    setBoard((current) => current && {
      ...current,
      lanes: current.lanes.map((lane) => {
        const without = lane.returns.filter((entry) => entry.id !== item.id);
        const left = without.length < lane.returns.length;
        const entered = lane.stage_id === (saved.stage?.id ?? null);
        if (!left && !entered) return lane;
        return { ...lane, total: lane.total - Number(left) + Number(entered), returns: entered ? [card, ...without] : without };
      }),
    });
  }

  return { board, setBoard, loadedKey, loading, error, loadingLane, failedLane, showMore, read, applyMove, sizes: () => own.current.sizes };
}
