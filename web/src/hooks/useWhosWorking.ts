import { useCallback, useEffect, useRef, useState } from 'react';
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
 * made in this browser. Raise `refreshToken` to ask for it again. Mount it under a key per company so one company's names never show for another.
 */
export function useWhosWorking(load: () => Promise<WhosWorkingBoardData>, refreshToken = 0): UseWhosWorkingResult {
  const [data, setData] = useState<WhosWorkingBoardData | null>(null);
  const [failed, setFailed] = useState(false);
  const [unavailable, setUnavailable] = useState(false);
  const inFlightRef = useRef<AbortSignal | null>(null);
  const seenTokenRef = useRef(refreshToken);

  const { refreshNow } = useLiveRefresh({
    intervalMs: WHOS_WORKING_REFRESH_MS,
    enabled: !unavailable,
    onRefresh: async (signal) => {
      inFlightRef.current = signal;
      const next = await load().finally(() => {
        if (inFlightRef.current === signal) inFlightRef.current = null;
      });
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

  // A request already on its way may have been answered before the change, so wait for it and ask once more.
  const refresh = useCallback(async () => {
    if (inFlightRef.current && !inFlightRef.current.aborted) await refreshNow();
    await refreshNow();
  }, [refreshNow]);

  useEffect(() => subscribeTimekeepingLiveChange(() => { void refresh(); }), [refresh]);
  useEffect(() => {
    if (seenTokenRef.current === refreshToken) return;
    seenTokenRef.current = refreshToken;
    void refresh();
  }, [refresh, refreshToken]);

  return { data, failed, unavailable, refresh };
}
