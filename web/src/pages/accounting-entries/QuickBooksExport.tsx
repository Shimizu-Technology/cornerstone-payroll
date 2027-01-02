import { useCallback, useMemo, useRef, useState, type FormEvent } from 'react';
import { Download } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatDate } from '@/lib/display-date';
import { formatGuamDateTimeShort } from '@/lib/utils';
import type {
  BooksApi, ExportBatch, ExportBatchEntry, ExportEntryRequest, ExportableEntry, ImportStatusUpdateItem, QuickBooksEdition, StaffImportOutcome,
} from '@/services/books';
import { entryName, errorMessage, field, money, panel, signerDate, target, useBooksLoad, useBooksSave, withRunType } from './review';

type FilterChip = 'ready' | 'all' | 'in_file' | 'imported' | 'refused';

const DEFAULT_MAX_ENTRIES = 50;

const FILTER_CHIPS: { key: FilterChip; label: string }[] = [
  { key: 'ready', label: 'Ready to download' },
  { key: 'all', label: 'All signed' },
  { key: 'in_file', label: 'Already in a file' },
  { key: 'imported', label: 'Imported' },
  { key: 'refused', label: 'Refused' },
];

const EDITIONS: { key: QuickBooksEdition; label: string; short: string; button: string }[] = [
  { key: 'quickbooks_online', label: 'QuickBooks Online (CSV)', short: 'QuickBooks Online', button: 'Download QuickBooks Online file (.csv)' },
  { key: 'quickbooks_desktop', label: 'QuickBooks Desktop (IIF)', short: 'QuickBooks Desktop', button: 'Download QuickBooks Desktop file (.iif)' },
];

