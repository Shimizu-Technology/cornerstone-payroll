import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { formatDateRange } from '@/lib/display-date';
import { formatGuamInstant, readableSummary } from '@/lib/guam-instant';
import { useGuamToday } from '@/lib/useGuamToday';
import { useStepUpPost } from '@/lib/useStepUpPost';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  timekeepingPeriodLocksApi,
  clientTimekeepingPeriodLocksApi,
  type TimekeepingPeriodLock,
  type TimekeepingPeriodLocksWorkspace,
} from '@/services/timekeeping-period-locks';
import {
  BULK_REVIEW_LIMIT,
  bulkReviewRefusedRows,
  generateReviewActionKey,
  reviewErrorCode,
  timekeepingReviewsApi,
  type BulkDecisionItem,
  type BulkDecisionResponse,
  type BulkReviewRefusedRow,
  type TimekeepingReviewBatchItem,
  type TimekeepingReviewsApi,
  type TimekeepingShiftHistoryEvent,
  type UndoBatchResponse,
  type UndoBatchResult,
} from '@/services/timekeeping-reviews';

// Stuck time, bulk review, reversible batches and period locks for Shift review (p2.09, p3.09).

const OUTCOME_BADGE = { saved: 'success', replayed: 'default', refused: 'danger' } as const;
const OUTCOME_LABEL = { saved: 'Saved', replayed: 'Already saved', refused: 'Not saved' } as const;
const UNDO_OUTCOME_BADGE = { reverted: 'success', preserved: 'warning' } as const;
const UNDO_OUTCOME_LABEL = { reverted: 'Back to waiting', preserved: 'Kept, changed since' } as const;

/** "3 approved", "2 approved, 1 was already saved, 1 not saved": plain words for a bulk result. */
function bulkResultSummary(
  status: 'approved' | 'needs_correction',
  summary: { saved: number; replayed: number; refused: number },
): string {
  const done = status === 'approved' ? 'approved' : 'sent back for a fix';
  const parts = [`${summary.saved} ${done}`];
  if (summary.replayed > 0) parts.push(`${summary.replayed} ${summary.replayed === 1 ? 'was' : 'were'} already saved`);
  if (summary.refused > 0) parts.push(`${summary.refused} not saved`);
  return `${parts.join(', ')}.`;
}

/** "2 returned to waiting", plus how many stayed as they were because they changed since. */
function undoResultSummary(reverted: number, preserved: number): string {
  const back = `${reverted} returned to waiting`;
  if (preserved === 0) return `${back}.`;
  return `${back}. ${preserved} kept as ${preserved === 1 ? 'it is' : 'they are'}, because ${preserved === 1 ? 'it' : 'they'} changed since.`;
}
const CHANNEL_LABEL: Record<string, string> = {
  staff_assisted: 'Staff',
  system: 'System',
  auto_approval: 'Auto-approval',
  bulk_review: 'Bulk review',
  batch_undo: 'Batch undo',
  review: 'Review',
  worker: 'Worker',
  phone: 'Phone',
  kiosk: 'Kiosk',
  // Imported history only: worker and manager entries arrive as worker and staff_assisted.
  manual_recovery: 'Manual entry',
};

/** Everything that happened to a shift, oldest first, with who and why. */
export function ShiftHistory({
  events,
  embedded = false,
}: {
  events: TimekeepingShiftHistoryEvent[];
  embedded?: boolean;
}) {
  const items = Array.isArray(events) ? events : [];
  const list = items.length === 0 ? (
    <p className="text-neutral-500">Nothing recorded yet.</p>
  ) : (
    <ol className="space-y-2 text-xs" aria-label="Shift history">
      {items.map((event, index) => (
        <li key={`${event.kind}-${index}`} className="rounded-lg border border-neutral-200 bg-white p-2 break-words">
          <div className="flex items-center justify-between gap-2">
            <span className="font-medium text-neutral-900">{readableSummary(event.summary)}</span>
            <Badge variant={event.channel === 'system' ? 'warning' : 'default'}>
              {CHANNEL_LABEL[event.channel] ?? event.channel}
            </Badge>
          </div>
          <p className="mt-0.5 text-neutral-500">
            {event.occurred_at && <time dateTime={event.occurred_at}>{formatGuamInstant(event.occurred_at)}</time>}
            {' · '}{event.actor}
          </p>
          {event.reason && <p className="mt-0.5 text-neutral-700">Reason: {event.reason}</p>}
        </li>
      ))}
    </ol>
  );

  if (embedded) {
    return (
      <section aria-label="Shift timeline" className="space-y-1.5">
        <h4 className="font-semibold text-neutral-900">Full timeline ({items.length})</h4>
        {list}
      </section>
    );
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>Shift history</CardTitle>
      </CardHeader>
      <CardContent>{list}</CardContent>
    </Card>
  );
}

type BulkDecidePayload = Parameters<typeof timekeepingReviewsApi.bulkDecide>[0];

