import { type ReactElement, useCallback, useEffect, useId, useRef, useState } from 'react';
import { useSearchParams } from 'react-router';
import { ArrowLeft, ExternalLink, Upload } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { Textarea } from '@/components/ui/textarea';
import { safeExternalUrl } from '@/lib/safe-url';
import { ApiError } from '@/services/api';
import {
  timekeepingStaffTimeHistoryApi as historyApi,
  type BulkAcceptUnassignedResponse,
  type HistoryEntry,
  type HistoryExportFile,
  type HistoryItem,
  type HistoryItemFilter,
  type HistoryWorkspace,
} from '@/services/timekeeping-staff-time-history';

const FILTERS: Array<{ value: HistoryItemFilter; label: string }> = [
  { value: 'open', label: 'Needs a decision' },
  { value: 'resolved', label: 'Decided' },
  { value: 'cleared', label: 'Cleared' },
  { value: 'all', label: 'All' },
];

const KIND_LABELS: Record<string, string> = {
  unmapped_staff: 'Tax staff member not linked to Payroll',
  staff_role_changed: 'Staff member is now a client in Tax',
  unmapped_client: "Client isn't in Payroll's copy of Tax's clients",
  unmapped_category: "Category isn't in Payroll's copy of Tax's categories",
  unmapped_task: "Task isn't in Payroll's copy of Tax's tasks",
  unassigned_time: 'Time with no client',
  split_mismatch: "Splits don't add up to the time recorded",
  orphan_reference: "Practice link to an entry that isn't in this history",
  export_entry_missing: "Saved export lists entries that didn't arrive",
  count_mismatch: "A count doesn't match the export",
  revision_conflict: 'Same revision arrived with different details',
  unauthorized_correction: 'Change to locked or exported time without an authorized correction',
  export_checksum_changed: "A saved export's checksum changed",
};