function triggerBrowserDownload(blob: Blob, filename: string) {
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = filename;
  document.body.appendChild(link);
  link.click();
  link.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

export function QuickBooksExport({ api, support, readOnly }: {
  api: BooksApi;
  support: boolean;
  readOnly: boolean;
}) {
  // Refs mirror tick-time tokens so any reload (from "I imported this", "Save results",
  // "Not sent", or a failed download) immediately unticks rows whose seen_token changed.
  const selectedIdsRef = useRef<number[]>([]);
  const savedTokensRef = useRef<Record<number, string>>({});
  const confirmedTokensRef = useRef<Record<number, string>>({});
  const knownEntriesRef = useRef<Map<number, ExportableEntry>>(new Map());

  const [selectedIds, setSelectedIds] = useState<number[]>([]);
  const [savedTokens, setSavedTokens] = useState<Record<number, string>>({});
  const [confirmedTokens, setConfirmedTokens] = useState<Record<number, string>>({});
  const [changedNotices, setChangedNotices] = useState<Record<number, string>>({});

  const reconcileTicksAgainst = useCallback((freshEntries: ExportableEntry[]) => {
    const freshById = new Map(freshEntries.map((entry) => [entry.id, entry]));
    const ticked = selectedIdsRef.current;
    if (ticked.length === 0) {
      knownEntriesRef.current = freshById;
      return;
    }

    const dropped = new Set<number>();
    const nextNotes: Record<number, string> = {};
    for (const id of ticked) {
      const fresh = freshById.get(id);
      const savedToken = savedTokensRef.current[id];
      const confirmedToken = confirmedTokensRef.current[id];
      const freshToken = fresh?.seen_token ?? '';
      if (!fresh) {
        dropped.add(id);
        const refEntry = knownEntriesRef.current.get(id);
        const title = refEntry ? exportEntryTitle(refEntry) : `Entry #${id}`;
        nextNotes[id] = `Tick it again: this page was refreshed (${title}).`;
      } else if (
        (savedToken !== undefined && freshToken !== savedToken)
        || (confirmedToken !== undefined && freshToken !== confirmedToken)
      ) {
        dropped.add(id);
        const title = exportEntryTitle(fresh);
        nextNotes[id] = `This changed since you ticked it: ${title} (${describeChangedEntry(fresh)}).`;
      }
    }

    knownEntriesRef.current = freshById;
    if (dropped.size === 0) return;

    const nextSelected = ticked.filter((id) => !dropped.has(id));
    const nextSaved: Record<number, string> = {};
    for (const [key, value] of Object.entries(savedTokensRef.current)) {
      if (!dropped.has(Number(key))) nextSaved[Number(key)] = value;
    }
    const nextConfirmed: Record<number, string> = {};
    for (const [key, value] of Object.entries(confirmedTokensRef.current)) {
      if (!dropped.has(Number(key))) nextConfirmed[Number(key)] = value;
    }

    selectedIdsRef.current = nextSelected;
    savedTokensRef.current = nextSaved;
    confirmedTokensRef.current = nextConfirmed;
    setSelectedIds(nextSelected);
    setSavedTokens(nextSaved);
    setConfirmedTokens(nextConfirmed);
    setChangedNotices((old) => ({ ...old, ...nextNotes }));
  }, []);

  const load = useCallback(async (signal: AbortSignal) => {
    const response = await api.exports(signal);
    if (!signal.aborted) {
      reconcileTicksAgainst(response.signed_entries);
    }
    return response;
  }, [api, reconcileTicksAgainst]);

  const { data, error, loading, reload } = useBooksLoad(load, 'Could not load QuickBooks files. Try again.');
  // Track the last successfully saved edition separately from optimistic selection
  // so a failed switch rolls back to the actual saved edition, not stale initial data.
  const [savedEdition, setSavedEdition] = useState<QuickBooksEdition | null>(null);
  const [editionOverride, setEditionOverride] = useState<QuickBooksEdition | null>(null);
  const [editionNote, setEditionNote] = useState('');
  const [filter, setFilter] = useState<FilterChip>('ready');
  const [selectionLimitNote, setSelectionLimitNote] = useState<string | null>(null);
  const [notice, setNotice] = useState<{ text: string; error?: boolean } | null>(null);
  const [refusalBatch, setRefusalBatch] = useState<ExportBatch | null>(null);
  const [neverArrivedBatch, setNeverArrivedBatch] = useState<ExportBatch | null>(null);
  const [dialogError, setDialogError] = useState<string | null>(null);
  const [olderEntries, setOlderEntries] = useState<ExportableEntry[]>([]);
  const [hasMoreOlderEntries, setHasMoreOlderEntries] = useState<boolean | null>(null);
  const [loadingOlderEntries, setLoadingOlderEntries] = useState(false);
  const [olderBatches, setOlderBatches] = useState<ExportBatch[]>([]);
  const [hasMoreOlder, setHasMoreOlder] = useState<boolean | null>(null);
  const [loadingOlder, setLoadingOlder] = useState(false);
  const { saving, run } = useBooksSave();
  const statusRef = useRef<HTMLParagraphElement>(null);

  const effectiveSavedEdition: QuickBooksEdition = savedEdition ?? data?.edition ?? 'quickbooks_online';
  const edition: QuickBooksEdition = editionOverride ?? effectiveSavedEdition;
  const maxEntries = data?.max_entries_per_export ?? DEFAULT_MAX_ENTRIES;
  const canDownload = !support && !readOnly && data?.can_export !== false;
  const canChangeEdition = !readOnly;

  const entries = useMemo(() => {
    const recent = data?.signed_entries ?? [];
    const seen = new Set(recent.map((entry) => entry.id));
    return [...recent, ...olderEntries.filter((entry) => !seen.has(entry.id))];
  }, [data?.signed_entries, olderEntries]);

  const hasMoreEntries = hasMoreOlderEntries ?? Boolean(data?.has_more_entries);
  const visibleEntries = useMemo(() => filterEntries(entries, filter), [entries, filter]);

  const isEntryBlocked = useCallback((entry: ExportableEntry) => (
    Boolean(entry.payroll_changed)
    || (edition === 'quickbooks_online' && (entry.online_blockers?.length ?? 0) > 0)
    || (edition === 'quickbooks_desktop' && (entry.desktop_blockers?.length ?? 0) > 0)
  ), [edition]);

  const payrollChangedEntries = useMemo(
    () => entries.filter((entry) => entry.payroll_changed),
    [entries],
  );

  const activeSelected = useMemo(() => {
    const allowed = new Set(entries.filter((entry) => !isEntryBlocked(entry)).map((entry) => entry.id));
    return selectedIds.filter((id) => allowed.has(id)).slice(0, maxEntries);
  }, [entries, selectedIds, isEntryBlocked, maxEntries]);

  const selectedEntries = useMemo(() => {
    const picked = new Set(activeSelected);
    return entries.filter((entry) => picked.has(entry.id));
  }, [entries, activeSelected]);

  const selectedQuickBooksNames = useMemo(() => {
    const unique = new Set<string>();
    for (const entry of selectedEntries) {
      for (const name of entry.quickbooks_names ?? []) {
        if (name) unique.add(name);
      }
    }
    return Array.from(unique).sort((a, b) => a.localeCompare(b));
  }, [selectedEntries]);

  const repeatSelected = useMemo(
    () => selectedEntries.filter((entry) => needsRepeatConfirmation(entry)),
    [selectedEntries],
  );

  const activeConfirmedRepeats = useMemo(() => (
    repeatSelected
      .filter((entry) => (
        confirmedTokens[entry.id] !== undefined
        && confirmedTokens[entry.id] === (savedTokens[entry.id] ?? entry.seen_token ?? '')
      ))
      .map((entry) => entry.id)
  ), [repeatSelected, confirmedTokens, savedTokens]);

  const allRepeatsConfirmed = repeatSelected.every((entry) => activeConfirmedRepeats.includes(entry.id));

  const visibleSelectable = useMemo(
    () => visibleEntries.filter((entry) => !isEntryBlocked(entry)),
    [visibleEntries, isEntryBlocked],
  );

  const allShownSelected = visibleSelectable.length > 0 && visibleSelectable.every((entry) => activeSelected.includes(entry.id));

  const allBatches = useMemo(() => {
    const recent = data?.batches ?? [];
    const seen = new Set(recent.map((batch) => batch.id));
    return [...recent, ...olderBatches.filter((batch) => !seen.has(batch.id))];
  }, [data?.batches, olderBatches]);

  const hasMoreBatches = hasMoreOlder ?? Boolean(data?.has_more_batches);

  const totalDebitCents = selectedEntries.reduce((sum, entry) => sum + entry.debit_cents, 0);
  const totalCreditCents = selectedEntries.reduce((sum, entry) => sum + entry.credit_cents, 0);

  const applySelection = (
    nextSelected: number[],
    nextSaved: Record<number, string>,
    nextConfirmed: Record<number, string>,
  ) => {
    selectedIdsRef.current = nextSelected;
    savedTokensRef.current = nextSaved;
    confirmedTokensRef.current = nextConfirmed;
    setSelectedIds(nextSelected);
    setSavedTokens(nextSaved);
    setConfirmedTokens(nextConfirmed);
  };

  const clearSelection = () => {
    applySelection([], {}, {});
  };

  const chooseEdition = (next: QuickBooksEdition) => {
    if (!canChangeEdition || next === edition) return;
    const previousSaved = effectiveSavedEdition;
    setEditionOverride(next);
    setEditionNote('Saving…');
    void api.saveEdition(next).then(
      () => {
        setSavedEdition(next);
        setEditionOverride(null);
        setEditionNote(`Saved ${editionMeta(next).short} for this client.`);
      },
      (problem) => {
        setSavedEdition(previousSaved);
        setEditionOverride(null);
        setEditionNote('');
        setNotice({ text: errorMessage(problem, 'Could not save the QuickBooks edition. Try again.'), error: true });
      },
    );
  };

  const toggleEntry = (entry: ExportableEntry) => {
    const id = entry.id;
    setNotice(null);
    setSelectionLimitNote(null);
    setChangedNotices((old) => {
      if (!(id in old)) return old;
      const copy = { ...old };
      delete copy[id];
      return copy;
    });

    const current = selectedIdsRef.current;
    if (current.includes(id)) {
      const nextSelected = current.filter((item) => item !== id);
      const nextSaved = { ...savedTokensRef.current };
      const nextConfirmed = { ...confirmedTokensRef.current };
      delete nextSaved[id];
      delete nextConfirmed[id];
      applySelection(nextSelected, nextSaved, nextConfirmed);
      return;
    }

    if (activeSelected.length >= maxEntries) {
      setSelectionLimitNote(`Up to ${maxEntries} entries can go in one download. Download these ${maxEntries} first, then select the rest.`);
      return;
    }

    // Save the seen_token at the moment the person ticks this entry.
    const nextSelected = [...current, id];
    const nextSaved = { ...savedTokensRef.current, [id]: entry.seen_token ?? '' };
    applySelection(nextSelected, nextSaved, confirmedTokensRef.current);
  };

  const toggleConfirmRepeat = (entry: ExportableEntry) => {
    const id = entry.id;
    const nextConfirmed = { ...confirmedTokensRef.current };
    if (id in nextConfirmed) {
      delete nextConfirmed[id];
    } else {
      // Save the token at the moment the person ticks the confirmation.
      nextConfirmed[id] = savedTokensRef.current[id] ?? entry.seen_token ?? '';
    }
    confirmedTokensRef.current = nextConfirmed;
    setConfirmedTokens(nextConfirmed);
  };

  const selectAllVisible = () => {
    setNotice(null);
    setSelectionLimitNote(null);
    const ids = visibleSelectable.map((entry) => entry.id);
    if (allShownSelected) {
      const drop = new Set(ids);
      const nextSelected = selectedIdsRef.current.filter((id) => !drop.has(id));
      const nextSaved = { ...savedTokensRef.current };
      const nextConfirmed = { ...confirmedTokensRef.current };
      for (const id of ids) {
        delete nextSaved[id];
        delete nextConfirmed[id];
      }
      applySelection(nextSelected, nextSaved, nextConfirmed);
      return;
    }

    const merged = Array.from(new Set([...activeSelected, ...ids]));
    const picked = merged.length > maxEntries ? merged.slice(0, maxEntries) : merged;
    if (merged.length > maxEntries) {
      setSelectionLimitNote(
        `Selected the first ${maxEntries} entries (the limit per download). Download these ${maxEntries} first, then select the remaining ${merged.length - maxEntries}.`,
      );
    }
    const visibleById = new Map(visibleSelectable.map((entry) => [entry.id, entry]));
    const nextSaved = { ...savedTokensRef.current };
    for (const id of picked) {
      if (!(id in nextSaved)) {
        const entry = visibleById.get(id);
        if (entry) nextSaved[id] = entry.seen_token ?? '';
      }
    }
    setChangedNotices((old) => {
      const copy = { ...old };
      for (const id of picked) delete copy[id];
      return copy;
    });
    applySelection(picked, nextSaved, confirmedTokensRef.current);
  };

  const refreshAll = async () => {
    setOlderEntries([]);
    setHasMoreOlderEntries(null);
    setOlderBatches([]);
    setHasMoreOlder(null);
    await reload();
  };

  const loadOlderEntries = () => {
    const oldest = entries[entries.length - 1];
    if (!oldest || loadingOlderEntries) return;
    setLoadingOlderEntries(true);
    const controller = new AbortController();
    void api.exports(controller.signal, { beforeEntryId: oldest.id }).then(
      (page) => {
        for (const entry of page.signed_entries) {
          knownEntriesRef.current.set(entry.id, entry);
        }
        setOlderEntries((old) => [...old, ...page.signed_entries]);
        setHasMoreOlderEntries(Boolean(page.has_more_entries));
      },
      (problem) => {
        setNotice({ text: errorMessage(problem, 'Could not load older entries. Try again.'), error: true });
      },
    ).finally(() => setLoadingOlderEntries(false));
  };

  const loadOlderBatches = () => {
    const oldest = allBatches[allBatches.length - 1];
    if (!oldest || loadingOlder) return;
    setLoadingOlder(true);
    const controller = new AbortController();
    void api.exports(controller.signal, { beforeBatchId: oldest.id }).then(
      (page) => {
        setOlderBatches((old) => [...old, ...page.batches]);
        setHasMoreOlder(Boolean(page.has_more_batches));
      },
      (problem) => {
        setNotice({ text: errorMessage(problem, 'Could not load older downloads. Try again.'), error: true });
      },
    ).finally(() => setLoadingOlder(false));
  };

  const download = (request: {
    entries: ExportEntryRequest[];
    retry_batch_id?: number;
  }) => {
    void run(async () => {
      setNotice(null);
      try {
        const result = await api.downloadExport({ edition, ...request });
        const fallbackName = edition === 'quickbooks_desktop' ? 'quickbooks-desktop-journals.iif' : 'quickbooks-online-journals.csv';
        const filename = result.filename || fallbackName;
        triggerBrowserDownload(result.blob, filename);
        clearSelection();
        setChangedNotices({});
        setSelectionLimitNote(null);
        setSavedEdition(edition);
        setEditionOverride(null);
        await refreshAll();
        setNotice({
          text: `Downloaded ${filename} (${request.entries.length} ${request.entries.length === 1 ? 'entry' : 'entries'}). Follow the steps below to import it, then mark the result under Recent downloads.`,
        });
        statusRef.current?.focus();
      } catch (problem) {
        const body = (problem as { data?: { code?: string; entries?: unknown[] } } | null)?.data;
        if (body?.code === 'stale_confirmation' || body?.code === 'already_exported') {
          const affectedIds = Array.isArray(body.entries)
            ? body.entries.filter((value): value is number => typeof value === 'number')
            : [];
          if (affectedIds.length > 0) {
            const drop = new Set(affectedIds);
            const nextSelected = selectedIdsRef.current.filter((id) => !drop.has(id));
            const nextSaved = { ...savedTokensRef.current };
            const nextConfirmed = { ...confirmedTokensRef.current };
            for (const id of affectedIds) {
              delete nextSaved[id];
              delete nextConfirmed[id];
            }
            applySelection(nextSelected, nextSaved, nextConfirmed);
          } else {
            confirmedTokensRef.current = {};
            setConfirmedTokens({});
          }
        }
        setNotice({ text: errorMessage(problem, 'Could not build the QuickBooks file. Try again.'), error: true });
        await refreshAll();
        statusRef.current?.focus();
      }
    });
  };

  const markWaitingImported = (batch: ExportBatch) => {
    const waiting = batch.entries.filter((entry) => entry.import_status === 'downloaded');
    if (waiting.length === 0) return;
    void run(async () => {
      setNotice(null);
      try {
        const updated = await api.updateImportStatus(batch.id, [], { markWaitingImported: true });
        setOlderBatches((old) => old.map((item) => (item.id === batch.id ? updated.batch : item)));
        await reload();
        setNotice({
          text: waiting.length === batch.entries.length
            ? `Marked ${batch.filename} as imported into QuickBooks.`
            : `Marked ${waiting.length} waiting ${waiting.length === 1 ? 'entry' : 'entries'} in ${batch.filename} as imported. Refused entries were left refused.`,
        });
        statusRef.current?.focus();
      } catch (problem) {
        setNotice({ text: errorMessage(problem, 'Could not save the import status. Try again.'), error: true });
      }
    });
  };

  const markBatchNeverArrived = (batch: ExportBatch) => {
    void run(async () => {
      setNotice(null);
      try {
        const updated = await api.updateImportStatus(batch.id, [], { markNeverArrived: true });
        setOlderBatches((old) => old.map((item) => (item.id === batch.id ? updated.batch : item)));
        setNeverArrivedBatch(null);
        await reload();
        setNotice({
          text: `Marked ${batch.filename} as never arrived. It still counts as an earlier download — check QuickBooks before downloading again.`,
        });
        statusRef.current?.focus();
      } catch (problem) {
        setNotice({ text: errorMessage(problem, 'Could not mark this file as never arrived. Try again.'), error: true });
      }
    });
  };

  const savePartialStatus = async (batch: ExportBatch, updates: ImportStatusUpdateItem[]) => {
    await run(async () => {
      setDialogError(null);
      setNotice(null);
      try {
        const updated = await api.updateImportStatus(batch.id, updates, { changeRefused: true });
        setOlderBatches((old) => old.map((item) => (item.id === batch.id ? updated.batch : item)));
        setRefusalBatch(null);
        await reload();
        const refusedIds = new Set(updates.filter((item) => item.status === 'refused').map((item) => item.signed_entry_id));
        const refusedCount = refusedIds.size;
        const retryableRefusedCount = updated.batch.entries.filter(
          (entry) => refusedIds.has(entry.signed_entry_id) && entry.can_retry,
        ).length;
        const waitingCount = updates.filter((item) => item.status === 'downloaded').length;
        setNotice({
          text: refusedCount > 0
            ? retryableRefusedCount === refusedCount
              ? `Saved import results: ${refusedCount} ${refusedCount === 1 ? 'entry' : 'entries'} marked refused and ready to retry.`
              : retryableRefusedCount > 0
                ? `Saved import results: ${refusedCount} entries marked refused (${retryableRefusedCount} ready to retry; check earlier downloads above for the rest).`
                : `Saved import results: ${refusedCount} ${refusedCount === 1 ? 'entry' : 'entries'} marked refused. Check earlier downloads above before downloading again.`
            : waitingCount > 0
              ? `Saved import results for ${batch.filename}.`
              : `Marked ${batch.filename} as imported into QuickBooks.`,
        });
        statusRef.current?.focus();
      } catch (problem) {
        setDialogError(errorMessage(problem, 'Could not save the import status. Try again.'));
      }
    });
  };

  const activeMeta = editionMeta(edition);
  const changedNoticeList = Object.entries(changedNotices);

  return (
    <div className="space-y-4">
      <section aria-labelledby="books-edition-title" className={panel}>
        <h2 id="books-edition-title" className="text-lg font-semibold">QuickBooks edition</h2>
        <p className="mt-1 text-sm text-gray-600">Remembered for this client. Online comes first; switch to Desktop for clients who use QuickBooks on a computer.</p>
        <div role="radiogroup" aria-label="QuickBooks edition" className="mt-3 flex flex-wrap gap-2">
          {EDITIONS.map((option) => {
            const checked = edition === option.key;
            return (
              <button
                key={option.key}
                type="button"
                role="radio"
                aria-checked={checked}
                disabled={!canChangeEdition}
                onClick={() => chooseEdition(option.key)}
                className={`min-h-11 rounded-lg border px-4 py-2 text-left text-sm font-medium ${
                  checked
                    ? 'border-primary-600 bg-primary-50 text-primary-900'
                    : 'border-gray-300 bg-white text-gray-800 hover:bg-gray-50'
                }`}
              >
                {option.label}
              </button>
            );
          })}
        </div>
        <p role="status" className="mt-2 min-h-5 text-sm text-green-900">{editionNote}</p>
      </section>

      <section aria-labelledby="books-export-pick-title" className={panel}>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h2 id="books-export-pick-title" className="text-lg font-semibold">Pick signed entries</h2>
          {visibleSelectable.length > 0 && (
            <Button variant="ghost" className={target} onClick={selectAllVisible}>
              {allShownSelected ? 'Clear shown' : 'Select shown'}
            </Button>
          )}
        </div>

        <p className="mt-2 text-sm text-gray-600">
          Cornerstone fills the Name column only on Accounts Receivable and Accounts Payable accounts (named Accounts Receivable, Accounts Payable, A/R, or A/P). If two people or businesses share a name, the one added first keeps it and the other gets an ID after it (like #12 or #P12). Renaming either one can change both names in later files, so check the names below before you import.
        </p>

        <div role="group" aria-label="Filter signed entries"
          className="mt-3 flex gap-2 overflow-x-auto whitespace-nowrap pb-1 [scrollbar-width:none]">
          {FILTER_CHIPS.map((chip) => {
            const count = filterEntries(entries, chip.key).length;
            const active = filter === chip.key;
            return (
              <button
                key={chip.key}
                type="button"
                aria-pressed={active}
                onClick={() => setFilter(chip.key)}
                className={`min-h-11 shrink-0 snap-start rounded-full border px-4 text-sm font-medium ${
                  active
                    ? 'border-primary-600 bg-primary-600 text-white'
                    : 'border-gray-300 bg-white text-gray-800 hover:bg-gray-50'
                }`}
              >
                {chip.label} ({count})
              </button>
            );
          })}
        </div>

        {loading && <p role="status" className="mt-3 text-sm text-gray-600">Loading signed entries…</p>}
        {error && (
          <div className="mt-3 space-y-2">
            <p role="alert">{error}</p>
            <Button className={target} onClick={() => void reload()}>Try again</Button>
          </div>
        )}

        {notice && (
          <p
            ref={statusRef}
            tabIndex={-1}
            role={notice.error ? 'alert' : 'status'}
            className={`mt-3 rounded-lg p-3 text-sm ${notice.error ? 'bg-red-50 text-red-900' : 'bg-green-50 text-green-950'}`}
          >
            {notice.text}
          </p>
        )}

        {changedNoticeList.length > 0 && (
          <div role="alert" className="mt-3 space-y-1 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
            {changedNoticeList.map(([id, text]) => (
              <p key={id}>{text}</p>
            ))}
          </div>
        )}

        {payrollChangedEntries.length > 0 && (
          <p role="status" className="mt-3 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
            Payroll changed after signing for {payrollChangedEntries.map((entry) => exportEntryTitle(entry)).join(', ')}. Those entries can’t be ticked — open Paydays to withdraw them and sign the new ones.
          </p>
        )}

        {selectionLimitNote && (
          <p role="status" className="mt-3 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
            {selectionLimitNote}
          </p>
        )}

        {data && (visibleEntries.length === 0 ? (
          <p className="mt-3 text-sm text-gray-600">
            {entries.length === 0
              ? 'No signed entries yet. Open a payday and sign its entry first.'
              : 'No signed entries match this filter.'}
          </p>
        ) : (
          <ul className="mt-3 divide-y divide-gray-200">
            {visibleEntries.map((entry) => {
              const checked = activeSelected.includes(entry.id);
              const blocked = isEntryBlocked(entry);
              const atLimit = !checked && activeSelected.length >= maxEntries;
              const disabled = blocked || atLimit;
              const onlineBlockers = edition === 'quickbooks_online' ? (entry.online_blockers ?? []) : [];
              const desktopBlockers = edition === 'quickbooks_desktop' ? (entry.desktop_blockers ?? []) : [];
              const missingNames = entry.missing_name_warnings ?? [];
              const priorRevs = entry.prior_revision_exports ?? [];
              return (
                <li key={entry.id} className="py-2">
                  <label className={`flex min-h-11 items-start gap-3 rounded-lg p-2 ${disabled ? 'cursor-not-allowed bg-gray-50 opacity-80' : 'cursor-pointer hover:bg-gray-50'}`}>
                    <input
                      type="checkbox"
                      checked={checked}
                      disabled={disabled}
                      onChange={() => toggleEntry(entry)}
                      className="mt-1 size-5 shrink-0 rounded border-gray-400"
                    />
                    <span className="min-w-0 flex-1 space-y-1 break-words text-sm">
                      <span className="block font-semibold text-gray-950">{exportEntryTitle(entry)}</span>
                      <span className="block text-gray-600">
                        {exportStatusLine(entry)}
                      </span>
                      {entry.payroll_changed && (
                        <span className="block font-medium text-red-900">
                          Payroll changed after this was signed for {exportEntryTitle(entry)}. Open Paydays to withdraw it and sign the new one.
                        </span>
                      )}
                      {priorRevs.length > 0 && (
                        <span className="block text-amber-900">
                          {priorRevisionSummary(priorRevs)}
                        </span>
                      )}
                      {onlineBlockers.map((blocker, idx) => (
                        <span key={idx} className="block font-medium text-red-900">
                          Can’t go in a QuickBooks Online file: {blocker}
                        </span>
                      ))}
                      {desktopBlockers.map((blocker, idx) => (
                        <span key={idx} className="block font-medium text-red-900">
                          Can’t go in a QuickBooks Desktop file: {blocker}
                        </span>
                      ))}
                      {missingNames.map((warning, idx) => (
                        <span key={idx} className="block text-amber-900">
                          {warning}
                        </span>
                      ))}
                      {entry.kind !== 'payday' && entry.date.slice(0, 4) !== entry.pay_date.slice(0, 4) && (
                        <span className="block text-amber-900">
                          Void dated {formatDate(entry.date)}, in a different year from its {formatDate(entry.pay_date)} payday.
                        </span>
                      )}
                    </span>
                    <span className="shrink-0 text-right text-sm font-semibold tabular-nums text-gray-950">
                      {money(entry.debit_cents)}
                    </span>
                  </label>
                </li>
              );
            })}
          </ul>
        ))}

        {hasMoreEntries && (
          <div className="mt-3">
            <Button variant="secondary" className={target} loading={loadingOlderEntries} onClick={loadOlderEntries}>
              Show older entries
            </Button>
          </div>
        )}

        {data && entries.length > 0 && (
          <div className="mt-4 space-y-3 border-t border-gray-200 pt-4">
            <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
              <p className="font-semibold text-gray-950">
                {selectedEntries.length} {selectedEntries.length === 1 ? 'entry' : 'entries'} selected
                {selectedEntries.length >= maxEntries ? ` (limit ${maxEntries} per file)` : ''}
              </p>
              <p className="tabular-nums text-gray-700">
                Debits {money(totalDebitCents)} · Credits {money(totalCreditCents)}
              </p>
            </div>

            {selectedQuickBooksNames.length > 0 && (
              <div className="space-y-1.5 rounded-lg border border-gray-200 bg-gray-50 p-3 text-sm">
                <p className="font-semibold text-gray-950">Names to set up in QuickBooks first</p>
                <p className="text-xs text-gray-600">
                  These exact names go into the Name column for the ticked paydays. Make sure each one exists in {activeMeta.short} first.
                </p>
                <ul className="flex flex-wrap gap-2 pt-1">
                  {selectedQuickBooksNames.map((name) => (
                    <li key={name} className="rounded-md border border-gray-300 bg-white px-2.5 py-1 font-mono text-xs text-gray-900">
                      {name}
                    </li>
                  ))}
                </ul>
              </div>
            )}

            {repeatSelected.length > 0 && (
              <div className="space-y-3 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
                <p className="font-medium">
                  Confirm each entry below before downloading:
                </p>
                <ul className="space-y-2">
                  {repeatSelected.map((entry) => {
                    const isConfirmed = activeConfirmedRepeats.includes(entry.id);
                    const priorRevs = entry.prior_revision_exports ?? [];
                    return (
                      <li key={entry.id}>
                        <label className="flex min-h-11 cursor-pointer items-start gap-2 font-medium">
                          <input
                            type="checkbox"
                            checked={isConfirmed}
                            onChange={() => toggleConfirmRepeat(entry)}
                            className="mt-1 size-5 shrink-0 rounded border-amber-700"
                          />
                          <span className="min-w-0 break-words">
                            {repeatConfirmationText(entry, priorRevs, edition)}
                          </span>
                        </label>
                      </li>
                    );
                  })}
                </ul>
              </div>
            )}

            <div className="flex flex-wrap items-center gap-3">
              <Button
                className={target}
                loading={saving}
                disabled={
                  !canDownload
                  || selectedEntries.length === 0
                  || selectedEntries.length > maxEntries
                  || !allRepeatsConfirmed
                }
                onClick={() => {
                  const confirmedSet = new Set(activeConfirmedRepeats);
                  download({
                    entries: selectedEntries.map((entry) => ({
                      signed_entry_id: entry.id,
                      seen_token: savedTokens[entry.id] ?? '',
                      ...(confirmedSet.has(entry.id) ? { confirmed: true } : {}),
                    })),
                  });
                }}
              >
                <Download aria-hidden className="size-4" />
                {activeMeta.button}
              </Button>
              {!canDownload && (
                <p className="text-sm text-gray-600">
                  {readOnly ? 'Exit View as to download a QuickBooks file.' : 'Exit Sign in as to download a QuickBooks file.'}
                </p>
              )}
            </div>
          </div>
        )}
      </section>

      <ImportSteps edition={edition} />

      {data && (
        <section aria-labelledby="books-recent-downloads-title" className={panel}>
          <h2 id="books-recent-downloads-title" className="text-lg font-semibold">Recent downloads</h2>
          {allBatches.length === 0 ? (
            <p className="mt-2 text-sm text-gray-600">No QuickBooks files downloaded yet.</p>
          ) : (
            <>
              <ul className="mt-3 divide-y divide-gray-200">
                {allBatches.map((batch) => {
                  const sentEntries = batch.entries.filter((entry) => entry.import_status !== 'not_sent');
                  const allNotSent = batch.entries.length > 0 && sentEntries.length === 0;
                  const allNeverArrived = sentEntries.length > 0 && sentEntries.every((entry) => entry.import_status === 'never_arrived');
                  const waitingEntries = sentEntries.filter((entry) => entry.import_status === 'downloaded');
                  const allWaiting = batch.entries.length > 0 && waitingEntries.length === batch.entries.length;
                  const refusedEntries = sentEntries.filter((entry) => entry.import_status === 'refused');
                  const retryable = sentEntries.filter((entry) => entry.can_retry);
                  const blockedRetries = refusedEntries.filter((entry) => !entry.can_retry && !entry.withdrawn);
                  return (
                    <li key={batch.id} className="space-y-3 py-4 first:pt-1">
                      <div className="flex flex-wrap items-start justify-between gap-2">
                        <div className="min-w-0 space-y-1 break-words">
                          <p className="font-semibold text-gray-950">{batch.filename}</p>
                          <p className="text-sm text-gray-600">
                            {editionMeta(batch.edition).label} · {allNotSent ? 'Started' : 'Downloaded'} {formatGuamDateTimeShort(batch.downloaded_at)} by {batch.downloaded_by}
                          </p>
                          <p className="text-sm tabular-nums text-gray-700">
                            {batch.entry_count} {batch.entry_count === 1 ? 'entry' : 'entries'}
                            {batch.file_count > 1 ? ` · ${batch.file_count} files` : ''}
                            {' · '}Debits {money(batch.debit_cents)} · Credits {money(batch.credit_cents)}
                          </p>
                        </div>
                        {canDownload && sentEntries.length > 0 && (
                          <div className="flex flex-wrap gap-2">
                            {waitingEntries.length > 0 && (
                              <Button variant="secondary" className={target} disabled={saving} onClick={() => markWaitingImported(batch)}>
                                I imported this
                              </Button>
                            )}
                            <Button
                              variant="secondary"
                              className={target}
                              disabled={saving}
                              onClick={() => {
                                setDialogError(null);
                                setRefusalBatch(batch);
                              }}
                            >
                              {allNeverArrived ? 'Correct result' : 'QuickBooks refused some'}
                            </Button>
                            {allWaiting && (
                              <Button variant="ghost" className={target} disabled={saving} onClick={() => setNeverArrivedBatch(batch)}>
                                I never got this file
                              </Button>
                            )}
                            {retryable.length > 0 && (
                              <Button
                                className={target}
                                disabled={saving}
                                onClick={() => download({
                                  entries: retryable.map((entry) => ({
                                    signed_entry_id: entry.signed_entry_id,
                                    seen_token: entry.seen_token ?? '',
                                  })),
                                  retry_batch_id: batch.id,
                                })}
                              >
                                Retry {retryable.length} refused {retryable.length === 1 ? 'entry' : 'entries'}
                              </Button>
                            )}
                          </div>
                        )}
                      </div>

                      {canDownload && allWaiting && (
                        <p className="text-xs text-gray-600">
                          If the file never reached you, choose I never got this file.
                        </p>
                      )}

                      {refusedEntries.length > 0 && (
                        <p className="rounded-lg bg-amber-50 p-3 text-xs text-amber-950">
                          If QuickBooks refused an account name: fix the name in QuickBooks and retry this file, or fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign the entry again.
                          {blockedRetries.length > 0 && ' If an earlier download was never marked, pick and confirm the entry in the list above after checking QuickBooks.'}
                        </p>
                      )}

                      <ul className="space-y-1.5 rounded-lg bg-gray-50 p-3 text-sm">
                        {batch.entries.map((entry) => (
                          <li key={entry.id} className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
                            <span className="min-w-0 break-words">
                              <span className="font-mono font-medium text-gray-900">{entry.journal_number}</span>
                              {' · '}
                              <span>{batchEntryTitle(entry)}</span>
                              {entry.withdrawn && <span className="font-medium text-amber-900"> · Withdrawn</span>}
                              {entry.re_export && <span className="text-gray-600"> · Repeat download</span>}
                            </span>
                            <span className="shrink-0 tabular-nums text-gray-700">
                              {money(entry.debit_cents)} · {batchEntryStatus(entry, batch)}
                            </span>
                            {entry.import_note && (
                              <span className="w-full break-words text-xs text-amber-900">Note: {entry.import_note}</span>
                            )}
                          </li>
                        ))}
                      </ul>

                      <details className="text-xs text-gray-600">
                        <summary className="min-h-11 cursor-pointer py-3 font-medium text-gray-700">File details</summary>
                        <p className="break-all font-mono">SHA-256: {batch.file_fingerprint}</p>
                      </details>
                    </li>
                  );
                })}
              </ul>
              {hasMoreBatches && (
                <div className="mt-4">
                  <Button variant="secondary" className={target} loading={loadingOlder} onClick={loadOlderBatches}>
                    Show older
                  </Button>
                </div>
              )}
            </>
          )}
        </section>
      )}

      {neverArrivedBatch && (
        <Dialog open onOpenChange={(open) => { if (!open && !saving) setNeverArrivedBatch(null); }} dismissOnEscape={!saving}>
          <DialogContent>
            <DialogHeader>
              <DialogTitle>I never got this file</DialogTitle>
              <DialogDescription>
                Only choose this if the file never reached you. If it is in your Downloads folder, or someone brought it into QuickBooks, don’t choose this.
              </DialogDescription>
            </DialogHeader>
            <p className="mt-2 text-sm text-gray-700">
              {neverArrivedBatch.filename} will stay recorded as an earlier download and require a repeat confirmation before downloading again.
            </p>
            <DialogFooter className="mt-4 gap-2">
              <Button type="button" variant="secondary" className={target} disabled={saving} onClick={() => setNeverArrivedBatch(null)}>
                Cancel
              </Button>
              <Button type="button" className={target} loading={saving} onClick={() => markBatchNeverArrived(neverArrivedBatch)}>
                I never got this file
              </Button>
            </DialogFooter>
          </DialogContent>
        </Dialog>
      )}

      {refusalBatch && (
        <ImportOutcomeDialog
          batch={refusalBatch}
          saving={saving}
          errorText={dialogError}
          onClose={() => {
            setDialogError(null);
            setRefusalBatch(null);
          }}
          onSave={(updates) => void savePartialStatus(refusalBatch, updates)}
        />
      )}
    </div>
  );
}

function ImportSteps({ edition }: { edition: QuickBooksEdition }) {
  return (
    <section aria-labelledby="books-import-steps-title" className={panel}>
      <h2 id="books-import-steps-title" className="text-lg font-semibold">
        How to import into {editionMeta(edition).short}
      </h2>
      {edition === 'quickbooks_online' ? (
        <ol className="mt-2 list-decimal space-y-2 pl-5 text-sm text-gray-800">
          <li>Make sure every account, and every person or agency listed above for the Name column, already exists in QuickBooks Online with the exact same name (use Parent:Subaccount for subaccounts).</li>
          <li>In QuickBooks Online, open <strong>Settings (Gear)</strong> → <strong>Account and settings</strong> → <strong>Advanced</strong> → <strong>Other preferences</strong> and turn on <strong>Warn if duplicate journal number is used</strong>. Temporarily turn off account numbers before importing.</li>
          <li>Open <strong>Settings (Gear)</strong> → <strong>Import Data</strong> → <strong>Journal Entries</strong>, upload the CSV file (if you downloaded a ZIP, unzip it and import each CSV file in order), match the columns (JournalNo, JournalDate, AccountName, Description, Debits, Credits, Name), and choose date format <strong>MM/DD/YYYY</strong>.</li>
          <li>Turn account numbers back on if you use them, then mark the result under Recent downloads below.</li>
        </ol>
      ) : (
        <ol className="mt-2 list-decimal space-y-2 pl-5 text-sm text-gray-800">
          <li>Back up your QuickBooks Desktop company file, switch to <strong>Single-User Mode</strong>, and make sure every account, and every person or agency listed above for the Name column, already exists in QuickBooks Desktop with the exact same name (IIF can create new accounts if a name is different).</li>
          <li>In QuickBooks Desktop, open <strong>File</strong> → <strong>Utilities</strong> → <strong>Import</strong> → <strong>IIF Files</strong>, click <strong>Import IIF</strong>, and pick the downloaded <code>.iif</code> file. Do not choose “Import it for me. I’ll fix it later.”</li>
          <li>Review QuickBooks Desktop’s import results and check any error file for refused entries. QuickBooks Desktop does not check for duplicate journal numbers, so check before importing an entry more than once.</li>
          <li>Come back here and mark which entries imported or if QuickBooks refused any, so you can retry only the missing ones.</li>
        </ol>
      )}
    </section>
  );
}

function ImportOutcomeDialog({ batch, saving, errorText, onClose, onSave }: {
  batch: ExportBatch;
  saving: boolean;
  errorText: string | null;
  onClose: () => void;
  onSave: (updates: ImportStatusUpdateItem[]) => void;
}) {
  const sentEntries = batch.entries.filter((entry) => entry.import_status !== 'not_sent');
  // Nothing is chosen by default so unchecked entries are never silently flipped to imported.
  const [statuses, setStatuses] = useState<Partial<Record<number, StaffImportOutcome>>>({});
  const [notes, setNotes] = useState<Record<number, string>>(() =>
    Object.fromEntries(sentEntries.map((entry) => [entry.signed_entry_id, entry.import_note ?? ''])),
  );

  const chosenUpdates: ImportStatusUpdateItem[] = sentEntries.flatMap((entry) => {
    const picked = statuses[entry.signed_entry_id];
    if (!picked) return [];
    return [{
      signed_entry_id: entry.signed_entry_id,
      status: picked,
      note: picked === 'refused' ? notes[entry.signed_entry_id]?.trim() || undefined : undefined,
    }];
  });

  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (chosenUpdates.length === 0) return;
    onSave(chosenUpdates);
  };

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) onClose(); }} dismissOnEscape={!saving}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>QuickBooks import results</DialogTitle>
          <DialogDescription>
            Choose a result for each entry you want to update in {batch.filename}. Entries you leave unselected keep their current status.
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={submit} className="mt-4 space-y-4">
          <ul className="max-h-72 space-y-3 overflow-y-auto pr-1">
            {sentEntries.map((entry) => {
              const status = statuses[entry.signed_entry_id];
              return (
                <li key={entry.id} className="space-y-2 rounded-lg border border-gray-200 p-3 text-sm">
                  <p className="font-semibold text-gray-950">
                    <span className="font-mono">{entry.journal_number}</span> · {batchEntryTitle(entry)} ({money(entry.debit_cents)})
                    {entry.withdrawn && <span className="text-amber-900"> · Withdrawn</span>}
                  </p>
                  <p className="text-xs text-gray-600">Current status: {batchEntryStatus(entry, batch)}</p>
                  <div className="flex flex-wrap gap-3">
                    {(entry.import_status === 'never_arrived'
                      ? ([
                          ['imported', 'Imported'],
                          ['refused', 'QuickBooks refused'],
                        ] as const)
                      : ([
                          ['imported', 'Imported'],
                          ['refused', 'QuickBooks refused'],
                          ['downloaded', 'Not imported yet'],
                        ] as const)
                    ).map(([option, label]) => (
                      <label key={option} className="flex min-h-11 cursor-pointer items-center gap-2">
                        <input
                          type="radio"
                          name={`outcome-${entry.signed_entry_id}`}
                          checked={status === option}
                          onChange={() => setStatuses((old) => ({ ...old, [entry.signed_entry_id]: option }))}
                          className="size-4"
                        />
                        <span>{label}</span>
                      </label>
                    ))}
                  </div>
                  {status === 'refused' && (
                    <div className="space-y-1.5">
                      <label className="grid gap-1 text-xs font-medium text-gray-700">
                        What QuickBooks said (optional)
                        <input
                          className={field}
                          maxLength={500}
                          value={notes[entry.signed_entry_id] ?? ''}
                          onChange={(event) => setNotes((old) => ({ ...old, [entry.signed_entry_id]: event.target.value }))}
                          placeholder="For example: Account name not found"
                        />
                      </label>
                      <p className="text-xs text-amber-900">
                        If QuickBooks refused an account name, fix the name in QuickBooks and retry, or fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again.
                      </p>
                    </div>
                  )}
                </li>
              );
            })}
          </ul>
          {errorText && (
            <p role="alert" className="rounded-lg bg-red-50 p-3 text-sm text-red-900">
              {errorText}
            </p>
          )}
          <DialogFooter className="gap-2">
            <Button type="button" variant="secondary" className={target} disabled={saving} onClick={onClose}>Cancel</Button>
            <Button type="submit" className={target} loading={saving} disabled={chosenUpdates.length === 0}>Save results</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function describeChangedEntry(entry: ExportableEntry | undefined) {
  if (!entry) return 'this page was refreshed';
  const priorImported = (entry.prior_revision_exports ?? []).find((item) => item.import_status === 'imported');
  if (entry.export_status === 'imported') {
    return `now marked imported (${entry.journal_number ?? 'in QuickBooks'})`;
  }
  if (priorImported) {
    return `earlier version ${priorImported.journal_number} is now marked imported`;
  }
  if (entry.export_status === 'never_arrived') {
    return `marked never arrived (${entry.journal_number ?? 'in a file'})${entry.latest_export?.import_status_updated_by ? ` by ${entry.latest_export.import_status_updated_by}` : ''}`;
  }
  if (entry.export_status === 'downloaded') {
    return `now downloaded (${entry.journal_number ?? 'in a file'})${entry.latest_export?.by ? ` by ${entry.latest_export.by}` : ''}`;
  }
  if (entry.export_status === 'refused') {
    return `now marked refused (${entry.journal_number ?? 'in a file'})`;
  }
  return 'download status changed';
}

