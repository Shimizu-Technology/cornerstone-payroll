import { useCallback, useEffect, useState } from 'react';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { subscribeTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { ApiError } from '@/services/api';
import type { WhosWorkingBoardData } from '@/services/timekeeping-today';

export const WHOS_WORKING_REFRESH_MS = 15_000;

export interface UseWhosWorkingResult {
  data: WhosWorkingBoardData | null;
  /** The latest refresh failed. `data` still holds the last good answer, if there was one. */
  failed: boolean;
  /** The phone clock is off, or this person can't see the team here: show nothing. */
  unavailable: boolean;
  refresh: () => Promise<void>;
}

/**
 * Who's clocked in, kept fresh every 15 seconds while the page is visible and right after a punch
 * made in this browser. Mount it under a key per company so one company's names never show for another.
 */
export function useWhosWorking(load: () => Promise<WhosWorkingBoardData>): UseWhosWorkingResult {
  const [data, setData] = useState<WhosWorkingBoardData | null>(null);
  const [failed, setFailed] = useState(false);
  const [unavailable, setUnavailable] = useState(false);

  const { refreshNow } = useLiveRefresh({
    intervalMs: WHOS_WORKING_REFRESH_MS,
    enabled: !unavailable,
    onRefresh: async (signal) => {
      const next = await load();
      if (signal.aborted) return;
      // This board is an extra on the review page, so an answer it can't read must never take the page down.
      if (!Array.isArray(next?.working) || !Array.isArray(next.scheduled_not_clocked_in)) throw new Error("Unreadable who's working answer");
      setData(next);
      setFailed(false);
    },
    onError: (error) => {
      if (error instanceof ApiError && (error.status === 403 || error.status === 404)) {
        setData(null);
        setUnavailable(true);
      } else {
        setFailed(true);
      }
    },
  });

  useEffect(() => { void refreshNow(); }, [refreshNow]);
  useEffect(() => subscribeTimekeepingLiveChange(() => { void refreshNow(); }), [refreshNow]);

  const refresh = useCallback(() => refreshNow(), [refreshNow]);
  return { data, failed, unavailable, refresh };
}