function hours(minutes: number): string {
  return (minutes / 60).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

function formatWhen(iso: string | null): string {
  if (!iso) return '—';
  return new Date(iso).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short', timeZone: 'Pacific/Guam' });
}

function errorMessage(err: unknown, fallback: string): string {
  return err instanceof Error && err.message ? err.message : fallback;
}

function errorCode(err: unknown): string | undefined {
  return err instanceof ApiError ? (err.data as { code?: string } | undefined)?.code : undefined;
}

/**
 * A lost connection or a server error may pass on its own, so the same file
 * can be chosen again to resume. A refusal (a damaged chunk, a stopped export,
 * a changed manifest) won't: choosing the file again would be refused the same way.
 */
function canResume(err: unknown): boolean {
  if (!(err instanceof ApiError)) return true;
  return err.status >= 500 || err.status === 408 || err.status === 429 || errorCode(err) === 'chunk_out_of_order';
}

function describeItem(item: HistoryItem): string {
  const detail = item.detail as Record<string, string | number | number[] | null | undefined>;
  switch (item.kind) {
    case 'unmapped_staff':
    case 'staff_role_changed':
      return `${detail.email ?? (detail.tax_user_id ? `Tax user ${detail.tax_user_id}` : 'No staff member')} · ${detail.entries} entries, ${hours(Number(detail.minutes ?? 0))} h`;
    case 'unmapped_client':
    case 'unmapped_category':
    case 'unmapped_task':
      return `Tax id ${detail.source_id} · used on ${detail.entries} entries`;
    case 'unassigned_time':
      return `${detail.work_date} · ${hours(Number(detail.minutes ?? 0))} h`;
    case 'split_mismatch':
      return `Recorded ${hours(Number(detail.recorded_minutes ?? 0))} h, splits ${hours(Number(detail.split_minutes ?? 0))} h`;
    case 'orphan_reference':
      return `${detail.reference_kind === 'tax_return' ? 'Tax return' : 'Operations task'} ${detail.source_ref_id}`;
    case 'export_entry_missing':
      return `Export ${detail.public_id} · ${detail.missing_count} missing`;
    case 'count_mismatch':
      return `${detail.count}: export says ${detail.expected}, ${detail.received} arrived`;
    case 'unauthorized_correction':
      return `Revision ${detail.revision} (${hours(Number(detail.minutes ?? 0))} h) would replace revision ${detail.prior_revision} (${hours(Number(detail.prior_minutes ?? 0))} h), which was ${detail.reason}`;
    case 'revision_conflict':
      return `Revision ${detail.revision}`;
    case 'export_checksum_changed':
      return `Export ${detail.public_id}`;
    default:
      return item.subject_key;
  }
}

function statusBadge(item: HistoryItem) {
  if (item.status === 'open') return <Badge variant="warning">Needs a decision</Badge>;
  if (item.status === 'cleared') return <Badge variant="success">Cleared</Badge>;
  return <Badge variant="default">Decided</Badge>;
}

function DispositionForm({ item, labels, onSaved, onStale }: {
  item: HistoryItem;
  labels: Record<string, string>;
  onSaved: (item: HistoryItem) => void;
  /** Someone else already decided this item: the parent reloads and shows their decision. */
  onStale: () => void;
}) {
  const [disposition, setDisposition] = useState(item.allowed_dispositions[0] ?? '');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const reasonId = useId();

  async function save() {
    setSaving(true);
    setError('');
    try {
      onSaved((await historyApi.disposeItem(item.id, disposition, reason)).item);
    } catch (err) {
      if (err instanceof ApiError && err.status === 409 && errorCode(err) === 'item_not_open') {
        onStale();
      } else {
        setError(errorMessage(err, 'Could not save the decision.'));
      }
    } finally {
      setSaving(false);
    }
  }

  return (
    <div className="mt-3 grid gap-2 sm:grid-cols-[minmax(0,14rem)_minmax(0,1fr)_auto] sm:items-end">
      <Select
        label="Decision"
        value={disposition}
        onChange={(event) => setDisposition(event.target.value)}
        options={item.allowed_dispositions.map((value) => ({ value, label: labels[value] ?? value }))}
      />
      <div className="space-y-1.5">
        <label htmlFor={reasonId} className={FIELD_LABEL}>Why</label>
        <Textarea id={reasonId} rows={1} value={reason} maxLength={500} onChange={(event) => setReason(event.target.value)} />
      </div>
      <Button type="button" className="w-24" onClick={() => void save()} disabled={saving || !reason.trim()}>
        {saving ? 'Saving…' : 'Save'}
      </Button>
      {/* Space for the error is kept so the button never moves when one appears. */}
      <p role={error ? 'alert' : undefined} aria-live="polite" className="min-h-5 break-words text-sm text-red-700 sm:col-span-3">{error}</p>
    </div>
  );
}

function ItemRow({ item, labels, onOpenEntry, onSaved, onStale }: {
  item: HistoryItem;
  labels: Record<string, string>;
  /** Omitted inside the entry itself. */
  onOpenEntry?: (id: number) => void;
  onSaved: (item: HistoryItem) => void;
  onStale: () => void;
}) {
  return (
    <li className="py-3">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0">
          <p className="break-words font-medium">{KIND_LABELS[item.kind] ?? item.kind}</p>
          <p className="break-words text-sm text-neutral-600">{describeItem(item)}</p>
          {item.source_entry_id !== null && onOpenEntry && (
            <button type="button" className="mt-1 text-sm font-medium text-primary-700 underline" onClick={() => onOpenEntry(item.source_entry_id!)}>
              Open Tax entry {item.source_entry_id}
            </button>
          )}
        </div>
        {statusBadge(item)}
      </div>
      {item.status === 'resolved' && (
        <p className="mt-2 break-words text-sm text-neutral-700">
          {labels[item.disposition ?? ''] ?? item.disposition} · “{item.disposition_reason}” · {item.disposed_by}, {formatWhen(item.disposed_at)}
        </p>
      )}
      {item.status === 'open' && <DispositionForm item={item} labels={labels} onSaved={onSaved} onStale={onStale} />}
    </li>
  );
}

function EntryPanel({ entryId, labels, onBack, onItemSaved }: {
  entryId: number;
  labels: Record<string, string>;
  onBack: () => void;
  onItemSaved: () => void;
}) {
  const [entry, setEntry] = useState<HistoryEntry | null>(null);
  const [error, setError] = useState('');
  // Only the newest request may fill the panel; an older, slower one is dropped.
  const requestSeq = useRef(0);

  const load = useCallback(async () => {
    const seq = ++requestSeq.current;
    setError('');
    try {
      const fresh = await historyApi.getEntry(entryId);
      if (seq === requestSeq.current) setEntry(fresh);
    } catch (err) {
      if (seq === requestSeq.current) setError(errorMessage(err, 'Could not load this Tax entry.'));
    }
  }, [entryId]);

  useEffect(() => {
    void load();
  }, [load]);

  return (
    <Card>
      <CardHeader className="flex flex-row flex-wrap items-center justify-between gap-2">
        <CardTitle>Tax entry {entryId}</CardTitle>
        <Button type="button" variant="outline" onClick={onBack}>
          <ArrowLeft aria-hidden="true" className="mr-2 size-4" />
          Back to items
        </Button>
      </CardHeader>
      <CardContent className="space-y-5 text-sm">
        <div aria-live="polite">{error && <Alert tone="error">{error}</Alert>}</div>
        {!entry && !error && <p className="text-muted-foreground">Loading…</p>}
        {entry && (
          <>
            <section>
              <h3 className="mb-2 font-semibold">Revisions, oldest first</h3>
              <p className="mb-2 text-neutral-600">Every revision Tax recorded is kept. Only the one marked Counts now is used.</p>
              <ul className="divide-y">
                {entry.revisions.map((revision) => (
                  <li key={revision.id} className="flex flex-wrap items-start justify-between gap-2 py-2">
                    <div>
                      <p>
                        Revision {revision.revision} · {revision.work_date} · {hours(revision.recorded_minutes)} h · {revision.approval_status ?? 'not reviewed'}
                        {revision.locked_at && ' · locked'}
                      </p>
                      {revision.allocations.length > 0 && (
                        <p className="text-neutral-600">
                          Splits: {revision.allocations.map((split) => `${hours(split.minutes)} h to ${split.client_id ? `client ${split.client_id}` : 'no client'}`).join(', ')}
                        </p>
                      )}
                      {revision.correction && (
                        <p className="text-neutral-600">Correction: “{revision.correction.reason}”, authorized by {revision.correction.authorized_by}</p>
                      )}
                    </div>
                    {revision.current
                      ? <Badge variant="success">Counts now</Badge>
                      : <Badge variant={revision.acceptance === 'held' ? 'warning' : 'default'}>{revision.acceptance === 'held' ? 'Held' : 'Earlier'}</Badge>}
                  </li>
                ))}
              </ul>
            </section>

            <section>
              <h3 className="mb-2 font-semibold">Practice records in Cornerstone Tax</h3>
              {entry.practice_references.length === 0 ? (
                <p className="text-muted-foreground">Not linked to a tax return or operations task.</p>
              ) : (
                <ul className="space-y-1">
                  {entry.practice_references.map((reference) => {
                    const name = reference.label ?? (reference.kind === 'tax_return' ? `Tax return ${reference.source_ref_id}` : `Operations task ${reference.source_ref_id}`);
                    const practiceUrl = safeExternalUrl(reference.practice_url);
                    return (
                      <li key={reference.id} className="break-words">
                        {practiceUrl ? (
                          <a className="inline-flex items-center gap-1 font-medium text-primary-700 underline" href={practiceUrl} target="_blank" rel="noopener noreferrer">
                            {name}
                            <ExternalLink aria-hidden="true" className="size-3.5" />
                            <span className="sr-only">(opens Cornerstone Tax)</span>
                          </a>
                        ) : (
                          <span>{name} <span className="text-neutral-600">(in Cornerstone Tax at {reference.practice_path})</span></span>
                        )}
                      </li>
                    );
                  })}
                </ul>
              )}
            </section>

            <section>
              <h3 className="mb-2 font-semibold">Saved exports that included it</h3>
              {entry.exports.length === 0 ? (
                <p className="text-muted-foreground">None.</p>
              ) : (
                <ul className="space-y-1">
                  {entry.exports.map((saved) => (
                    <li key={`${saved.public_id}-${saved.state}-${saved.generated_at}`}>
                      {saved.export_type.replaceAll('_', ' ')} · {saved.start_date} to {saved.end_date} · {saved.state}
                      {saved.stale_reason && ` (${saved.stale_reason})`} · <span className="font-mono text-xs">{saved.tax_checksum.slice(0, 12)}</span>
                    </li>
                  ))}
                </ul>
              )}
            </section>

            {entry.items.length > 0 && (
              <section>
                <h3 className="mb-2 font-semibold">Questions about this entry</h3>
                <ul className="divide-y">
                  {entry.items.map((item) => (
                    <ItemRow key={item.id} item={item} labels={labels} onSaved={() => { void load(); onItemSaved(); }}
                      onStale={() => { void load(); onItemSaved(); }} />
                  ))}
                </ul>
              </section>
            )}
          </>
        )}
      </CardContent>
    </Card>
  );
}

function parseExportFile(text: string): HistoryExportFile {
  const parsed = JSON.parse(text) as Partial<HistoryExportFile>;
  if (!parsed || typeof parsed !== 'object' || !parsed.manifest || !Array.isArray(parsed.chunks)) {
    throw new Error("This file isn't a Tax staff time history export.");
  }
  if (parsed.chunks.length !== parsed.manifest.chunk_count) {
    throw new Error('This export file is incomplete: it has fewer chunks than its manifest lists.');
  }
  return parsed as HistoryExportFile;
}

type ReloadResult = { ok: true } | { ok: false; error: string };

function BulkAcceptUnassignedDialog({
  open,
  count,
  filter,
  countStale,
  staleError,
  onOpenChange,
  onCountStale,
  onCompleted,
  onReload,
}: {
  open: boolean;
  count: number;
  filter: HistoryItemFilter;
  countStale: boolean;
  staleError: string;
  onOpenChange: (open: boolean) => void;
  onCountStale: (message: string) => void;
  onCompleted: (result: BulkAcceptUnassignedResponse, submittedFilter: HistoryItemFilter) => void;
  onReload: () => Promise<ReloadResult>;
}): ReactElement {
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [reloading, setReloading] = useState(false);
  const [error, setError] = useState('');
  const reasonId = useId();

  useEffect(() => {
    if (open) {
      setReason('');
      setError('');
    }
  }, [open]);

  useEffect(() => {
    if (open && count === 0 && !saving) {
      onOpenChange(false);
    }
  }, [open, count, saving, onOpenChange]);

  const itemLabel = count === 1 ? 'item' : 'items';
  const title = count === 1
    ? "Accept 1 'Time with no client' item as recorded"
    : `Accept all ${count} 'Time with no client' items as recorded`;
  const displayedError = error || (countStale ? staleError : '');

  async function submit(): Promise<void> {
    const submittedFilter = filter;
    setSaving(true);
    setError('');
    try {
      const result = await historyApi.bulkAcceptUnassigned(count, reason, submittedFilter);
      onCompleted(result, submittedFilter);
    } catch (err) {
      if (err instanceof ApiError && err.status === 409 && errorCode(err) === 'unassigned_count_changed') {
        const actual = (err.data as { details?: { actual_count?: number } } | undefined)?.details?.actual_count;
        const message = typeof actual === 'number'
          ? `The number of open 'Time with no client' items changed before this saved (now ${actual}). Reload the list to review the current count before trying again.`
          : "The number of open 'Time with no client' items changed before this saved. Reload the list to review the current count before trying again.";
        onCountStale(message);
      } else {
        setError(errorMessage(err, "Could not accept these 'Time with no client' items."));
      }
    } finally {
      setSaving(false);
    }
  }

  async function handleReload(): Promise<void> {
    setReloading(true);
    setError('');
    try {
      const result = await onReload();
      if (!result.ok) {
        onCountStale(result.error || 'Could not reload Tax time history. Try reloading again before confirming.');
      }
    } catch (err) {
      onCountStale(errorMessage(err, 'Could not reload Tax time history. Try reloading again before confirming.'));
    } finally {
      setReloading(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={(next) => { if (!saving && !reloading) onOpenChange(next); }} dismissOnEscape={!saving && !reloading}>
      <DialogContent className="space-y-4">
        <DialogHeader>
          <DialogTitle className="break-words">{title}</DialogTitle>
          <DialogDescription className="break-words">
            This marks {count === 1 ? "the 1 open 'Time with no client' item" : `all ${count} open 'Time with no client' items`} as
            {' '}“Accept as recorded” with the reason below. Other reconciliation items stay open, and nothing here becomes approved, billed, or paid.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-2">
          <label htmlFor={reasonId} className={FIELD_LABEL}>Why</label>
          <Textarea
            id={reasonId}
            rows={3}
            maxLength={500}
            value={reason}
            disabled={saving || reloading}
            placeholder="Explain why these entries had no client (for example, legacy internal or admin time)."
            onChange={(event) => setReason(event.target.value)}
          />
          <p className="text-xs text-neutral-600">{reason.trim().length} / 500 characters · Recorded in the audit log.</p>
        </div>
        <div className="space-y-2">
          <p role={displayedError ? 'alert' : undefined} aria-live="polite" className="min-h-5 break-words text-sm text-red-700">{displayedError}</p>
          {countStale && (
            <Button
              type="button"
              variant="outline"
              className="min-h-[44px] w-full sm:w-auto"
              loading={reloading}
              loadingLabel="Reloading…"
              onClick={() => void handleReload()}
            >
              Reload list
            </Button>
          )}
        </div>
        <DialogFooter className="gap-2 sm:gap-0">
          <Button
            type="button"
            variant="outline"
            className="min-h-[44px]"
            disabled={saving || reloading}
            onClick={() => onOpenChange(false)}
          >
            Cancel
          </Button>
          <Button
            type="button"
            wrap
            className="min-h-[44px]"
            loading={saving}
            loadingLabel="Accepting…"
            disabled={saving || reloading || countStale || !reason.trim()}
            onClick={() => void submit()}
          >
            Accept {count} {itemLabel} as recorded
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

export default function TimekeepingStaffTimeHistory() {
  const [searchParams, setSearchParams] = useSearchParams();
  const filter = (FILTERS.find((option) => option.value === searchParams.get('status'))?.value ?? 'open') as HistoryItemFilter;
  const entryParam = Number(searchParams.get('entry'));
  const entryId = Number.isSafeInteger(entryParam) && entryParam > 0 ? entryParam : null;

  const [workspace, setWorkspace] = useState<HistoryWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [unavailable, setUnavailable] = useState<string | null>(null);
  const [importing, setImporting] = useState(false);
  const [progress, setProgress] = useState('');
  const [importError, setImportError] = useState('');
  // Said in the page's own words when what was on screen had already changed (another person's decision).
  const [notice, setNotice] = useState('');
  // A different export was chosen while one is unfinished: offer to stop that one.
  const [blocked, setBlocked] = useState<{ file: File; importId: string; exportId: string } | null>(null);
  const [stopReason, setStopReason] = useState('');
  const [stopping, setStopping] = useState(false);
  const [bulkOpen, setBulkOpen] = useState(false);
  const [unassignedCountStale, setUnassignedCountStale] = useState(false);
  const [unassignedStaleError, setUnassignedStaleError] = useState('');
  const stopReasonId = useId();
  const fileInput = useRef<HTMLInputElement>(null);
  // Only the newest request may fill the page: a slow answer for an earlier
  // filter must not replace the list for the current one.
  const requestSeq = useRef(0);
  const filterRef = useRef<HistoryItemFilter>(filter);
  filterRef.current = filter;

  const load = useCallback(async (targetFilter: HistoryItemFilter = filterRef.current): Promise<ReloadResult> => {
    const seq = ++requestSeq.current;
    setLoading(true);
    setError('');
    try {
      const fresh = await historyApi.getWorkspace(targetFilter);
      if (seq !== requestSeq.current) return { ok: false, error: 'A newer load replaced this request.' };
      setWorkspace(fresh);
      setUnavailable(null);
      setUnassignedCountStale(false);
      setUnassignedStaleError('');
      return { ok: true };
    } catch (err) {
      if (seq !== requestSeq.current) return { ok: false, error: 'A newer load replaced this request.' };
      if (err instanceof ApiError && err.status === 404) {
        const message = (err.data as { code?: string } | undefined)?.code === 'practice_company_only'
          ? "Tax time history is only available to the organization's practice company."
          : "Time tracking isn't turned on for this company yet. Ask an administrator to turn on the Phone clock to import Tax time history.";
        setUnavailable(message);
        return { ok: false, error: message };
      }
      const message = errorMessage(err, 'Could not load Tax time history.');
      setError(message);
      return { ok: false, error: message };
    } finally {
      if (seq === requestSeq.current) setLoading(false);
    }
  }, []);

  useEffect(() => {
    void load(filter);
  }, [filter, load]);

  function updateParams(changes: Record<string, string | null>) {
    const next = new URLSearchParams(searchParams);
    Object.entries(changes).forEach(([key, value]) => (value === null ? next.delete(key) : next.set(key, value)));
    setSearchParams(next);
  }

  async function importFile(file: File) {
    setImporting(true);
    setImportError('');
    setBlocked(null);
    setProgress('Reading the file…');
    let reached = '';
    try {
      const exportFile = parseExportFile(await file.text());
      let current = (await historyApi.startImport(exportFile.manifest)).import;
      const total = current.chunk_count;
      if (current.status === 'completed') {
        setProgress(`Export ${current.export_id} was already imported. Nothing changed.`);
      } else if (current.status === 'stopped') {
        // A stopped export can't be resumed; the chunk loop would only be refused.
        setProgress('');
        setImportError(`Export ${current.export_id} was stopped${current.stop_reason ? ` (${current.stop_reason})` : ''} and can't be resumed. Ask Tax for a new export and import that file instead.`);
      } else {
        if (current.next_chunk > 0) setProgress(`Resuming export ${current.export_id} at chunk ${current.next_chunk + 1} of ${total}…`);
        for (let index = current.next_chunk; index < total; index += 1) {
          reached = `Stopped at chunk ${index + 1} of ${total}. Choose the same file again to resume from there; nothing is imported twice.`;
          setProgress(`Importing chunk ${index + 1} of ${total}…`);
          current = (await historyApi.applyChunk(current.id, index, exportFile.chunks[index])).import;
        }
        setProgress(`Export ${current.export_id} imported: ${total} of ${total} chunks.`);
      }
      await load();
    } catch (err) {
      const conflict = err instanceof ApiError && err.status === 409 ? (err.data as { code?: string; details?: { import_id?: number; export_id?: string } } | undefined) : undefined;
      if (conflict?.code === 'import_in_progress' && conflict.details?.import_id) {
        setBlocked({ file, importId: String(conflict.details.import_id), exportId: conflict.details.export_id ?? '' });
        setProgress('');
      } else {
        setImportError(errorMessage(err, 'The import stopped.'));
        setProgress(canResume(err) ? reached : '');
      }
      void load();
    } finally {
      setImporting(false);
      if (fileInput.current) fileInput.current.value = '';
    }
  }

  async function stopAndImport() {
    if (!blocked) return;
    setStopping(true);
    setImportError('');
    try {
      await historyApi.stopImport(blocked.importId, stopReason);
      const { file } = blocked;
      setBlocked(null);
      setStopReason('');
      await importFile(file);
    } catch (err) {
      setImportError(errorMessage(err, 'Could not stop the unfinished import.'));
    } finally {
      setStopping(false);
    }
  }

  // The decided item stays where it was, showing the decision, so the list
  // doesn't jump under the pointer; only the counts are refreshed.
  async function onItemSaved(saved: HistoryItem) {
    const replace = (items: HistoryItem[]) => items.map((item) => (item.id === saved.id ? saved : item));
    setNotice('');
    setWorkspace((current) => current && { ...current, items: replace(current.items) });
    const seq = requestSeq.current;
    try {
      const fresh = await historyApi.getWorkspace(filter);
      if (seq === requestSeq.current) setWorkspace((current) => current && { ...fresh, items: replace(current.items) });
    } catch {
      // The decision is saved; the counts catch up on the next load.
    }
  }

  // Someone else decided this item first: show the list as it is now, with their decision.
  async function onItemStale() {
    await load();
    setNotice("Someone else already decided that item. The list now shows what's current, including their decision.");
  }

  function onBulkCompleted(result: BulkAcceptUnassignedResponse, submittedFilter: HistoryItemFilter): void {
    setBulkOpen(false);
    setNotice(
      result.resolved_count === 1
        ? "Accepted 1 'Time with no client' item as recorded."
        : `Accepted ${result.resolved_count} 'Time with no client' items as recorded.`,
    );
    if (submittedFilter === filterRef.current) {
      requestSeq.current += 1;
      setWorkspace(result.workspace);
      setUnassignedCountStale(false);
      setUnassignedStaleError('');
    } else {
      void load(filterRef.current);
    }
  }

  if (loading && !workspace && !unavailable) return <div className="p-6 text-sm text-muted-foreground">Loading Tax time history…</div>;
  if (unavailable) return <div className="p-6"><Alert tone="warning">{unavailable}</Alert></div>;
  if (!workspace) return <div className="p-6"><Alert tone="error">{error || 'Could not load Tax time history.'}</Alert></div>;

  const { summary } = workspace;
  const openUnassignedCount = summary.items.open_by_kind.unassigned_time ?? 0;
  const unfinished = workspace.imports.find((item) => item.status === 'in_progress');
  const labels = workspace.dispositions;
  const totals: Array<[string, string]> = [
    ['Entries', String(summary.totals.entries)],
    ['Hours recorded', hours(summary.totals.recorded_minutes)],
    ['Splits', String(summary.totals.allocations)],
    ['Duration-only entries', String(summary.totals.duration_only_entries)],
    ['Entries with no client', String(summary.totals.unassigned_entries)],
    ['Revisions kept', String(summary.totals.revisions)],
    ['Held corrections', String(summary.totals.held_revisions)],
    ['Saved exports', String(summary.totals.exports)],
    ['Practice links', String(summary.totals.practice_references)],
  ];

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Tax time history</h1>
        <p className="mt-1 max-w-3xl text-sm text-neutral-600">
          Staff time recorded in Cornerstone Tax, imported for reconciliation. Tax stays the record for this time and its returns and tasks.
          Nothing here is approved, billed or paid. Anything that doesn&apos;t line up stays listed until someone decides what to do with it.
        </p>
      </div>

      <div aria-live="polite" className="space-y-3 empty:hidden">
        {error && <Alert tone="error">{error}</Alert>}
        {notice && <Alert tone="info">{notice}</Alert>}
      </div>

      <Card>
        <CardHeader><CardTitle>Import a Tax export</CardTitle></CardHeader>
        <CardContent className="space-y-3 text-sm">
          <p className="text-neutral-600">Choose the staff time history file exported from Cornerstone Tax. If an import stops, choose the same file again and it picks up where it left off.</p>
          <div className="flex flex-wrap items-center gap-3">
            <input
              ref={fileInput}
              type="file"
              accept="application/json,.json"
              className="sr-only"
              id="tax-history-file"
              onChange={(event) => {
                const file = event.target.files?.[0];
                if (file) void importFile(file);
              }}
            />
            <Button type="button" className="w-44" disabled={importing} onClick={() => fileInput.current?.click()}>
              <Upload aria-hidden="true" className="mr-2 size-4" />
              {importing ? 'Importing…' : 'Choose export file'}
            </Button>
            <p aria-live="polite" className="min-h-5 break-words text-neutral-700">{progress}</p>
          </div>
          {/* Everything that appears after a tap goes below the controls that were tapped, so they never move. */}
          <div aria-live="polite" className="space-y-3 empty:hidden">
            {unfinished && (
              <Alert tone="warning">
                Export {unfinished.export_id} stopped at chunk {unfinished.next_chunk + 1} of {unfinished.chunk_count}
                {unfinished.last_error_message ? `: ${unfinished.last_error_message}` : '.'} Choose the same file to resume.
              </Alert>
            )}
            {importError && !blocked && <Alert tone="error">{importError}</Alert>}
          </div>
          {blocked && (
            <Alert tone="warning" className="space-y-2">
              <p>
                Export {blocked.exportId} hasn&apos;t finished. To resume it, choose its file instead. To import {blocked.file.name} now,
                stop {blocked.exportId} first; the chunks it already imported stay.
              </p>
              <div className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-end">
                <div className="space-y-1.5">
                  <label htmlFor={stopReasonId} className={FIELD_LABEL}>Why stop it</label>
                  <Textarea id={stopReasonId} rows={1} value={stopReason} maxLength={500} onChange={(event) => setStopReason(event.target.value)} />
                </div>
                <Button type="button" variant="outline" className="w-60" disabled={stopping || !stopReason.trim()} onClick={() => void stopAndImport()}>
                  {stopping ? 'Stopping…' : 'Stop it and import this file'}
                </Button>
                {/* Space for the error is kept so the button never moves when one appears. */}
                <p aria-live="polite" className="min-h-5 break-words text-sm text-danger-800 sm:col-span-2">{importError}</p>
              </div>
            </Alert>
          )}
          {workspace.imports.length > 0 && (
            <Table stickyHeader containerClassName="max-h-80">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft>Export</TableHead>
                  <TableHead>Work dates</TableHead>
                  <TableHead>Chunks</TableHead>
                  <TableHead>Entries (export / arrived)</TableHead>
                  <TableHead>Status</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {workspace.imports.map((item) => (
                  <TableRow key={item.id} className="bg-white">
                    <TableCell stickyLeft className="font-medium">{item.export_id}</TableCell>
                    <TableCell>{item.range_start} to {item.range_end}</TableCell>
                    <TableCell>{item.next_chunk} of {item.chunk_count}</TableCell>
                    <TableCell>{String(item.expected?.entries ?? '—')} / {String(item.received.entries ?? 0)}</TableCell>
                    <TableCell>
                      {item.status === 'completed' && <Badge variant="success">Imported {formatWhen(item.completed_at)}</Badge>}
                      {item.status === 'in_progress' && <Badge variant="warning">Unfinished</Badge>}
                      {item.status === 'stopped' && <Badge variant="default">Stopped: {item.stop_reason}</Badge>}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </CardContent>
      </Card>

      {entryId !== null ? (
        <EntryPanel key={entryId} entryId={entryId} labels={labels} onBack={() => updateParams({ entry: null })} onItemSaved={() => void load()} />
      ) : (
        <>
          <Card>
            <CardHeader><CardTitle>What was imported</CardTitle></CardHeader>
            <CardContent className="space-y-4 text-sm">
              <dl className="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-5">
                {totals.map(([label, value]) => (
                  <div key={label}>
                    <dt className="text-neutral-600">{label}</dt>
                    <dd className="text-lg font-semibold tabular-nums">{value}</dd>
                  </div>
                ))}
              </dl>
              <div>
                <h3 className="mb-1 font-semibold">Review state in Tax</h3>
                <p className="text-neutral-600">
                  {summary.review_states.length === 0
                    ? 'No entries yet.'
                    : summary.review_states.map((row) => `${row.value === 'none' ? 'not reviewed' : row.value}: ${row.entries} entries, ${hours(row.minutes)} h`).join(' · ')}
                </p>
              </div>
              {summary.by_worker.length > 0 && (
                <Table stickyHeader containerClassName="max-h-96">
                  <TableHeader>
                    <TableRow>
                      <TableHead stickyLeft>Tax staff member</TableHead>
                      <TableHead>Role in Tax</TableHead>
                      <TableHead>Payroll link</TableHead>
                      <TableHead className="text-right">Entries</TableHead>
                      <TableHead className="text-right">Hours</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {summary.by_worker.map((row) => (
                      <TableRow key={String(row.tax_user_id)} className="bg-white">
                        <TableCell stickyLeft>{row.email ?? (row.tax_user_id ? `Tax user ${row.tax_user_id}` : 'No staff member')}</TableCell>
                        <TableCell>{row.role ?? '—'}</TableCell>
                        <TableCell>
                          {row.mapping
                            ? (row.mapping.employee_name ?? (row.mapping.disposition === 'no_payroll' ? 'Not on payroll' : row.mapping.disposition))
                            : <Badge variant="warning">Not linked</Badge>}
                        </TableCell>
                        <TableCell className="text-right tabular-nums">{row.entries}</TableCell>
                        <TableCell className="text-right tabular-nums">{hours(row.minutes)}</TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              )}
            </CardContent>
          </Card>

          <Card>
            <CardHeader><CardTitle>What didn&apos;t reconcile</CardTitle></CardHeader>
            <CardContent className="text-sm">
              <div data-scroll-row className="-mx-1 flex gap-2 overflow-x-auto whitespace-nowrap px-1 pb-2" role="group" aria-label="Show">
                {FILTERS.map((option) => {
                  const count = option.value === 'all' ? null : summary.items.by_status[option.value as Exclude<HistoryItemFilter, 'all'>] ?? 0;
                  return (
                    <Button
                      key={option.value}
                      type="button"
                      variant={filter === option.value ? 'default' : 'outline'}
                      aria-pressed={filter === option.value}
                      className="shrink-0"
                      onClick={() => updateParams({ status: option.value === 'open' ? null : option.value })}
                    >
                      {option.label}{count === null ? '' : ` (${count})`}
                    </Button>
                  );
                })}
              </div>
              {openUnassignedCount > 0 && (
                <div className="mb-4 flex flex-col gap-2 rounded-lg border border-neutral-200 bg-neutral-50 p-4 sm:flex-row sm:items-center sm:justify-between">
                  <p className="min-w-0 break-words text-sm text-neutral-700">
                    {openUnassignedCount === 1
                      ? "1 open 'Time with no client' item can be accepted as recorded."
                      : `${openUnassignedCount} open 'Time with no client' items can be accepted as recorded together with one reason.`}
                  </p>
                  <Button
                    type="button"
                    variant="outline"
                    wrap
                    className="min-h-[44px] w-full shrink-0 sm:w-auto"
                    onClick={() => setBulkOpen(true)}
                  >
                    {openUnassignedCount === 1
                      ? "Accept 1 'Time with no client' item as recorded"
                      : `Accept all ${openUnassignedCount} 'Time with no client' items as recorded`}
                  </Button>
                </div>
              )}
              {workspace.items.length === 0 ? (
                <p className="py-3 text-muted-foreground">{filter === 'open' ? 'Nothing needs a decision.' : 'Nothing here.'}</p>
              ) : (
                <ul className="divide-y">
                  {workspace.items.map((item) => (
                    <ItemRow key={item.id} item={item} labels={labels} onOpenEntry={(id) => updateParams({ entry: String(id) })} onSaved={(saved) => void onItemSaved(saved)}
                      onStale={() => void onItemStale()} />
                  ))}
                </ul>
              )}
              {workspace.items_total > workspace.items.length && (
                <p className="pt-2 text-neutral-600">Showing {workspace.items.length} of {workspace.items_total}. Decide these to see the rest.</p>
              )}
            </CardContent>
          </Card>

          <BulkAcceptUnassignedDialog
            open={bulkOpen}
            count={openUnassignedCount}
            filter={filter}
            countStale={unassignedCountStale}
            staleError={unassignedStaleError}
            onOpenChange={setBulkOpen}
            onCountStale={(message) => {
              setUnassignedCountStale(true);
              setUnassignedStaleError(message);
            }}
            onCompleted={onBulkCompleted}
            onReload={load}
          />
        </>
      )}
    </div>
  );
}