function needsRepeatConfirmation(entry: ExportableEntry) {
  return entry.export_status !== 'not_exported' || (entry.prior_revision_exports?.length ?? 0) > 0;
}

function allPriorDownloadsRefused(priorRevs: NonNullable<ExportableEntry['prior_revision_exports']>) {
  return priorRevs.length > 0 && priorRevs.every((item) => item.all_refused ?? item.import_status === 'refused');
}

function priorRevisionSummary(priorRevs: NonNullable<ExportableEntry['prior_revision_exports']>) {
  const nums = Array.from(new Set(priorRevs.map((item) => item.journal_number))).join(', ');
  if (allPriorDownloadsRefused(priorRevs)) {
    return `Earlier signed version (${nums}) was marked refused and shouldn’t be in QuickBooks. Take a look before including this version.`;
  }
  if (priorRevs.some((item) => item.import_status === 'imported')) {
    return `Earlier signed version (${nums}, marked imported) was in a QuickBooks file. Delete or reverse ${nums} in QuickBooks first.`;
  }
  if (priorRevs.some((item) => item.import_status === 'downloaded')) {
    return `Earlier signed version (${nums}) had at least one download that was never marked. Check QuickBooks and delete or reverse ${nums} if it was imported.`;
  }
  const na = priorRevs.find((item) => item.import_status === 'never_arrived');
  if (na) {
    return `Earlier signed version (${nums}): A file was started by ${na.by} on ${signerDate(na.at)}. ${na.marked_by ?? 'Someone'} said it never arrived. Check QuickBooks before you download again.`;
  }
  return `Earlier signed version (${nums}) was in a QuickBooks file. Check QuickBooks before you download again.`;
}

