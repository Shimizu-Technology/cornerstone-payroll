import { useKiosksApi } from '@/components/timekeeping/useKiosksApi';
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ChevronDown } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { ApiError } from '@/services/api';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import {
  type KioskSiteSummary,
  type KioskUnsavedAction,
  type KioskUnsavedState,
} from '@/services/timekeeping-kiosks';
import {
  ACTION_KIND_LABELS,
  HANDLED_NOTE_MAX,
  apiErrorCode,
  errorText,
  formatDayTime,
  handledByName,
  leavingReportText,
  unsavedOutcomeText,
  workerToldText,
  type KioskNotify,
} from './kiosk-admin';

interface UnsavedActionsPanelProps {
  sites: KioskSiteSummary[];
  openCount: number | undefined;
  filter: KioskUnsavedState;
  onFilterChange: (filter: KioskUnsavedState) => void;
  notify: KioskNotify;
  // Called after an entry leaves the open list, so the badge can drop.
  onHandled: (alreadyHandled: boolean) => void;
  // Called with the real count when the whole open list is loaded and it differs from the badge.
  onOpenCountChange?: (count: number) => void;
  onBusyChange?: (busy: boolean) => void;
  registerSilentRefresh?: (fn: ((signal: AbortSignal) => Promise<void>) | null) => void;
}

function loadErrorText(err: unknown): string {
  // A server without PR B4b has no such route yet.
  if (err instanceof ApiError && err.status === 404 && apiErrorCode(err) !== 'module_switched_off') {
    return 'The Didn’t save list isn’t available yet.';
  }
  return errorText(err, 'Unable to load the Didn’t save list.');
}