interface BulkReviewDialogProps {
  open: boolean;
  status: 'approved' | 'needs_correction';
  items: (BulkDecisionItem & { label: string })[];
  bulkDecide?: typeof timekeepingReviewsApi.bulkDecide;
  /** Review batches are on: the batch saves every selected shift or none of them (AP-5). */
  allOrNothing?: boolean;
  /** Checked shifts Approve leaves out (already approved or sent back), said in plain words. */
  skippedNote?: string;
  /** The shifts a refused all-or-nothing batch named, with their labels, so the page can uncheck them. */
  onRefused?: (rows: { shift_id: string; label: string }[]) => void;
  /** Reload the list from inside the dialog after a refusal. */
  onRefreshList?: () => void;
  onClose: (changed: boolean) => void;
}

/** Saved when the reviewer approves without typing a note: what they did, under their name. */
const BULK_APPROVE_DEFAULT_REASON = 'Approved together in review.';

/** One reason for every selected shift (a note they can skip when approving); shows what happened to each. */
export function BulkReviewDialog({
  open,
  status,
  items,
  bulkDecide,
  allOrNothing = false,
  skippedNote = '',
  onRefused,
  onRefreshList,
  onClose,
}: BulkReviewDialogProps) {
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [refusedRows, setRefusedRows] = useState<BulkReviewRefusedRow[] | null>(null);
  const [result, setResult] = useState<BulkDecisionResponse | null>(null);
  const actionKeyRef = useRef('');
  // Kept, with its action key, when review batches were off, so a retry is the same action.
  const retainedPayloadRef = useRef<BulkDecidePayload | null>(null);
  const [retained, setRetained] = useState(false);

  useEffect(() => {
    if (!open) return;
    actionKeyRef.current = generateReviewActionKey('bulk');
    retainedPayloadRef.current = null;
    setRetained(false);
    setReason('');
    setError('');
    setRefusedRows(null);
    setResult(null);
  }, [open]);

  const labels = new Map(items.map((item) => [item.shift_id, item.label]));
  // Sending a shift back has to say why; approving, like one-tap Approve, doesn't.
  const reasonRequired = status !== 'approved';

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    // After a refusal nothing can be resubmitted as loaded (Enter included): the list must refresh first.
    if (refusedRows && refusedRows.length > 0) return;
    if ((reasonRequired && !reason.trim()) || items.length === 0 || items.length > BULK_REVIEW_LIMIT) return;
    setSaving(true);
    setError('');
    setRefusedRows(null);
    const payload: BulkDecidePayload = retainedPayloadRef.current ?? {
      action_key: actionKeyRef.current,
      review_status: status,
      reason: reason.trim() || (items.length === 1 ? 'Approved in review.' : BULK_APPROVE_DEFAULT_REASON),
      items: items.map((item) => ({
        shift_id: item.shift_id,
        expected_correction_revision: item.expected_correction_revision,
        expected_decision_number: item.expected_decision_number,
        expected_revision_token: item.expected_revision_token,
      })),
    };
    try {
      const executeBulkDecide = bulkDecide ?? timekeepingReviewsApi.bulkDecide;
      const response = await executeBulkDecide(payload);
      retainedPayloadRef.current = null;
      setRetained(false);
      setResult(response);
    } catch (err) {
      // Review batches off while Phone clock is on: the same action can be retried once they are back.
      if (reviewErrorCode(err) === 'review_batches_switched_off') {
        retainedPayloadRef.current = payload;
        setRetained(true);
      } else if (err instanceof ApiError && err.status >= 400 && err.status < 500) {
        retainedPayloadRef.current = null;
        setRetained(false);
        actionKeyRef.current = generateReviewActionKey('bulk');
      }
      const refused = bulkReviewRefusedRows(err);
      setRefusedRows(refused);
      if (refused && refused.length > 0) {
        onRefused?.(refused.map((row) => ({ shift_id: row.shift_id, label: labels.get(row.shift_id) ?? `Shift #${row.shift_id}` })));
      }
      setError(err instanceof Error ? err.message : 'Could not save the bulk review.');
    } finally {
      setSaving(false);
    }
  };
  const tooMany = items.length > BULK_REVIEW_LIMIT;

  const verb = status === 'approved' ? 'Approve' : 'Send back for a fix';
  const actionButtonLabel = status === 'approved' ? `Approve ${items.length}` : `Send back ${items.length}`;
  return (
    <Dialog open={open} onOpenChange={(next) => { if (!next && !saving) onClose(result !== null); }}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>
            {status === 'approved'
              ? `Approve ${items.length} selected ${items.length === 1 ? 'shift' : 'shifts'}`
              : `${verb}: ${items.length} selected ${items.length === 1 ? 'shift' : 'shifts'}`}
          </DialogTitle>
          <DialogDescription>
            {allOrNothing
              ? `Each shift gets its own decision with your note, up to ${BULK_REVIEW_LIMIT} at a time. All or nothing: if any shift changed since you loaded it, or you can't review it, none are saved and those shifts are listed.`
              : `Each shift gets its own decision with your note, up to ${BULK_REVIEW_LIMIT} at a time. Shifts that changed since you loaded them, or that you can't review, are skipped and listed.`}
          </DialogDescription>
        </DialogHeader>
        {result ? (
          <div className="space-y-3">
            <Alert tone={result.summary.refused > 0 ? 'warning' : 'success'}>
              {bulkResultSummary(status, result.summary)}
            </Alert>
            <ul className="max-h-72 divide-y overflow-y-auto text-sm" aria-label="Bulk review results">
              {result.results.map((row) => (
                <li key={row.shift_id} className="py-2">
                  <div className="flex items-center justify-between gap-2">
                    <span className="min-w-0 break-words">{labels.get(row.shift_id) ?? `Shift #${row.shift_id}`}</span>
                    <Badge variant={OUTCOME_BADGE[row.outcome]}>{OUTCOME_LABEL[row.outcome]}</Badge>
                  </div>
                  {row.outcome === 'refused' && <p className="text-xs text-neutral-600">{row.message}</p>}
                </li>
              ))}
            </ul>
            <DialogFooter>
              <Button type="button" onClick={() => onClose(true)}>Done</Button>
            </DialogFooter>
          </div>
        ) : (
          <form className="space-y-3" onSubmit={(event) => void submit(event)}>
            {error && <Alert tone="error">{error}</Alert>}
            {refusedRows && refusedRows.length > 0 && (
              <ul className="max-h-48 divide-y overflow-y-auto text-sm" aria-label="Shifts that stopped this bulk review">
                {refusedRows.map((row) => (
                  <li key={row.shift_id} className="py-2">
                    <div className="flex items-center justify-between gap-2">
                      <span className="min-w-0 break-words">{labels.get(row.shift_id) ?? `Shift #${row.shift_id}`}</span>
                      <Badge variant="danger">Can&apos;t save</Badge>
                    </div>
                    <p className="text-xs text-neutral-600">{row.message}</p>
                  </li>
                ))}
              </ul>
            )}
            {tooMany && (
              <Alert tone="warning">Select at most {BULK_REVIEW_LIMIT} shifts. {items.length} are selected.</Alert>
            )}
            {skippedNote && !refusedRows && <p className="text-sm text-neutral-600">{skippedNote}</p>}
            <label className="block space-y-1 text-sm">
              <span className="font-medium text-neutral-800">{reasonRequired ? 'Reason (required)' : 'Note (optional)'}</span>
              <Input aria-label="Bulk review reason" value={reason} maxLength={1000} disabled={retained || Boolean(refusedRows && refusedRows.length > 0)} onChange={(event) => setReason(event.target.value)} />
            </label>
            <DialogFooter>
              <Button type="button" variant="outline" disabled={saving} onClick={() => onClose(false)}>Cancel</Button>
              {refusedRows && refusedRows.length > 0 && onRefreshList ? (
                <Button type="button" disabled={saving} onClick={onRefreshList}>Refresh list</Button>
              ) : (
                <Button type="submit" disabled={saving || (reasonRequired && !reason.trim()) || tooMany}>{actionButtonLabel}</Button>
              )}
            </DialogFooter>
          </form>
        )}
      </DialogContent>
    </Dialog>
  );
}

