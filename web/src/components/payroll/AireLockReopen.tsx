import { useState, type FormEvent, type ReactElement } from 'react';
import { LockOpen } from 'lucide-react';
import { earliestLockChange, formatLockTime, fromGuamInput, toGuamInput } from '@/lib/aire-payroll-calendar';
import { payPeriodsApi } from '@/services/api';
import type { AireLockReopen as AireLockReopenState, AireLockReopenEntry } from '@/types';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';

type Props = {
  payPeriodId: number;
  reopen: AireLockReopenState;
  /** The lock AIRE used for the hours it locked. */
  lockedAt: string;
  canReopen: boolean;
  now: Date;
  currentTime: () => Date;
  onChanged: () => Promise<void> | void;
};

/** Reopen a lock time tracking already applied, so managers can finish approvals before the regular pay run. */
export function AireLockReopen({ payPeriodId, reopen, lockedAt, canReopen, now, currentTime, onChanged }: Props): ReactElement | null {
  const [open, setOpen] = useState(false);
  const showButton = canReopen && reopen.available;
  const showReason = canReopen && !reopen.available && reopen.locked && !!reopen.unavailable_reason;
  if (!showButton && !showReason && reopen.history.length === 0) return null;

  return (
    <div className="mt-3 space-y-2">
      {reopen.history.map((entry, index) => (
        <ReopenLine key={entry.override_id} entry={entry}
          refusedMessage={entry.refused_message !== undefined ? entry.refused_message : index === 0 ? reopen.refused_message : null} />
      ))}
      {showButton && (
        <Button type="button" size="sm" variant="outline" className="max-sm:min-h-[44px] max-sm:w-full" onClick={() => setOpen(true)}>
          <LockOpen className="mr-2 h-4 w-4" aria-hidden="true" />Reopen lock
        </Button>
      )}
      {showReason && <p className="text-xs text-neutral-600">Reopen lock isn&apos;t available. {sentence(reopen.unavailable_reason!)}</p>}
      {open && (
        <ReopenDialog
          payPeriodId={payPeriodId}
          reopen={reopen}
          lockedAt={lockedAt}
          now={now}
          currentTime={currentTime}
          onClose={() => setOpen(false)}
          onDone={async () => { setOpen(false); await onChanged(); }}
        />
      )}
    </div>
  );
}

const sentence = (text: string): string => (/[.!?]$/.test(text) ? text : `${text}.`);

function ReopenLine({ entry, refusedMessage }: { entry: AireLockReopenEntry; refusedMessage: string | null }): ReactElement {
  const who = entry.set_by_name || 'An admin';
  if (entry.state === 'blocked') {
    return (
      <div role="status" className="rounded-lg border border-danger-200 bg-danger-50 px-3 py-2 text-sm text-danger-900">
        <p className="font-semibold">This reopen couldn&apos;t finish{entry.blocked_message ? `: ${entry.blocked_message}` : '.'}</p>
        <p className="mt-1 break-words">{who} asked on {formatLockTime(entry.set_at)}: {entry.reason}. Time tracking may already have reopened the lock, so these hours stay out of pay runs until Cornerstone checks it with time tracking.</p>
      </div>
    );
  }
  if (entry.state === 'refused') {
    return (
      <div role="status" className="rounded-lg border border-warning-200 bg-warning-50 px-3 py-2 text-sm text-warning-950">
        <p className="font-semibold">AIRE didn&apos;t reopen the lock{refusedMessage ? `: ${refusedMessage}` : '.'}</p>
        <p className="mt-1 break-words">{who} asked on {formatLockTime(entry.set_at)}: {entry.reason}. The hours locked at {formatLockTime(entry.previous_cutoff_at)} still stand.</p>
      </div>
    );
  }
  return (
    <div role="status" className="rounded-lg border border-primary-200 bg-white px-3 py-2 text-sm text-neutral-800">
      <p className="break-words"><span className="font-semibold">Reopened by {who} on {formatLockTime(entry.set_at)}:</span> {entry.reason}</p>
      <p className="mt-1">
        New lock {formatLockTime(entry.cutoff_at)}
        {entry.state === 'pending' && <span className="text-neutral-600">. Waiting for AIRE to confirm. Until then, these hours can&apos;t go into a pay run.</span>}
      </p>
    </div>
  );
}