function repeatConfirmationText(
  entry: ExportableEntry,
  priorRevs: NonNullable<ExportableEntry['prior_revision_exports']>,
  edition: QuickBooksEdition,
) {
  const title = exportEntryTitle(entry);
  if (entry.export_status === 'never_arrived') {
    const num = entry.journal_number ?? 'earlier download';
    return `Yes, include ${title} (${num}) again — a file was started earlier and marked never arrived, and I checked QuickBooks first.`;
  }
  if (entry.export_status === 'downloaded') {
    const num = entry.journal_number ?? 'earlier download';
    const who = entry.latest_export?.by ? ` by ${entry.latest_export.by}` : '';
    if (edition === 'quickbooks_online') {
      return `Yes, include ${title} (${num}) again — an earlier download${who} was never marked; it uses the same journal number so QuickBooks Online can warn about a repeat.`;
    }
    return `Yes, include ${title} (${num}) again — an earlier download${who} was never marked, and QuickBooks Desktop does not block duplicate journal numbers, so I checked QuickBooks first.`;
  }
  if (entry.export_status !== 'not_exported') {
    const num = entry.journal_number ?? 'earlier download';
    if (edition === 'quickbooks_online') {
      return `Yes, include ${title} (${num}) again — it uses the same journal number so QuickBooks Online can warn about a repeat.`;
    }
    return `Yes, include ${title} (${num}) again — QuickBooks Desktop does not block duplicate journal numbers, so I checked QuickBooks first.`;
  }
  const nums = Array.from(new Set(priorRevs.map((item) => item.journal_number))).join(', ');
  if (allPriorDownloadsRefused(priorRevs)) {
    return `Yes, include ${title} — earlier journal ${nums} was marked refused and I checked that it is not in QuickBooks.`;
  }
  return `Yes, include ${title} — I deleted or reversed earlier journal ${nums} in QuickBooks (or confirmed it was not imported).`;
}