interface SingleUndoNoticeProps {
  /** The 1-shift batch a single approval was saved in. */
  batch: TimekeepingReviewBatchItem;
  /** Who and which day, e.g. "Ana Cruz (Thu, Dec 3)". */
  label: string;
  undoBatch?: TimekeepingReviewsApi['undoBatch'];
  onDismiss: () => void;
  onUndone: () => void;
}

/**
 * Undo for a single approval (AP-5): open for 15 minutes after the save, with
 * the time left. The server enforces the same window and every undo guard.
 */
export function SingleUndoNotice({ batch, label, undoBatch, onDismiss, onUndone }: SingleUndoNoticeProps): ReactElement | null {
  const expiresAt = batch.undo_expires_at ? Date.parse(batch.undo_expires_at) : Number.NaN;
  const [nowMs, setNowMs] = useState(() => Date.now());
  const [confirming, setConfirming] = useState(false);
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [result, setResult] = useState<UndoBatchResponse | null>(null);
  const keyRef = useRef(generateReviewActionKey(`undo-batch-${batch.id}`));

  useEffect(() => {
    const timer = window.setInterval(() => setNowMs(Date.now()), 15_000);
    return () => window.clearInterval(timer);
  }, []);

  if (!Number.isFinite(expiresAt) || typeof undoBatch !== 'function') return null;
  const remainingMs = expiresAt - nowMs;
  if (remainingMs <= 0 && !result && !error) return null;
  const minutesLeft = Math.max(1, Math.ceil(remainingMs / 60_000));

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!reason.trim()) return;
    setSaving(true);
    setError('');
    try {
      const res = await undoBatch(batch.id, { action_key: keyRef.current, reason: reason.trim() });
      setResult(res);
      setConfirming(false);
      onUndone();
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) {
        keyRef.current = generateReviewActionKey(`undo-batch-${batch.id}`);
      }
      setError(err instanceof Error ? err.message : 'Could not undo this approval.');
    } finally {
      setSaving(false);
    }
  };

  const reverted = result ? result.summary.reverted > 0 : false;
  return (
    // Pinned to the bottom of the screen, so the Undo is in view wherever the approved card was.
    <section
      aria-label="Undo approval"
      data-testid="single-undo-notice"
      className="fixed inset-x-3 bottom-3 z-40 min-w-0 space-y-2 rounded-2xl border border-success-200 bg-success-50 px-3.5 py-2.5 text-sm text-success-900 shadow-lg sm:inset-x-auto sm:right-6 sm:bottom-6 sm:w-[28rem] sm:max-w-[calc(100vw-3rem)]"
    >
      {result ? (
        <div className="flex flex-wrap items-center justify-between gap-2">
          <p role="status" className="min-w-0 break-words">
            {result.already_undone
              ? 'Already undone.'
              : reverted
              ? `${label} is back in Waiting.`
              : (result.results[0]?.message ?? `${label} kept its newer review, so nothing was undone.`)}
          </p>
          <Button type="button" size="sm" variant="ghost" onClick={onDismiss}>Dismiss</Button>
        </div>
      ) : (
        <>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <p className="min-w-0 break-words">
              <span role="status">Approved {label}.</span>{' '}
              {remainingMs > 0
                ? <>You can undo it for {minutesLeft} more {minutesLeft === 1 ? 'minute' : 'minutes'} (until {formatGuamInstant(batch.undo_expires_at as string)}).</>
                : 'The 15-minute undo window has closed.'}
            </p>
            {!confirming && (
              <div className="flex shrink-0 gap-2">
                {remainingMs > 0 && (
                  <Button type="button" size="sm" variant="outline" onClick={() => setConfirming(true)}>
                    Undo
                  </Button>
                )}
                <Button type="button" size="sm" variant="ghost" onClick={onDismiss}>Dismiss</Button>
              </div>
            )}
          </div>
          {error && <Alert tone="error">{error}</Alert>}
          {confirming && (
            <form className="flex flex-col gap-2 sm:flex-row sm:items-center" onSubmit={(event) => void submit(event)}>
              <Input
                aria-label="Undo approval reason"
                placeholder="Why are you undoing this approval?"
                value={reason}
                maxLength={1000}
                onChange={(event) => setReason(event.target.value)}
              />
              <div className="flex shrink-0 gap-2">
                <Button type="submit" size="sm" disabled={saving || !reason.trim()}>
                  {saving ? 'Undoing…' : 'Confirm undo'}
                </Button>
                <Button type="button" size="sm" variant="ghost" disabled={saving} onClick={() => setConfirming(false)}>
                  Cancel
                </Button>
              </div>
            </form>
          )}
        </>
      )}
    </section>
  );
}

