import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { formatGuamInstant, readableSummary } from '@/lib/guam-instant';
import { ApiError } from '@/services/api';
import {
  timekeepingPeriodLocksApi,
  type TimekeepingPeriodLock,
  type TimekeepingPeriodLocksWorkspace,
} from '@/services/timekeeping-period-locks';
import {
  generateReviewActionKey,
  timekeepingReviewsApi,
  type BulkDecisionItem,
  type BulkDecisionResponse,
  type TimekeepingShiftHistoryEvent,
} from '@/services/timekeeping-reviews';

// Stuck time, bulk review and period locks for Shift review (p2.09).

const OUTCOME_BADGE = { saved: 'success', replayed: 'default', refused: 'danger' } as const;
const OUTCOME_LABEL = { saved: 'Saved', replayed: 'Already saved', refused: 'Not saved' } as const;
const CHANNEL_LABEL: Record<string, string> = {
  staff_assisted: 'Staff',
  system: 'System',
  bulk_review: 'Bulk review',
  review: 'Review',
  worker: 'Worker',
  phone: 'Phone',
  kiosk: 'Kiosk',
  manual_recovery: 'Worker recovery',
};

/** Everything that happened to a shift, oldest first, with who and why. */
export function ShiftHistory({ events }: { events: TimekeepingShiftHistoryEvent[] }) {
  const items = Array.isArray(events) ? events : [];
  return (
    <Card>
      <CardHeader>
        <CardTitle>Shift history</CardTitle>
      </CardHeader>
      <CardContent>
        {items.length === 0 ? (
          <p className="text-sm text-muted-foreground">Nothing recorded yet.</p>
        ) : (
          <ol className="space-y-2 text-xs" aria-label="Shift history">
            {items.map((event, index) => (
              <li key={`${event.kind}-${index}`} className="rounded border p-2">
                <div className="flex items-center justify-between gap-2">
                  <span className="font-medium">{readableSummary(event.summary)}</span>
                  <Badge variant={event.channel === 'system' ? 'warning' : 'default'}>{CHANNEL_LABEL[event.channel] ?? event.channel}</Badge>
                </div>
                <p className="text-muted-foreground">
                  {event.occurred_at && <time dateTime={event.occurred_at}>{formatGuamInstant(event.occurred_at)}</time>}
                  {' · '}{event.actor}
                </p>
                {event.reason && <p>Reason: {event.reason}</p>}
              </li>
            ))}
          </ol>
        )}
      </CardContent>
    </Card>
  );
}

interface BulkReviewDialogProps {
  open: boolean;
  status: 'approved' | 'needs_correction';
  items: (BulkDecisionItem & { label: string })[];
  onClose: (changed: boolean) => void;
}