function filterEntries(entries: ExportableEntry[], filter: FilterChip): ExportableEntry[] {
  switch (filter) {
    case 'ready': return entries.filter((entry) => entry.export_status === 'not_exported' || entry.export_status === 'refused' || entry.export_status === 'never_arrived');
    case 'in_file': return entries.filter((entry) => entry.export_status === 'downloaded' || entry.export_status === 'never_arrived');
    case 'imported': return entries.filter((entry) => entry.export_status === 'imported');
    case 'refused': return entries.filter((entry) => entry.export_status === 'refused');
    case 'all': return entries;
  }
}

function editionMeta(edition: QuickBooksEdition) {
  return EDITIONS.find((item) => item.key === edition) ?? EDITIONS[0];
}

function exportEntryTitle(entry: ExportableEntry) {
  const paydayText = withRunType(`${formatDate(entry.pay_date)} payday`, {
    id: entry.pay_period_id,
    pay_date: entry.pay_date,
    start_date: entry.start_date ?? entry.pay_date,
    end_date: entry.end_date ?? entry.pay_date,
    run_type: entry.run_type,
  });
  if (entry.kind === 'payday') return paydayText;
  return `${entryName(entry)} · ${formatDate(entry.date)} (${paydayText})`;
}

function exportStatusLine(entry: ExportableEntry) {
  switch (entry.export_status) {
    case 'not_exported':
      return `Signed ${signerDate(entry.signed_at)} by ${entry.signed_by} · Not downloaded yet`;
    case 'downloaded':
      return `Already in a file (${entry.journal_number})${entry.latest_export ? ` · Downloaded ${signerDate(entry.latest_export.at)} by ${entry.latest_export.by} (never marked)` : ''}`;
    case 'imported':
      return `Imported into QuickBooks (${entry.journal_number})`;
    case 'refused': {
      const priorBlocksRetry = (entry.prior_revision_exports ?? []).some(
        (item) => !(item.all_refused ?? item.import_status === 'refused'),
      );
      const suffix = priorBlocksRetry ? ' — check the earlier version below before downloading again' : ' — ready to retry';
      return `QuickBooks refused (${entry.journal_number})${suffix}${entry.latest_export?.import_note ? ` · ${entry.latest_export.import_note}` : ''}`;
    }
    case 'never_arrived':
      return entry.latest_export
        ? `A file was started by ${entry.latest_export.by} on ${signerDate(entry.latest_export.at)}. ${entry.latest_export.import_status_updated_by ?? 'Someone'} said it never arrived. Check QuickBooks before you download again.`
        : `Marked never arrived (${entry.journal_number}). Check QuickBooks before you download again.`;
  }
}

function batchEntryTitle(entry: ExportBatchEntry) {
  if (!entry.kind || !entry.date) return `Signed entry #${entry.signed_entry_id}`;
  if (entry.kind === 'payday') {
    const label = `${formatDate(entry.date)} payday`;
    return entry.run_type ? `${label} · ${entry.run_type === 'correction' ? 'Correction' : 'Bonus'}` : label;
  }
  return `${entryName({ kind: entry.kind, source_id: entry.source_id ?? 0, person: entry.person })} · ${formatDate(entry.date)}`;
}

function batchEntryStatus(entry: ExportBatchEntry, batch?: ExportBatch) {
  switch (entry.import_status) {
    case 'imported': return 'Imported';
    case 'refused': return 'Refused by QuickBooks';
    case 'never_arrived':
      return batch
        ? `A file was started by ${batch.downloaded_by} on ${signerDate(batch.downloaded_at)}. ${entry.import_status_updated_by ?? 'Someone'} said it never arrived.`
        : 'Marked never arrived';
    case 'not_sent': return 'No file was sent';
    case 'downloaded': return 'Waiting to import';
  }
}
