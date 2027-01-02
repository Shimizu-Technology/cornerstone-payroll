import { useCallback, useMemo, useRef, useState, type FormEvent } from 'react';
import { Download } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatDate } from '@/lib/display-date';
import { formatGuamDateTimeShort } from '@/lib/utils';
import type {
  BooksApi, ExportBatch, ExportBatchEntry, ExportableEntry, ImportStatusUpdateItem, QuickBooksEdition,
} from '@/services/books';
import { entryName, errorMessage, field, money, panel, signerDate, target, useBooksLoad, useBooksSave, withRunType } from './review';

type FilterChip = 'ready' | 'all' | 'in_file' | 'imported' | 'refused';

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
  const load = useCallback((signal: AbortSignal) => api.exports(signal), [api]);
  const { data, error, loading, reload } = useBooksLoad(load, 'Could not load QuickBooks files. Try again.');
  const [editionOverride, setEditionOverride] = useState<QuickBooksEdition | null>(null);
  const [editionNote, setEditionNote] = useState('');
  const [filter, setFilter] = useState<FilterChip>('ready');
  const [selectedIds, setSelectedIds] = useState<number[]>([]);
  const [confirmRepeat, setConfirmRepeat] = useState(false);
  const [notice, setNotice] = useState<{ text: string; error?: boolean } | null>(null);
  const [refusalBatch, setRefusalBatch] = useState<ExportBatch | null>(null);
  const { saving, run } = useBooksSave();
  const statusRef = useRef<HTMLParagraphElement>(null);

  const edition: QuickBooksEdition = editionOverride ?? data?.edition ?? 'quickbooks_online';
  const canDownload = !support && !readOnly && data?.can_export !== false;
  const canChangeEdition = !readOnly;

  const entries = useMemo(() => data?.signed_entries ?? [], [data?.signed_entries]);
  const visibleEntries = useMemo(() => filterEntries(entries, filter), [entries, filter]);

  const activeSelected = useMemo(() => {
    const valid = new Set(entries.map((entry) => entry.id));
    return selectedIds.filter((id) => valid.has(id));
  }, [entries, selectedIds]);

  const selectedEntries = useMemo(() => {
    const picked = new Set(activeSelected);
    return entries.filter((entry) => picked.has(entry.id));
  }, [entries, activeSelected]);

  const alreadyExportedSelected = useMemo(
    () => selectedEntries.filter((entry) => entry.export_status !== 'not_exported'),
    [selectedEntries],
  );

  const totalDebitCents = selectedEntries.reduce((sum, entry) => sum + entry.debit_cents, 0);
  const totalCreditCents = selectedEntries.reduce((sum, entry) => sum + entry.credit_cents, 0);

  const chooseEdition = (next: QuickBooksEdition) => {
    if (!canChangeEdition || next === edition) return;
    setEditionOverride(next);
    setEditionNote('Saving…');
    void api.saveEdition(next).then(
      () => setEditionNote(`Saved ${editionMeta(next).short} for this client.`),
      (problem) => {
        setEditionOverride(null);
        setEditionNote('');
        setNotice({ text: errorMessage(problem, 'Could not save the QuickBooks edition. Try again.'), error: true });
      },
    );
  };

  const toggleEntry = (id: number) => {
    setNotice(null);
    setSelectedIds((old) => (old.includes(id) ? old.filter((item) => item !== id) : [...old, id]));
    setConfirmRepeat(false);
  };

  const selectAllVisible = () => {
    setNotice(null);
    const ids = visibleEntries.map((entry) => entry.id);
    const allPicked = ids.length > 0 && ids.every((id) => activeSelected.includes(id));
    if (allPicked) {
      setSelectedIds((old) => old.filter((id) => !ids.includes(id)));
    } else {
      setSelectedIds((old) => Array.from(new Set([...old, ...ids])));
    }
    setConfirmRepeat(false);
  };

  const download = (request: {
    signed_entry_ids: number[];
    include_already_exported?: boolean;
    retry_batch_id?: number;
  }) => {
    void run(async () => {
      setNotice(null);
      try {
        const result = await api.downloadExport({ edition, ...request });
        const fallbackName = edition === 'quickbooks_desktop' ? 'quickbooks-desktop-journals.iif' : 'quickbooks-online-journals.csv';
        const filename = result.filename || fallbackName;
        triggerBrowserDownload(result.blob, filename);
        setSelectedIds([]);
        setConfirmRepeat(false);
        await reload();
        setNotice({
          text: `Downloaded ${filename} (${request.signed_entry_ids.length} ${request.signed_entry_ids.length === 1 ? 'entry' : 'entries'}). Follow the steps below to import it, then mark the result under Recent downloads.`,
        });
        statusRef.current?.focus();
      } catch (problem) {
        setNotice({ text: errorMessage(problem, 'Could not build the QuickBooks file. Try again.'), error: true });
        await reload();
        statusRef.current?.focus();
      }
    });
  };

  const markBatchImported = (batch: ExportBatch) => {
    const remaining = batch.entries.filter((entry) => entry.import_status !== 'imported');
    const targets = remaining.length ? remaining : batch.entries;
    void run(async () => {
      setNotice(null);
      try {
        await api.updateImportStatus(
          batch.id,
          targets.map((entry) => ({ signed_entry_id: entry.signed_entry_id, status: 'imported' })),
        );
        await reload();
        setNotice({ text: `Marked ${batch.filename} as imported into QuickBooks.` });
        statusRef.current?.focus();
      } catch (problem) {
        setNotice({ text: errorMessage(problem, 'Could not save the import status. Try again.'), error: true });
      }
    });
  };

  const savePartialStatus = async (batch: ExportBatch, updates: ImportStatusUpdateItem[]) => {
    await run(async () => {
      setNotice(null);
      try {
        await api.updateImportStatus(batch.id, updates);
        setRefusalBatch(null);
        await reload();
        const refusedCount = updates.filter((item) => item.status === 'refused').length;
        setNotice({
          text: refusedCount > 0
            ? `Saved import results: ${refusedCount} ${refusedCount === 1 ? 'entry' : 'entries'} marked refused and ready to retry.`
            : `Marked ${batch.filename} as imported into QuickBooks.`,
        });
        statusRef.current?.focus();
      } catch (problem) {
        setNotice({ text: errorMessage(problem, 'Could not save the import status. Try again.'), error: true });
      }
    });
  };

  const activeMeta = editionMeta(edition);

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
        {edition === 'quickbooks_desktop' ? (
          <p className="mt-2 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
            Accounts must exist in QuickBooks Desktop first, with the exact same names (including parent accounts like Payroll:Wages), because IIF can create new accounts if a name doesn’t match.
          </p>
        ) : (
          <p className="mt-2 rounded-lg bg-gray-50 p-3 text-sm text-gray-700">
            Make sure every account exists in QuickBooks Online with the exact same name (including parent accounts like Payroll:Wages). Turn off account numbers in QuickBooks settings before importing, then turn them back on after.
          </p>
        )}
      </section>

      <section aria-labelledby="books-export-pick-title" className={panel}>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h2 id="books-export-pick-title" className="text-lg font-semibold">Pick signed entries</h2>
          {visibleEntries.length > 0 && (
            <Button variant="ghost" className={target} onClick={selectAllVisible}>
              {visibleEntries.every((entry) => activeSelected.includes(entry.id)) ? 'Clear shown' : 'Select shown'}
            </Button>
          )}
        </div>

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
              return (
                <li key={entry.id} className="py-2">
                  <label className="flex min-h-11 cursor-pointer items-start gap-3 rounded-lg p-2 hover:bg-gray-50">
                    <input
                      type="checkbox"
                      checked={checked}
                      onChange={() => toggleEntry(entry.id)}
                      className="mt-1 size-5 shrink-0 rounded border-gray-400"
                    />
                    <span className="min-w-0 flex-1 space-y-0.5 break-words text-sm">
                      <span className="block font-semibold text-gray-950">{exportEntryTitle(entry)}</span>
                      <span className="block text-gray-600">
                        {exportStatusLine(entry)}
                      </span>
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

        {data && entries.length > 0 && (
          <div className="mt-4 space-y-3 border-t border-gray-200 pt-4">
            <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
              <p className="font-semibold text-gray-950">
                {selectedEntries.length} {selectedEntries.length === 1 ? 'entry' : 'entries'} selected
              </p>
              <p className="tabular-nums text-gray-700">
                Debits {money(totalDebitCents)} · Credits {money(totalCreditCents)}
              </p>
            </div>

            {alreadyExportedSelected.length > 0 && (
              <div className="space-y-2 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
                <p>
                  {alreadyExportedSelected.length === 1
                    ? `1 selected entry (${alreadyExportedSelected[0].journal_number}) is already in a file.`
                    : `${alreadyExportedSelected.length} selected entries are already in a file.`}
                  {' '}Putting it in another file uses the same journal number so QuickBooks can spot a repeat.
                </p>
                <label className="flex min-h-11 cursor-pointer items-center gap-2 font-medium">
                  <input
                    type="checkbox"
                    checked={confirmRepeat}
                    onChange={(event) => setConfirmRepeat(event.target.checked)}
                    className="size-5 shrink-0 rounded border-amber-700"
                  />
                  <span>Yes, include entries already in a file</span>
                </label>
              </div>
            )}

            <div className="flex flex-wrap items-center gap-3">
              <Button
                className={target}
                loading={saving}
                disabled={
                  !canDownload
                  || selectedEntries.length === 0
                  || (alreadyExportedSelected.length > 0 && !confirmRepeat)
                }
                onClick={() => download({
                  signed_entry_ids: selectedEntries.map((entry) => entry.id),
                  include_already_exported: alreadyExportedSelected.length > 0,
                })}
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
          {data.batches.length === 0 ? (
            <p className="mt-2 text-sm text-gray-600">No QuickBooks files downloaded yet.</p>
          ) : (
            <ul className="mt-3 divide-y divide-gray-200">
              {data.batches.map((batch) => {
                const retryable = batch.entries.filter((entry) => entry.can_retry);
                const allImported = batch.entries.every((entry) => entry.import_status === 'imported');
                return (
                  <li key={batch.id} className="space-y-3 py-4 first:pt-1">
                    <div className="flex flex-wrap items-start justify-between gap-2">
                      <div className="min-w-0 space-y-1 break-words">
                        <p className="font-semibold text-gray-950">{batch.filename}</p>
                        <p className="text-sm text-gray-600">
                          {editionMeta(batch.edition).label} · Downloaded {formatGuamDateTimeShort(batch.downloaded_at)} by {batch.downloaded_by}
                        </p>
                        <p className="text-sm tabular-nums text-gray-700">
                          {batch.entry_count} {batch.entry_count === 1 ? 'entry' : 'entries'}
                          {batch.file_count > 1 ? ` · ${batch.file_count} files` : ''}
                          {' · '}Debits {money(batch.debit_cents)} · Credits {money(batch.credit_cents)}
                        </p>
                      </div>
                      {canDownload && (
                        <div className="flex flex-wrap gap-2">
                          {!allImported && (
                            <Button variant="secondary" className={target} disabled={saving} onClick={() => markBatchImported(batch)}>
                              I imported this
                            </Button>
                          )}
                          <Button variant="secondary" className={target} disabled={saving} onClick={() => setRefusalBatch(batch)}>
                            QuickBooks refused some
                          </Button>
                          {retryable.length > 0 && (
                            <Button
                              className={target}
                              disabled={saving}
                              onClick={() => download({
                                signed_entry_ids: retryable.map((entry) => entry.signed_entry_id),
                                retry_batch_id: batch.id,
                              })}
                            >
                              Retry {retryable.length} refused {retryable.length === 1 ? 'entry' : 'entries'}
                            </Button>
                          )}
                        </div>
                      )}
                    </div>

                    <ul className="space-y-1.5 rounded-lg bg-gray-50 p-3 text-sm">
                      {batch.entries.map((entry) => (
                        <li key={entry.id} className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
                          <span className="min-w-0 break-words">
                            <span className="font-mono font-medium text-gray-900">{entry.journal_number}</span>
                            {' · '}
                            <span>{batchEntryTitle(entry)}</span>
                            {entry.re_export && <span className="text-gray-600"> · Repeat download</span>}
                          </span>
                          <span className="shrink-0 tabular-nums text-gray-700">
                            {money(entry.debit_cents)} · {batchEntryStatus(entry)}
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
          )}
        </section>
      )}

      {refusalBatch && (
        <ImportOutcomeDialog
          batch={refusalBatch}
          saving={saving}
          onClose={() => setRefusalBatch(null)}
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
          <li>Make sure every account in this file already exists in QuickBooks Online with the same name (use Parent:Subaccount for subaccounts), and temporarily turn off account numbers in QuickBooks settings.</li>
          <li>In QuickBooks Online, open <strong>Settings (Gear)</strong> → <strong>Import Data</strong> → <strong>Journal Entries</strong>, then upload the CSV file (if you downloaded a ZIP, unzip it and import each CSV file in order).</li>
          <li>Match the columns (JournalNo, JournalDate, AccountName, Description, Debits, Credits, Name), select date format <strong>MM/DD/YYYY</strong>, and finish the import.</li>
          <li>Turn account numbers back on if you use them, then mark the result under Recent downloads below.</li>
        </ol>
      ) : (
        <ol className="mt-2 list-decimal space-y-2 pl-5 text-sm text-gray-800">
          <li>Back up your QuickBooks Desktop company file, switch to <strong>Single-User Mode</strong>, and make sure every account already exists with the exact same name (IIF can create new accounts if a name is different).</li>
          <li>In QuickBooks Desktop, open <strong>File</strong> → <strong>Utilities</strong> → <strong>Import</strong> → <strong>IIF Files</strong> and pick the downloaded <code>.iif</code> file.</li>
          <li>Use the guided import check so QuickBooks separates any refused rows into a review file instead of skipping checks.</li>
          <li>Come back here and mark which entries imported or if QuickBooks refused any, so you can retry only the missing ones.</li>
        </ol>
      )}
    </section>
  );
}

function ImportOutcomeDialog({ batch, saving, onClose, onSave }: {
  batch: ExportBatch;
  saving: boolean;
  onClose: () => void;
  onSave: (updates: ImportStatusUpdateItem[]) => void;
}) {
  const [statuses, setStatuses] = useState<Record<number, 'imported' | 'refused'>>(() =>
    Object.fromEntries(batch.entries.map((entry) => [
      entry.signed_entry_id,
      entry.import_status === 'refused' ? 'refused' : 'imported',
    ])),
  );
  const [notes, setNotes] = useState<Record<number, string>>(() =>
    Object.fromEntries(batch.entries.map((entry) => [entry.signed_entry_id, entry.import_note ?? ''])),
  );

  const submit = (event: FormEvent) => {
    event.preventDefault();
    onSave(batch.entries.map((entry) => ({
      signed_entry_id: entry.signed_entry_id,
      status: statuses[entry.signed_entry_id] ?? 'imported',
      note: statuses[entry.signed_entry_id] === 'refused' ? notes[entry.signed_entry_id]?.trim() || undefined : undefined,
    })));
  };

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) onClose(); }} dismissOnEscape={!saving}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>QuickBooks import results</DialogTitle>
          <DialogDescription>
            Mark each entry in {batch.filename} as imported or refused. Refused entries can be retried in a new file with only the missing ones.
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={submit} className="mt-4 space-y-4">
          <ul className="max-h-72 space-y-3 overflow-y-auto pr-1">
            {batch.entries.map((entry) => {
              const status = statuses[entry.signed_entry_id] ?? 'imported';
              return (
                <li key={entry.id} className="space-y-2 rounded-lg border border-gray-200 p-3 text-sm">
                  <p className="font-semibold text-gray-950">
                    <span className="font-mono">{entry.journal_number}</span> · {batchEntryTitle(entry)} ({money(entry.debit_cents)})
                  </p>
                  <div className="flex flex-wrap gap-3">
                    {(['imported', 'refused'] as const).map((option) => (
                      <label key={option} className="flex min-h-11 cursor-pointer items-center gap-2">
                        <input
                          type="radio"
                          name={`outcome-${entry.signed_entry_id}`}
                          checked={status === option}
                          onChange={() => setStatuses((old) => ({ ...old, [entry.signed_entry_id]: option }))}
                          className="size-4"
                        />
                        <span>{option === 'imported' ? 'Imported' : 'QuickBooks refused'}</span>
                      </label>
                    ))}
                  </div>
                  {status === 'refused' && (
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
                  )}
                </li>
              );
            })}
          </ul>
          <DialogFooter className="gap-2">
            <Button type="button" variant="secondary" className={target} disabled={saving} onClick={onClose}>Cancel</Button>
            <Button type="submit" className={target} loading={saving}>Save results</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function filterEntries(entries: ExportableEntry[], filter: FilterChip): ExportableEntry[] {
  switch (filter) {
    case 'ready': return entries.filter((entry) => entry.export_status === 'not_exported' || entry.export_status === 'refused');
    case 'in_file': return entries.filter((entry) => entry.export_status === 'downloaded');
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
      return `Already in a file (${entry.journal_number})${entry.latest_export ? ` · Downloaded ${signerDate(entry.latest_export.at)} by ${entry.latest_export.by}` : ''}`;
    case 'imported':
      return `Imported into QuickBooks (${entry.journal_number})`;
    case 'refused':
      return `QuickBooks refused (${entry.journal_number}) — ready to retry${entry.latest_export?.import_note ? ` · ${entry.latest_export.import_note}` : ''}`;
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

function batchEntryStatus(entry: ExportBatchEntry) {
  switch (entry.import_status) {
    case 'imported': return 'Imported';
    case 'refused': return 'Refused by QuickBooks';
    case 'downloaded': return 'Waiting to import';
  }
}