/** One reason for every selected shift; shows what happened to each. */
export function BulkReviewDialog({ open, status, items, onClose }: BulkReviewDialogProps) {
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [result, setResult] = useState<BulkDecisionResponse | null>(null);
  const actionKeyRef = useRef('');

  useEffect(() => {
    if (!open) return;
    actionKeyRef.current = generateReviewActionKey('bulk');
    setReason('');
    setError('');
    setResult(null);
  }, [open]);

  const labels = new Map(items.map((item) => [item.shift_id, item.label]));

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (!reason.trim() || items.length === 0) return;
    setSaving(true);
    setError('');
    try {
      const response = await timekeepingReviewsApi.bulkDecide({
        action_key: actionKeyRef.current,
        review_status: status,
        reason: reason.trim(),
        items: items.map((item) => ({
          shift_id: item.shift_id,
          expected_correction_revision: item.expected_correction_revision,
          expected_decision_number: item.expected_decision_number,
          expected_revision_token: item.expected_revision_token,
        })),
      });
      setResult(response);
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) actionKeyRef.current = generateReviewActionKey('bulk');
      setError(err instanceof Error ? err.message : 'Could not save the bulk review.');
    } finally {
      setSaving(false);
    }
  };

  const verb = status === 'approved' ? 'Approve' : 'Send back';
  return (
    <Dialog open={open} onOpenChange={(next) => { if (!next && !saving) onClose(result !== null); }}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>{verb} {items.length} selected {items.length === 1 ? 'shift' : 'shifts'}</DialogTitle>
          <DialogDescription>
            Each shift gets its own decision with your reason. Shifts that changed since you loaded them, or that you can&apos;t review, are skipped and listed.
          </DialogDescription>
        </DialogHeader>
        {result ? (
          <div className="space-y-3">
            <Alert tone={result.summary.refused > 0 ? 'warning' : 'success'}>
              {result.summary.saved} saved, {result.summary.replayed} already saved, {result.summary.refused} not saved.
            </Alert>
            <ul className="max-h-72 divide-y overflow-y-auto text-sm" aria-label="Bulk review results">
              {result.results.map((row) => (
                <li key={row.shift_id} className="py-2">
                  <div className="flex items-center justify-between gap-2">
                    <span>{labels.get(row.shift_id) ?? `Shift #${row.shift_id}`}</span>
                    <Badge variant={OUTCOME_BADGE[row.outcome]}>{OUTCOME_LABEL[row.outcome]}</Badge>
                  </div>
                  {row.outcome === 'refused' && <p className="text-xs text-muted-foreground">{row.message}</p>}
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
            <label className="block space-y-1 text-sm">
              <span className="font-medium">Reason (required)</span>
              <Input aria-label="Bulk review reason" value={reason} maxLength={1000} onChange={(event) => setReason(event.target.value)} />
            </label>
            <DialogFooter>
              <Button type="button" variant="outline" disabled={saving} onClick={() => onClose(false)}>Cancel</Button>
              <Button type="submit" disabled={saving || !reason.trim()}>{verb} {items.length}</Button>
            </DialogFooter>
          </form>
        )}
      </DialogContent>
    </Dialog>
  );
}

/** Locked periods, locking a reviewed range, and the audited unlock. */
export function PeriodLocksPanel({ onChanged }: { onChanged: () => void }) {
  const [workspace, setWorkspace] = useState<TimekeepingPeriodLocksWorkspace | null>(null);
  const [hidden, setHidden] = useState(false);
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

  const loadSeqRef = useRef(0);

  const load = useCallback(async () => {
    const seq = ++loadSeqRef.current;
    try {
      const next = await timekeepingPeriodLocksApi.list();
      if (seq === loadSeqRef.current) setWorkspace(next && Array.isArray(next.locks) ? next : null);
    } catch (err) {
      if (seq === loadSeqRef.current && err instanceof ApiError && (err.status === 403 || err.status === 404)) setHidden(true);
    }
  }, []);

  useEffect(() => {
    void load();
    // A load still in flight when the panel goes away must not set state.
    return () => { loadSeqRef.current += 1; };
  }, [load]);

  if (hidden || !workspace) return null;

  const lockPeriod = async (event: FormEvent) => {
    event.preventDefault();
    if (!startsOn || !endsOn || !reason.trim()) return;
    setSaving(true);
    setError('');
    try {
      await timekeepingPeriodLocksApi.lock({ action_key: lockKeyRef.current, starts_on: startsOn, ends_on: endsOn, reason: reason.trim() });
      lockKeyRef.current = generateReviewActionKey('lock');
      setStartsOn('');
      setEndsOn('');
      setReason('');
      await load();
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
      await timekeepingPeriodLocksApi.unlock(unlockTarget.id, { action_key: unlockKeyRef.current, reason: unlockReason.trim() });
      setUnlockTarget(null);
      await load();
      onChanged();
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) unlockKeyRef.current = generateReviewActionKey('unlock');
      setUnlockError(err instanceof Error ? err.message : 'Could not unlock the period.');
    } finally {
      setSaving(false);
    }
  };

  const active = (workspace.locks ?? []).filter((lock) => lock.status === 'locked');
  return (
    <Card>
      <CardHeader>
        <CardTitle>Locked periods</CardTitle>
        <p className="text-sm text-muted-foreground">
          Only days that have ended can be locked, and not while someone is still clocked in. Time in a locked period can&apos;t be clocked, split, recorded, corrected or approved. An organization admin can still correct it here by acknowledging the lock, or unlock it with a reason.
        </p>
      </CardHeader>
      <CardContent className="space-y-3">
        {active.length === 0 ? (
          <p className="text-sm text-muted-foreground">No periods are locked.</p>
        ) : (
          <ul className="divide-y text-sm" aria-label="Locked periods">
            {active.map((lock) => (
              <li key={lock.id} className="flex items-center justify-between gap-2 py-2">
                <span>
                  <span className="font-medium">{lock.starts_on} to {lock.ends_on}</span>
                  <span className="block text-xs text-muted-foreground">{lock.lock_reason} · Locked by {lock.locked_by}</span>
                </span>
                {workspace.can_unlock && (
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    className="min-h-11 shrink-0 sm:min-h-9"
                    onClick={() => {
                      unlockKeyRef.current = generateReviewActionKey('unlock');
                      setUnlockReason('');
                      setUnlockError('');
                      setUnlockTarget(lock);
                    }}
                  >
                    Unlock
                  </Button>
                )}
              </li>
            ))}
          </ul>
        )}
        {workspace.can_lock && (
          <form className="grid gap-3 sm:grid-cols-4" onSubmit={(event) => void lockPeriod(event)}>
            {error && <div className="sm:col-span-4"><Alert tone="error">{error}</Alert></div>}
            <label className="space-y-1 text-sm">
              <span>From</span>
              <Input type="date" aria-label="Lock from" value={startsOn} onChange={(event) => setStartsOn(event.target.value)} />
            </label>
            <label className="space-y-1 text-sm">
              <span>Through</span>
              <Input type="date" aria-label="Lock through" value={endsOn} onChange={(event) => setEndsOn(event.target.value)} />
            </label>
            <label className="space-y-1 text-sm sm:col-span-2">
              <span>Reason</span>
              <Input aria-label="Lock reason" value={reason} maxLength={1000} onChange={(event) => setReason(event.target.value)} />
            </label>
            <div className="sm:col-span-4">
              <Button type="submit" variant="outline" disabled={saving || !startsOn || !endsOn || !reason.trim()}>Lock period</Button>
            </div>
          </form>
        )}
      </CardContent>

      <Dialog open={unlockTarget !== null} onOpenChange={(next) => { if (!next && !saving) setUnlockTarget(null); }}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Unlock {unlockTarget?.starts_on} to {unlockTarget?.ends_on}</DialogTitle>
            <DialogDescription>Routine time changes open again for these dates. Your name and reason are kept with the lock.</DialogDescription>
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
    </Card>
  );
}