function ReopenDialog({ payPeriodId, reopen, lockedAt, now, currentTime, onClose, onDone }: {
  payPeriodId: number;
  reopen: AireLockReopenState;
  lockedAt: string;
  now: Date;
  currentTime: () => Date;
  onClose: () => void;
  onDone: () => Promise<void>;
}): ReactElement {
  const serverMin = toGuamInput(reopen.earliest_at);
  const leadMin = toGuamInput(earliestLockChange(now).toISOString());
  const min = leadMin > serverMin ? leadMin : serverMin;
  const max = toGuamInput(reopen.latest_at);
  const [cutoffInput, setCutoffInput] = useState('');
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [requestId] = useState(() => crypto.randomUUID());
  const left = reopen.max - reopen.used;

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (reason.trim().length < 10) { setError('Enter a reason of at least 10 characters.'); return; }
    const freshMin = toGuamInput(earliestLockChange(currentTime()).toISOString());
    const floor = freshMin > serverMin ? freshMin : serverMin;
    if (floor > max) { setError(`It's too close to payday to lock again. Use Pay late hours instead.`); return; }
    const chosen = fromGuamInput(cutoffInput);
    if (!chosen || cutoffInput < floor || cutoffInput > max) {
      setError(`Choose a time between ${formatLockTime(fromGuamInput(floor)!)} and ${formatLockTime(reopen.latest_at)}.`);
      return;
    }
    setBusy(true);
    setError(null);
    try {
      // The lock this dialog shows: if another admin's reopen replaced it, the server refuses instead of reopening the newer one.
      await payPeriodsApi.reopenAireLock(payPeriodId, {
        cutoff_at: chosen, reason: reason.trim(), request_id: requestId, expected_payroll_batch_id: reopen.payroll_batch_id,
      });
      await onDone();
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'The lock could not be reopened. Nothing changed.');
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(next) => { if (!next && !busy) onClose(); }} dismissOnEscape={!busy}>
      <DialogContent className="dialog-center-mobile max-h-[calc(100dvh-2rem)] overflow-y-auto">
        <form onSubmit={(event) => void submit(event)} noValidate>
          <DialogHeader>
            <DialogTitle>Reopen the lock?</DialogTitle>
            <DialogDescription>AIRE locked this period&apos;s hours at {formatLockTime(lockedAt)}. Reopening gives managers more time to approve shifts.</DialogDescription>
          </DialogHeader>
          <ul className="mt-3 list-disc space-y-1 rounded-lg bg-warning-50 py-2 pl-8 pr-3 text-sm text-warning-950">
            <li>The hours AIRE locked are set aside. They can&apos;t go into a pay run.</li>
            <li>At the new lock, AIRE sends this period&apos;s hours again, including shifts approved by then.</li>
            <li>You can reopen a period {reopen.max} times. {left === 1 ? 'This is the last one.' : `${left} left.`}</li>
          </ul>
          <label className="mt-4 block text-sm font-medium text-neutral-800">
            New lock time (Guam)
            <input type="datetime-local" value={cutoffInput} min={min} max={max} step={60} required
              onChange={(event) => setCutoffInput(event.target.value)} aria-describedby="aire-reopen-range"
              className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 py-2 text-base text-neutral-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200" />
            <span id="aire-reopen-range" className="mt-1 block text-xs font-normal text-neutral-500">
              Between {formatLockTime(fromGuamInput(min)!)} and {formatLockTime(reopen.latest_at)} (two days before payday).
            </span>
          </label>
          <label className="mt-4 block text-sm font-medium text-neutral-800">
            Reason (required)
            <Textarea className="mt-1" value={reason} onChange={(event) => setReason(event.target.value)} minLength={10} maxLength={500} rows={3} required
              placeholder="For example: managers still have shifts to approve" />
          </label>
          {error && <p role="alert" className="mt-3 rounded-lg border border-danger-200 bg-danger-50 px-3 py-2 text-sm text-danger-800">{error}</p>}
          <DialogFooter className="mt-5">
            <Button type="button" variant="outline" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" loading={busy} loadingLabel="Reopening…">Reopen lock</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