interface ReviewBatchesPanelProps {
  /** Batches exist only in eligible demo companies; the queue says so, and nothing is fetched otherwise. */
  enabled: boolean;
  reviewsApi: Partial<Pick<TimekeepingReviewsApi, 'listBatches' | 'undoBatch'>>;
  refreshToken: number;
  /** Worker name + shift date labels keyed by shift ID for Undo Batch results. */
  shiftLabels?: ReadonlyMap<string, string>;
  onUndone: () => void;
}

function undoRowLabel(row: UndoBatchResult, shiftLabels?: ReadonlyMap<string, string>): string {
  const workerName = row.worker_name?.trim();
  if (workerName) {
    return row.work_date ? `${workerName} · ${row.work_date}` : workerName;
  }
  return shiftLabels?.get(String(row.shift_id)) ?? `Shift #${row.shift_id}`;
}

/** Keeps only well-formed batch rows, so one bad entry never breaks the panel. */
function validBatches(raw: unknown): TimekeepingReviewBatchItem[] {
  if (!Array.isArray(raw)) return [];
  return raw.filter((row): row is TimekeepingReviewBatchItem => {
    if (typeof row !== 'object' || row === null) return false;
    const batch = row as Partial<TimekeepingReviewBatchItem>;
    return (typeof batch.id === 'string' || typeof batch.id === 'number')
      && typeof batch.saved_count === 'number'
      && typeof batch.created_at === 'string'
      && typeof batch.reason === 'string';
  });
}

