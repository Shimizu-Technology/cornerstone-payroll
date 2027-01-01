import { useCallback, useEffect, useRef, useState } from 'react';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';

/** To the microsecond when the server sends it, so two saves in one second still have an order. */
const versionOf = (record: TaxReturnDetail): string => record.review?.expected_updated_at ?? record.updated_at ?? '';

/** An answer written before what the page already shows, such as a slow save that lands after a quicker one. */
function isOlder(next: TaxReturnDetail, current: TaxReturnDetail): boolean {
  const [nextVersion, currentVersion] = [versionOf(next), versionOf(current)];
  return nextVersion.length === currentVersion.length && nextVersion < currentVersion;
}

/**
 * The newer return with the paper count kept here. Where the two differ, what
 * shows isn't what the newer version names, so it keeps the older name and
 * the page's next look gets the whole return.
 */
function withCountOf(current: TaxReturnDetail, next: TaxReturnDetail): TaxReturnDetail {
  const count = current.document_count ?? next.document_count;
  return count === next.document_count ? next : { ...next, document_count: count, version: current.version };
}

export interface TaxReturnRecordState {
  /** Only ever the return asked for, so nothing from the last one shows while the next one loads. */
  taxReturn?: TaxReturnDetail;
  loadError?: { message: string; missing: boolean };
  /** Loads the return again, and says so if that fails. */
  reload: () => void;
  /** Loads it again without a word: something outside the return changed what comes next. */
  refresh: () => void;
  /** Takes in the whole return a save answered with. */
  saved: (next: TaxReturnDetail) => void;
  /** A list the server keeps with the return changed, without the whole return coming back. */
  patch: (changes: Partial<TaxReturnDetail>) => void;
  /** Files added here (positive) or deleted (negative). */
  documentsChanged: (delta: number) => void;
  /** What shows came from the page reading itself again, not from something done here. */
  byItself: boolean;
  /** Takes in what the page read again by itself. */
  refreshed: (next: TaxReturnDetail) => void;
  /** The server answered about this return, so an earlier failure to load it is over. */
  reached: () => void;
  /** Counts what was saved or loaded here, so an answer asked for before it can be told apart. */
  changesHere: () => number;
  /** Stops showing the return, which may no longer be theirs to see, and loads it again. */
  forget: () => void;
}

/**
 * The one copy of a return its page works from. Every card saves through
 * it, so an answer that is older than what shows, or for a return the
 * reader has left, never puts old facts back.
 */
export function useTaxReturnRecord(returnId: number, valid: boolean): TaxReturnRecordState {
  const [loaded, setLoaded] = useState<TaxReturnDetail>();
  const taxReturn = loaded?.id === returnId ? loaded : undefined;
  // Kept with the return it is about, so a failure on one never shows on the next.
  const [failure, setFailure] = useState<{ returnId: number; message: string; missing: boolean }>();
  const loadError = failure?.returnId === returnId ? failure : undefined;
  const [attempt, setAttempt] = useState(0);
  // The return being refreshed without a word. A refresh may replace a load that hasn't answered; a failure is still
  // worth saying then.
  const quietFor = useRef<number>(undefined);
  const shown = useRef<number>(undefined);
  useEffect(() => { shown.current = taxReturn?.id; }, [taxReturn?.id]);
  // Counts uploads and deletes made here, so a count read before one never puts the old number back.
  const countChanges = useRef(0);
  const [byItself, setByItself] = useState(false);
  const changes = useRef(0);
  const changedHere = useCallback(() => { changes.current += 1; setByItself(false); }, []);

  useEffect(() => {
    if (!valid) return undefined;
    const controller = new AbortController();
    const started = countChanges.current;
    if (quietFor.current !== returnId) setFailure(undefined);
    taxPracticeApi.getReturn(returnId, controller.signal)
      // A late answer for a return the user has left is dropped (the abort may not reach a finished request).
      .then((next) => {
        if (controller.signal.aborted) return;
        quietFor.current = undefined;
        setFailure(undefined);
        const countIsOld = countChanges.current !== started;
        changedHere();
        setLoaded((current) => {
          if (current?.id !== next.id) return next;
          if (isOlder(next, current)) return current;
          return countIsOld ? withCountOf(current, next) : next;
        });
        if (countIsOld) {
          quietFor.current = returnId;
          setAttempt((value) => value + 1);
        }
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        const silent = quietFor.current === returnId && shown.current === returnId;
        quietFor.current = undefined;
        if (silent) return;
        const missing = error instanceof ApiError && error.status === 404;
        setFailure({
          returnId, missing,
          message: missing ? 'This return isn’t in your practice, or the link is out of date.' : 'This return couldn’t be loaded. Check your connection and try again.',
        });
      });
    return () => controller.abort();
  }, [returnId, valid, attempt, changedHere]);

  // A save answers with the whole return. Its document_count is a snapshot from when the save ran, so the count kept
  // here (from the load and this page's uploads and deletes) wins: a slow save landing after an upload must not take
  // the count back and take the packet button away.
  // With nothing on screen there is nothing to take it into: the return was taken away, and only a load shows it again.
  const saved = useCallback((next: TaxReturnDetail) => {
    changedHere();
    setLoaded((current) => (!current || current.id !== next.id || isOlder(next, current) ? current : withCountOf(current, next)));
  }, [changedHere]);
  const refreshed = useCallback((next: TaxReturnDetail) => {
    setByItself(true);
    setLoaded((current) => (current?.id !== next.id || isOlder(next, current) ? current : next));
  }, []);
  const reached = useCallback(() => setFailure(undefined), []);
  const changesHere = useCallback(() => changes.current, []);
  const reload = useCallback(() => { quietFor.current = undefined; setAttempt((value) => value + 1); }, []);
  const refresh = useCallback(() => { quietFor.current = returnId; setAttempt((value) => value + 1); }, [returnId]);
  const forget = useCallback(() => { setLoaded(undefined); reload(); }, [reload]);
  const patch = useCallback((next: Partial<TaxReturnDetail>) => {
    changedHere();
    setLoaded((current) => (current?.id === returnId ? { ...current, ...next } : current));
  }, [returnId, changedHere]);
  const documentsChanged = useCallback((delta: number) => {
    countChanges.current += 1;
    changedHere();
    setLoaded((current) => (current?.id === returnId
      ? { ...current, document_count: Math.max(0, (current.document_count ?? 0) + delta) }
      : current));
  }, [returnId, changedHere]);

  return { taxReturn, loadError, reload, refresh, saved, patch, documentsChanged, byItself, refreshed, reached, changesHere, forget };
}