export function UnsavedActionsPanel({ sites, openCount, filter, onFilterChange, notify, onHandled, onOpenCountChange, onBusyChange, registerSilentRefresh }: UnsavedActionsPanelProps) {
  const timekeepingKiosksApi = useKiosksApi();
  const timeZoneBySite = new Map(sites.map((site) => [site.id, site.timezone]));
  const [entries, setEntries] = useState<KioskUnsavedAction[]>([]);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [moreError, setMoreError] = useState('');

  const [target, setTarget] = useState<KioskUnsavedAction | null>(null);
  const [note, setNote] = useState('');
  const [handling, setHandling] = useState(false);
  const [handleError, setHandleError] = useState('');
  const handlingRef = useRef(false);
  const loadedMoreRef = useRef(false);
  const filterRef = useRef(filter);
  const targetRef = useRef(target);
  const loadingRef = useRef(loading);
  const loadingMoreRef = useRef(loadingMore);
  const openCountRef = useRef(openCount);
  const onOpenCountChangeRef = useRef(onOpenCountChange);
  const entriesRef = useRef(entries);
  useEffect(() => {
    filterRef.current = filter;
    targetRef.current = target;
    loadingRef.current = loading;
    loadingMoreRef.current = loadingMore;
    entriesRef.current = entries;
    openCountRef.current = openCount;
    onOpenCountChangeRef.current = onOpenCountChange;
  });

  const isPanelBusy = target !== null || handling || loading || loadingMore;
  const onBusyChangeRef = useRef(onBusyChange);
  onBusyChangeRef.current = onBusyChange;
  useLayoutEffect(() => {
    onBusyChangeRef.current?.(isPanelBusy);
  }, [isPanelBusy]);
  useLayoutEffect(() => () => {
    onBusyChangeRef.current?.(false);
  }, []);

  // Only the latest load may fill the list, so switching filters quickly can't mix them.
  const loadSeqRef = useRef(0);
  const load = useCallback(async (state: KioskUnsavedState) => {
    const seq = ++loadSeqRef.current;
    loadedMoreRef.current = false;
    setLoading(true);
    setLoadError(null);
    setMoreError('');
    // A load more still running for the old filter must not leave this one stuck.
    setLoadingMore(false);
    setNextCursor(null);
    try {
      const page = await timekeepingKiosksApi.listUnsavedActions({ state });
      if (seq !== loadSeqRef.current) return;
      const loaded = page.unsaved_actions ?? [];
      setEntries(loaded);
      setNextCursor(page.next_cursor ?? null);
      // The tab badge can drift (another manager handled items); a full open list is the truth.
      if (state === 'open' && !page.next_cursor && openCountRef.current !== undefined && openCountRef.current !== loaded.length) {
        onOpenCountChangeRef.current?.(loaded.length);
      }
    } catch (err) {
      if (seq !== loadSeqRef.current) return;
      setEntries([]);
      setNextCursor(null);
      setLoadError(loadErrorText(err));
    } finally {
      if (seq === loadSeqRef.current) setLoading(false);
    }
  }, [timekeepingKiosksApi]);

  useEffect(() => {
    void load(filter);
  }, [filter, load]);

  const silentRefresh = useCallback(async (signal: AbortSignal): Promise<void> => {
    if (handlingRef.current || targetRef.current !== null || loadingRef.current || loadingMoreRef.current) {
      return;
    }
    const state = filterRef.current;
    const seq = loadSeqRef.current;
    const page = await timekeepingKiosksApi.listUnsavedActions({ state });
    if (signal.aborted || seq !== loadSeqRef.current || state !== filterRef.current) return;
    if (handlingRef.current || targetRef.current !== null) return;
    const loaded = page.unsaved_actions ?? [];
    if (loadedMoreRef.current) {
      setEntries((current) => {
        const incomingIds = new Set(loaded.map((entry) => entry.id));
        const older = current.filter((entry) => !incomingIds.has(entry.id));
        return [...loaded, ...older];
      });
      return;
    }
    setEntries(loaded);
    setNextCursor(page.next_cursor ?? null);
    setLoadError(null);
    if (state === 'open' && !page.next_cursor && openCountRef.current !== undefined && openCountRef.current !== loaded.length) {
      onOpenCountChangeRef.current?.(loaded.length);
    }
  }, [timekeepingKiosksApi]);

  useEffect(() => {
    registerSilentRefresh?.(silentRefresh);
    return () => {
      registerSilentRefresh?.(null);
    };
  }, [registerSilentRefresh, silentRefresh]);

  async function loadMore() {
    if (!nextCursor || loadingMore) return;
    const seq = loadSeqRef.current;
    setLoadingMore(true);
    setMoreError('');
    try {
      const page = await timekeepingKiosksApi.listUnsavedActions({ state: filter, cursor: nextCursor });
      if (seq !== loadSeqRef.current) return;
      const current = entriesRef.current;
      const seen = new Set(current.map((entry) => entry.id));
      const merged = [...current, ...(page.unsaved_actions ?? []).filter((entry) => !seen.has(entry.id))];
      loadedMoreRef.current = true;
      setEntries(merged);
      setNextCursor(page.next_cursor ?? null);
      if (filter === 'open' && !page.next_cursor && openCountRef.current !== undefined && openCountRef.current !== merged.length) {
        onOpenCountChangeRef.current?.(merged.length);
      }
    } catch (err) {
      if (seq === loadSeqRef.current) setMoreError(errorText(err, 'Unable to load more.'));
    } finally {
      if (seq === loadSeqRef.current) setLoadingMore(false);
    }
  }

  function openHandle(entry: KioskUnsavedAction) {
    setTarget(entry);
    setNote('');
    setHandleError('');
  }

  async function markHandled() {
    if (!target || handlingRef.current) return;
    const entry = target;
    handlingRef.current = true;
    setHandling(true);
    setHandleError('');
    try {
      await timekeepingKiosksApi.handleUnsavedAction(entry.id, note.trim() || undefined);
      setTarget(null);
      setEntries((current) => current.filter((item) => item.id !== entry.id));
      notify('success', `Marked ${entry.worker.display_name}'s ${(ACTION_KIND_LABELS[entry.action_kind] ?? 'clock action').toLowerCase()} handled.`);
      onHandled(false);
    } catch (err) {
      if (apiErrorCode(err) === 'already_handled') {
        setTarget(null);
        setEntries((current) => current.filter((item) => item.id !== entry.id));
        notify('info', 'Someone already marked this handled. It’s in the Handled list.');
        onHandled(true);
      } else {
        setHandleError(errorText(err, 'Unable to mark this handled.'));
      }
    } finally {
      handlingRef.current = false;
      setHandling(false);
    }
  }

  const filters: Array<{ value: KioskUnsavedState; label: string }> = [
    { value: 'open', label: openCount !== undefined ? `Open (${openCount})` : 'Open' },
    { value: 'handled', label: 'Handled' },
  ];
  const targetZone = target?.site ? timeZoneBySite.get(target.site.id) : undefined;

  return (
    <section aria-labelledby="kiosk-unsaved-heading" className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
      <h2 id="kiosk-unsaved-heading" className="text-lg font-semibold text-neutral-900">Didn’t save</h2>
      <p className="mt-1 text-sm text-neutral-600">
        Clock actions a worker started at a time clock that never saved, from the last 30 days. Add the missing time with manual entry, then mark it handled.
      </p>

      {/* One horizontal row that scrolls instead of wrapping (UI-01). */}
      <div data-scroll-row role="group" aria-label="Show" className="mt-4 flex flex-nowrap gap-2 overflow-x-auto pb-1">
        {filters.map((option) => (
          <button
            key={option.value}
            type="button"
            aria-pressed={filter === option.value}
            onClick={() => onFilterChange(option.value)}
            className={`min-h-10 shrink-0 whitespace-nowrap rounded-full border px-4 text-sm font-medium ${filter === option.value ? 'border-primary-600 bg-primary-50 text-primary-800' : 'border-neutral-300 bg-white text-neutral-700'}`}
          >
            {option.label}
          </button>
        ))}
      </div>

      {loading ? (
        <p role="status" className="mt-4 text-sm text-neutral-600">Loading…</p>
      ) : loadError ? (
        <p role="alert" className="mt-4 text-sm text-red-700">{loadError}</p>
      ) : entries.length === 0 ? (
        <p className="mt-4 text-sm text-neutral-600">
          {nextCursor
            ? 'Nothing left on this page. Load more items to see the rest.'
            : filter === 'open' ? 'Nothing to follow up. Every clock action saved.' : 'Nothing handled in the last 30 days.'}
        </p>
      ) : (
        <div className="mt-4 max-h-[70dvh] overflow-auto rounded-lg border border-neutral-200" data-testid="unsaved-table-scroll">
          <table className="w-full min-w-[820px] border-separate border-spacing-0 text-sm">
            <caption className="sr-only">{filter === 'open' ? 'Open Didn’t save entries' : 'Handled Didn’t save entries'}</caption>
            <thead>
              <tr>
                {/* Sticky header and first column (UI-03). */}
                <th scope="col" className="sticky left-0 top-0 z-20 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Worker</th>
                {['Action', 'Countdown time', 'Site', 'Tablet', 'What happened', 'Worker told', 'Leaving report', filter === 'open' ? 'Follow-up' : 'Handled'].map((label, index, labels) => (
                  <th key={label} scope="col" className={`sticky top-0 ${index === labels.length - 1 ? 'right-0 z-20 border-l border-neutral-200' : 'z-10'} border-b border-neutral-200 bg-neutral-50 px-2.5 py-2 text-left font-medium text-neutral-700`}>{label}</th>
                ))}
              </tr>
            </thead>
            <tbody>
              {entries.map((entry) => {
                const timeZone = entry.site ? timeZoneBySite.get(entry.site.id) : undefined;
                const leaving = leavingReportText(entry, timeZone);
                return (
                  <tr key={entry.id} data-testid={`unsaved-row-${entry.id}`} className="align-top">
                    <th scope="row" className="sticky left-0 z-10 border-b border-neutral-100 bg-white px-3 py-3 text-left font-medium text-neutral-900">{entry.worker.display_name}</th>
                    <td className="border-b border-neutral-100 px-2.5 py-3">{ACTION_KIND_LABELS[entry.action_kind] ?? entry.action_kind}</td>
                    <td className="border-b border-neutral-100 px-2.5 py-3 whitespace-nowrap">{formatDayTime(entry.at, timeZone)}</td>
                    <td className="border-b border-neutral-100 px-2.5 py-3">{entry.site?.name ?? '—'}</td>
                    <td className="border-b border-neutral-100 px-2.5 py-3">{entry.tablet?.name ?? '—'}</td>
                    <td className="max-w-xs border-b border-neutral-100 px-2.5 py-3">{unsavedOutcomeText(entry)}</td>
                    <td className={`border-b border-neutral-100 px-2.5 py-3 ${entry.worker_told_at ? 'text-neutral-700' : 'font-medium text-amber-800'}`}>{workerToldText(entry, timeZone)}</td>
                    <td className="border-b border-neutral-100 px-2.5 py-3">{leaving ?? '—'}</td>
                    <td className="sticky right-0 z-10 border-b border-l border-neutral-100 bg-white px-2.5 py-3">
                      {entry.handled ? (
                        <div className="max-w-xs">
                          <p>Handled by {handledByName(entry.handled)}, {formatDayTime(entry.handled.at, timeZone)}</p>
                          {entry.handled.note && <p className="mt-1 text-xs text-neutral-600">{entry.handled.note}</p>}
                        </div>
                      ) : (
                        <Button type="button" size="sm" variant="outline" onClick={() => openHandle(entry)}>Mark handled</Button>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}

      {!loading && !loadError && nextCursor && (
        <div className="mt-3 flex flex-col items-center">
          <Button type="button" variant="outline" onClick={() => { void loadMore(); }} loading={loadingMore} loadingLabel="Loading more…">
            <ChevronDown aria-hidden="true" className="mr-2 h-4 w-4" />Load more items
          </Button>
          <p role="status" aria-live="polite" className="mt-1 min-h-5 text-xs text-red-700">{moreError}</p>
        </div>
      )}

      <Dialog open={target !== null} onOpenChange={(next) => { if (!next && !handling) setTarget(null); }}>
        <DialogContent className="w-full max-w-md">
          <DialogHeader>
            <DialogTitle>Mark handled</DialogTitle>
            <DialogDescription>
              {target
                ? `${target.worker.display_name}'s ${(ACTION_KIND_LABELS[target.action_kind] ?? 'clock action').toLowerCase()} at ${formatDayTime(target.at, targetZone)} didn't save. Mark it handled once you've added the missing time or confirmed nothing is needed.`
                : ''}
            </DialogDescription>
          </DialogHeader>
          <form
            className="mt-4"
            onSubmit={(event) => {
              event.preventDefault();
              void markHandled();
            }}
          >
            <label htmlFor="unsaved-handle-note" className="block text-sm font-medium text-neutral-800">Note (optional)</label>
            <textarea
              id="unsaved-handle-note"
              value={note}
              maxLength={HANDLED_NOTE_MAX}
              onChange={(event) => setNote(event.target.value.slice(0, HANDLED_NOTE_MAX))}
              readOnly={handling}
              rows={3}
              className="mt-1 w-full rounded-md border border-neutral-300 px-2.5 py-1.5 text-sm"
            />
            <p className="mt-1 text-right text-xs text-neutral-500">{note.length}/{HANDLED_NOTE_MAX}</p>
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" disabled={handling} onClick={() => setTarget(null)}>Cancel</Button>
              <Button type="submit" loading={handling} loadingLabel="Saving…">Mark handled</Button>
            </DialogFooter>
            {/* Below the buttons so a long error never pushes them down (UI-07). */}
            <p role="status" aria-live="polite" className="mt-2 min-h-5 text-xs text-red-700">{handleError}</p>
          </form>
        </DialogContent>
      </Dialog>
    </section>
  );
}