/** Recent bulk approval batches in the reviewer's scope, with reversible undo (p3.09). */
export function ReviewBatchesPanel({ enabled, reviewsApi, refreshToken, shiftLabels, onUndone }: ReviewBatchesPanelProps): ReactElement | null {
  const [batches, setBatches] = useState<TimekeepingReviewBatchItem[] | null>(null);
  const [hidden, setHidden] = useState(false);
  // Collapsed by default to one short line, so the shifts list stays near the top as approvals pile up.
  const [expanded, setExpanded] = useState(false);
  const [undoTarget, setUndoTarget] = useState<TimekeepingReviewBatchItem | null>(null);
  const [undoReason, setUndoReason] = useState('');
  const [undoSaving, setUndoSaving] = useState(false);
  const [undoError, setUndoError] = useState('');
  const [undoResult, setUndoResult] = useState<UndoBatchResponse | null>(null);
  const undoKeyRef = useRef('');
  const loadSeqRef = useRef(0);

  const load = useCallback(async (): Promise<void> => {
    if (!enabled || typeof reviewsApi.listBatches !== 'function') {
      setBatches(null);
      return;
    }
    const seq = ++loadSeqRef.current;
    try {
      const data = await reviewsApi.listBatches();
      // An unexpected reply is treated as "no batches"; this panel never blocks the queue.
      if (seq === loadSeqRef.current) {
        setBatches(validBatches(data?.batches));
        setHidden(false);
      }
    } catch (err) {
      if (seq === loadSeqRef.current && err instanceof ApiError && (err.status === 403 || err.status === 404)) {
        setHidden(true);
      }
    }
  }, [enabled, reviewsApi]);

  useEffect(() => {
    void load();
    return () => { loadSeqRef.current += 1; };
  }, [load, refreshToken]);

  if (hidden || batches === null || batches.length === 0) return null;

  const openUndo = (batch: TimekeepingReviewBatchItem): void => {
    undoKeyRef.current = generateReviewActionKey(`undo-batch-${batch.id}`);
    setUndoReason('');
    setUndoError('');
    setUndoResult(null);
    setUndoTarget(batch);
  };

  const closeUndo = (changed: boolean): void => {
    setUndoTarget(null);
    setUndoResult(null);
    setUndoError('');
    if (changed) {
      void load();
      onUndone();
    }
  };

  const submitUndo = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!undoTarget || !undoReason.trim() || typeof reviewsApi.undoBatch !== 'function') return;
    setUndoSaving(true);
    setUndoError('');
    try {
      const res = await reviewsApi.undoBatch(undoTarget.id, {
        action_key: undoKeyRef.current,
        reason: undoReason.trim(),
      });
      setUndoResult(res);
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) {
        undoKeyRef.current = generateReviewActionKey(`undo-batch-${undoTarget.id}`);
      }
      setUndoError(err instanceof Error ? err.message : 'Could not undo this approval batch.');
    } finally {
      setUndoSaving(false);
    }
  };

  const undoable = batches.filter((batch) => batch.reversible && batch.status !== 'undone').length;
  return (
    <Card data-testid="recent-approvals">
      <div className="flex flex-wrap items-center justify-between gap-2 px-3.5 py-2.5">
        <p className="min-w-0 text-sm">
          <span className="font-semibold text-neutral-900">Recent approvals</span>
          <span className="text-neutral-600">
            {` (${batches.length}) · `}
            {undoable > 0 ? `${undoable} can still be undone` : 'none can be undone now'}
          </span>
        </p>
        <Button
          type="button"
          variant="ghost"
          size="sm"
          className="shrink-0"
          aria-expanded={expanded}
          aria-controls="recent-approvals-list"
          onClick={() => setExpanded((value) => !value)}
        >
          {expanded ? 'Hide' : 'Show'}
        </Button>
      </div>
      {expanded && (
        <CardContent id="recent-approvals-list" className="space-y-2 border-t border-neutral-100 pt-2">
          <p className="text-xs text-muted-foreground">
            An approval can be undone for 15 minutes. Undo puts its shifts back in Waiting. A shift that changed since stays as it is.
          </p>
          <ul className="max-h-72 divide-y overflow-y-auto text-sm" aria-label="Recent approval batches">
            {batches.map((batch) => (
              <li key={batch.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
                <div className="space-y-2">
                  <div className="flex flex-wrap items-center gap-2">
                    <span className="font-medium">
                      {batch.saved_count} {batch.saved_count === 1 ? 'shift' : 'shifts'} approved
                    </span>
                    <Badge variant={batch.status === 'undone' ? 'default' : 'success'}>
                      {batch.status === 'undone' ? 'Undone' : 'Approved'}
                    </Badge>
                  </div>
                  <p className="text-xs text-muted-foreground">
                    Approved by {batch.actor_name} on {formatGuamInstant(batch.finalized_at ?? batch.created_at)} · Reason: {batch.reason}
                  </p>
                  {batch.reversible && batch.undo_expires_at && (
                    <p className="text-xs text-muted-foreground">Undo available until {formatGuamInstant(batch.undo_expires_at)}</p>
                  )}
                  {batch.status === 'undone' && (
                    <p className="text-xs text-muted-foreground">
                      Undone by {batch.undone_by_name ?? 'a reviewer'}
                      {batch.undone_at ? ` on ${formatGuamInstant(batch.undone_at)}` : ''}
                      {` · ${undoResultSummary(batch.reverted_count, batch.preserved_count).replace(/\.$/, '')}`}
                      {batch.undo_reason ? ` · Reason: ${batch.undo_reason}` : ''}
                    </p>
                  )}
                </div>
                {batch.reversible && typeof reviewsApi.undoBatch === 'function' && (
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    className="shrink-0"
                    onClick={() => openUndo(batch)}
                  >
                    {batch.requested_count === 1 ? 'Undo' : 'Undo batch'}
                  </Button>
                )}
              </li>
            ))}
          </ul>
        </CardContent>
      )}

      <Dialog open={undoTarget !== null} onOpenChange={(next) => { if (!next && !undoSaving) closeUndo(undoResult !== null); }}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>
              Undo approval of {undoTarget?.saved_count} {undoTarget?.saved_count === 1 ? 'shift' : 'shifts'}
            </DialogTitle>
            <DialogDescription>
              These shifts go back to Waiting, and the undo is kept in each shift&apos;s history. A shift that was changed, reviewed again or locked since stays as it is.
            </DialogDescription>
          </DialogHeader>
          {undoResult ? (
            <div className="space-y-4">
              <Alert tone={undoResult.summary.preserved > 0 ? 'warning' : 'success'}>
                {undoResult.already_undone
                  ? `This approval was already undone by ${undoResult.batch.undone_by_name ?? 'a reviewer'}. Shifts that changed since stay as they are.`
                  : undoResultSummary(undoResult.summary.reverted, undoResult.summary.preserved)}
              </Alert>
              <ul className="max-h-72 divide-y overflow-y-auto text-sm" aria-label="Undo batch results">
                {undoResult.results.map((row) => (
                  <li key={row.shift_id} className="py-2">
                    <div className="flex items-center justify-between gap-2">
                      <span className="min-w-0 break-words">{undoRowLabel(row, shiftLabels)}</span>
                      <Badge variant={UNDO_OUTCOME_BADGE[row.outcome]}>{UNDO_OUTCOME_LABEL[row.outcome]}</Badge>
                    </div>
                    {row.outcome === 'preserved' && row.message && (
                      <p className="text-xs text-muted-foreground">{row.message}</p>
                    )}
                  </li>
                ))}
              </ul>
              <DialogFooter>
                <Button type="button" onClick={() => closeUndo(true)}>Done</Button>
              </DialogFooter>
            </div>
          ) : (
            <form className="space-y-4" onSubmit={(event) => void submitUndo(event)}>
              {undoError && <Alert tone="error">{undoError}</Alert>}
              <label className="block space-y-2 text-sm">
                <span className="font-medium">Undo reason (required)</span>
                <Input
                  aria-label="Undo batch reason"
                  placeholder="Why are you undoing this approval?"
                  value={undoReason}
                  maxLength={1000}
                  onChange={(event) => setUndoReason(event.target.value)}
                />
              </label>
              <DialogFooter>
                <Button type="button" variant="outline" disabled={undoSaving} onClick={() => closeUndo(false)}>Cancel</Button>
                <Button type="submit" disabled={undoSaving || !undoReason.trim()}>
                  {undoSaving ? 'Undoing…' : 'Confirm undo'}
                </Button>
              </DialogFooter>
            </form>
          )}
        </DialogContent>
      </Dialog>
    </Card>
  );
}

type LockPeriod = { start_date: string; end_date: string };

function eligibleLockPeriod(period: LockPeriod | null | undefined, active: TimekeepingPeriodLock[], guamToday: string) {
  if (!period || period.end_date >= guamToday) return null;
  const overlaps = active.some((lock) => lock.starts_on <= period.end_date && lock.ends_on >= period.start_date);
  return overlaps ? null : period;
}

/** Locked periods, locking a reviewed range, and the audited unlock. */
export function PeriodLocksPanel({
  audience = 'staff',
  suggestedPeriod,
  onChanged,
  onDialogOpenChange,
  onUnavailable,
  canFixShifts = true,
}: {
  audience?: 'staff' | 'client';
  /** The cutoff's pay period, which the lock form starts with once its last day is over. */
  suggestedPeriod?: LockPeriod | null;
  onChanged: () => void;
  onDialogOpenChange?: (open: boolean) => void;
  /** Called when this person may not see the locks, or time tracking is off. Pass a stable function. */
  onUnavailable?: () => void;
  /** Whether this person can open this company's shifts in Review shifts. */
  canFixShifts?: boolean;
}) {
  const locks = audience === 'client' ? clientTimekeepingPeriodLocksApi : timekeepingPeriodLocksApi;
  const postWithStepUp = useStepUpPost();
  const [workspace, setWorkspace] = useState<TimekeepingPeriodLocksWorkspace | null>(null);
  const [hidden, setHidden] = useState(false);
  const [loadFailed, setLoadFailed] = useState(false);
  const [formOpen, setFormOpen] = useState(false);
  const [saved, setSaved] = useState('');
  const [startsOn, setStartsOn] = useState('');
  const [endsOn, setEndsOn] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [unlockTarget, setUnlockTarget] = useState<TimekeepingPeriodLock | null>(null);
  const [unlockReason, setUnlockReason] = useState('');
  const [unlockError, setUnlockError] = useState('');
  const lockKeyRef = useRef(generateReviewActionKey('lock'));
  const unlockKeyRef = useRef('');

  const guamToday = useGuamToday();
  const loadSeqRef = useRef(0);

  // Resolves to the list just loaded, or null when it failed or a newer load replaced it.
  const load = useCallback(async (): Promise<TimekeepingPeriodLocksWorkspace | null> => {
    const seq = ++loadSeqRef.current;
    try {
      const next = await locks.list();
      if (seq !== loadSeqRef.current) return null;
      const usable = next && Array.isArray(next.locks) ? next : null;
      setWorkspace(usable);
      setLoadFailed(false);
      return usable;
    } catch (err) {
      if (seq !== loadSeqRef.current) return null;
      if (err instanceof ApiError && (err.status === 403 || err.status === 404)) {
        setHidden(true);
        onUnavailable?.();
      } else setLoadFailed(true);
      return null;
    }
  }, [locks, onUnavailable]);

  useEffect(() => {
    void load();
    // A load still in flight when the panel goes away must not set state.
    return () => { loadSeqRef.current += 1; };
  }, [load]);

  useEffect(() => {
    onDialogOpenChange?.(unlockTarget !== null);
  }, [onDialogOpenChange, unlockTarget]);

  const all = workspace?.locks ?? [];
  const active = all.filter((lock) => lock.status === 'locked');
  const past = all.filter((lock) => lock.status === 'unlocked');
  const prefill = eligibleLockPeriod(suggestedPeriod, active, guamToday);
  const datesTouchedRef = useRef(false);

  useEffect(() => {
    if (!formOpen || datesTouchedRef.current || startsOn || endsOn || !prefill) return;
    setStartsOn(prefill.start_date);
    setEndsOn(prefill.end_date);
  }, [formOpen, startsOn, endsOn, prefill]);

  if (hidden) return null;
  // A failed load says so, beside any list already shown, rather than leave out that dates may be locked.
  const loadFailure = loadFailed ? (
    <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <span>{workspace ? 'Locked dates couldn’t be refreshed, so this list may be out of date.' : 'Locked dates couldn’t be loaded.'}</span>
      <Button type="button" variant="outline" size="sm" onClick={() => void load()}>Try again</Button>
    </Alert>
  ) : null;
  if (!workspace) return loadFailure ? <div data-time-lock-part="locks">{loadFailure}</div> : null;

  const openForm = () => {
    datesTouchedRef.current = false;
    setStartsOn(prefill?.start_date ?? '');
    setEndsOn(prefill?.end_date ?? '');
    setReason('');
    setError('');
    setSaved('');
    setFormOpen(true);
  };

  const lockPeriod = async (event: FormEvent) => {
    event.preventDefault();
    if (!startsOn || !endsOn || !reason.trim()) return;
    setSaving(true);
    setError('');
    try {
      const { lock } = await locks.lock({ action_key: lockKeyRef.current, starts_on: startsOn, ends_on: endsOn, reason: reason.trim() }, postWithStepUp);
      lockKeyRef.current = generateReviewActionKey('lock');
      setFormOpen(false);
      const range = formatDateRange(startsOn, endsOn);
      // A retried lock returns the lock as it is now, which someone may have unlocked since.
      const fresh = await load();
      const stillLocked = lock?.status === 'locked' && !fresh?.locks.some((row) => row.id === lock.id && row.status !== 'locked');
      setSaved(stillLocked ? `${range} is locked.` : `${range} was locked, but someone has unlocked it since.`);
      onChanged();
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) lockKeyRef.current = generateReviewActionKey('lock');
      setError(err instanceof Error ? err.message : 'Could not lock the period.');
    } finally {
      setSaving(false);
    }
  };

  const unlock = async (event: FormEvent) => {
    event.preventDefault();
    if (!unlockTarget || !unlockReason.trim()) return;
    setSaving(true);
    setUnlockError('');
    try {
      const target = unlockTarget;
      await locks.unlock(target.id, { action_key: unlockKeyRef.current, reason: unlockReason.trim() }, postWithStepUp);
      setUnlockTarget(null);
      const range = formatDateRange(target.starts_on, target.ends_on);
      // The unlock removes this lock only: say the dates are open only when no other lock covers them.
      const fresh = await load();
      const relocked = fresh?.locks.some((row) => row.status === 'locked' && row.starts_on <= target.ends_on && row.ends_on >= target.starts_on);
      setSaved(fresh === null ? `The lock on ${range} was removed.`
        : relocked ? `The lock on ${range} was removed, but another lock now covers some of these dates.`
          : `${range} is open for changes again.`);
      onChanged();
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) unlockKeyRef.current = generateReviewActionKey('unlock');
      setUnlockError(err instanceof Error ? err.message : 'Could not unlock the period.');
    } finally {
      setSaving(false);
    }
  };

  return (
    <section aria-labelledby="tk-locks-heading" data-time-lock-part="locks" className="min-w-0 space-y-3">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0 flex-1 basis-64 space-y-1">
          <h3 id="tk-locks-heading" className="text-base font-semibold">Locked dates</h3>
          <p className="text-sm text-neutral-600">
            {workspace.can_unlock
              ? 'Lock dates once their shifts are checked. Unlocking them, or correcting a locked shift, needs a reason.'
              : 'Only people allowed to lock time for this company can unlock dates or correct a locked shift.'}
          </p>
        </div>
        {workspace.can_lock && !formOpen && (
          <Button type="button" variant="outline" size="sm" className="shrink-0" onClick={openForm}>Lock dates</Button>
        )}
      </div>
      {loadFailure}
      {saved && <Alert tone="success" role="status">{saved}</Alert>}
      {workspace.can_lock && formOpen && (
        <form aria-label="Lock dates" className="grid min-w-0 grid-cols-1 gap-3 rounded-lg border border-neutral-200 p-3 sm:grid-cols-4" onSubmit={(event) => void lockPeriod(event)}>
          {error && <div className="min-w-0 sm:col-span-4"><Alert tone="error">{error}</Alert></div>}
          <label className="min-w-0 space-y-1 text-sm">
            <span className="text-neutral-700">From</span>
            <Input type="date" aria-label="Lock from" className="min-w-0 w-full max-w-full box-border" value={startsOn} onChange={(event) => { datesTouchedRef.current = true; setStartsOn(event.target.value); }} />
          </label>
          <label className="min-w-0 space-y-1 text-sm">
            <span className="text-neutral-700">Through</span>
            <Input type="date" aria-label="Lock through" className="min-w-0 w-full max-w-full box-border" value={endsOn} onChange={(event) => { datesTouchedRef.current = true; setEndsOn(event.target.value); }} />
          </label>
          <label className="min-w-0 space-y-1 text-sm sm:col-span-2">
            <span className="text-neutral-700">Reason</span>
            <Input aria-label="Lock reason" className="min-w-0 w-full max-w-full box-border" value={reason} maxLength={1000} onChange={(event) => setReason(event.target.value)} />
          </label>
          <div className="flex min-w-0 gap-2 sm:col-span-4">
            <Button type="submit" size="sm" disabled={saving || !startsOn || !endsOn || !reason.trim()}>{saving ? 'Locking…' : 'Lock these dates'}</Button>
            <Button type="button" size="sm" variant="ghost" disabled={saving} onClick={() => setFormOpen(false)}>Cancel</Button>
          </div>
        </form>
      )}
      {active.length === 0 ? (
        <p className="text-sm text-neutral-600">No dates are locked.</p>
      ) : (
        <>
        {workspace.can_unlock && (
          <dl data-testid="tk-locks-what-opens" className="space-y-2 rounded-lg bg-neutral-50 p-3 text-sm text-neutral-700">
            <div>
              <dt className="font-semibold text-neutral-900">To change one shift</dt>
              <dd>{canFixShifts ? 'Don’t unlock. Fix it in Review shifts and give a reason.' : 'Don’t unlock. Someone with time-lock rights who reviews this client’s shifts can fix it in Review shifts.'} Everyone else’s hours stay locked.</dd>
            </div>
            <div>
              <dt className="font-semibold text-neutral-900">To change one person’s hours</dt>
              <dd>Fix their shifts one at a time, the same way. Dates can’t be unlocked for just one person.</dd>
            </div>
            <div>
              <dt className="font-semibold text-neutral-900">To change everyone’s hours</dt>
              <dd>Unlock opens those dates for all staff until they’re locked again.</dd>
            </div>
          </dl>
        )}
        <ul className="divide-y divide-neutral-200 text-sm" aria-label="Locked dates">
          {active.map((lock) => (
            <li key={lock.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
              <span className="min-w-0">
                <span className="font-medium text-neutral-900">{formatDateRange(lock.starts_on, lock.ends_on)}</span>
                <span className="block break-words text-xs text-neutral-600">{lock.lock_reason ? `${lock.lock_reason} · ` : ''}Locked by {lock.locked_by ?? 'someone'}</span>
              </span>
              {workspace.can_unlock && (
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  className="shrink-0"
                  aria-label={`Unlock ${formatDateRange(lock.starts_on, lock.ends_on)}`}
                  onClick={() => {
                    unlockKeyRef.current = generateReviewActionKey('unlock');
                    setUnlockReason('');
                    setUnlockError('');
                    setSaved('');
                    setUnlockTarget(lock);
                  }}
                >
                  Unlock
                </Button>
              )}
            </li>
          ))}
        </ul>
        </>
      )}
      {past.length > 0 && (
        <details className="text-sm">
          <summary className="min-h-11 cursor-pointer py-2.5 font-medium text-neutral-800">History ({past.length})</summary>
          <ul className="space-y-2 pb-1 text-neutral-700">
            {past.map((lock) => (
              <li key={lock.id} className="break-words">
                <span className="font-medium text-neutral-900">{formatDateRange(lock.starts_on, lock.ends_on)}</span>
                <span className="block text-xs text-neutral-600">Locked by {lock.locked_by ?? 'someone'}{lock.lock_reason ? `: ${lock.lock_reason}` : ''}</span>
                <span className="block text-xs text-neutral-600">
                  Unlocked by {lock.unlocked_by ?? 'someone'}{lock.unlocked_at ? ` on ${formatGuamDate(lock.unlocked_at)}` : ''}{lock.unlock_reason ? `: ${lock.unlock_reason}` : ''}
                </span>
              </li>
            ))}
          </ul>
        </details>
      )}

      <Dialog open={unlockTarget !== null} onOpenChange={(next) => { if (!next && !saving) setUnlockTarget(null); }}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Unlock {unlockTarget ? formatDateRange(unlockTarget.starts_on, unlockTarget.ends_on) : 'dates'}</DialogTitle>
            <DialogDescription>This opens these dates for all staff, not one person, until they’re locked again. Your name and reason are kept with the lock.</DialogDescription>
          </DialogHeader>
          <form className="space-y-3" onSubmit={(event) => void unlock(event)}>
            {unlockError && <Alert tone="error">{unlockError}</Alert>}
            <label className="block space-y-1 text-sm">
              <span className="font-medium">Reason (required)</span>
              <Input aria-label="Unlock reason" value={unlockReason} maxLength={1000} onChange={(event) => setUnlockReason(event.target.value)} />
            </label>
            <DialogFooter>
              <Button type="button" variant="outline" disabled={saving} onClick={() => setUnlockTarget(null)}>Cancel</Button>
              <Button type="submit" disabled={saving || !unlockReason.trim()}>Unlock</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </section>
  );
}
