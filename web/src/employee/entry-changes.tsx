// AP-6: on the clock page's recent shifts, a worker can withdraw their own
// pending logged entry or ask a reviewer to change a pending shift. Withdrawn
// entries stay listed, read-only, so nothing they recorded disappears.
import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { PencilLine, Undo2 } from 'lucide-react';
import { workDurationParts } from '@/lib/work-duration';
import { EmployeeApiError } from './api';
import { useReadySession } from './contexts';
import { changeRequestChip, guamIso, guamParts, unpaidBreakWholeMinutes, type EntryChangeRequest, type ShiftEntryChanges, type WithdrawnEntry } from './entry-changes-contracts';
import { shortDate } from './format';
import { Chip, EmpButton, FormMessage } from './ui';

function newActionKey(prefix: string): string {
  const random = typeof crypto !== 'undefined' && 'randomUUID' in crypto
    ? crypto.randomUUID()
    : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
  return `${prefix}-${random}`;
}

function guamTime(iso: string): string {
  return new Date(iso).toLocaleTimeString('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });
}

function guamDateTime(iso: string): string {
  return new Date(iso).toLocaleString('en-US', {
    timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  });
}

/** The server answered and refused, so nothing was saved under that key: the next try needs a new one. */
function refusedByServer(error: unknown): boolean {
  return error instanceof EmployeeApiError && error.status !== null && error.status >= 400 && error.status < 500;
}

function errorText(error: unknown, fallback: string): string {
  if (error instanceof EmployeeApiError) {
    const message = error.details?.error;
    if (typeof message === 'string' && message.trim() !== '') return message;
    if (error.kind === 'offline' || error.kind === 'network') return "You're offline. Nothing was sent. Try again when you're connected.";
  }
  return fallback;
}

function ChangeRequestSummary({ request }: { request: EntryChangeRequest }): ReactElement {
  const chip = changeRequestChip(request);
  return (
    // tabIndex -1: the clock screen moves focus here after a request is sent.
    <div tabIndex={-1} className="mt-2.5 rounded-lg border border-neutral-200 bg-neutral-50 p-2.5 text-xs text-neutral-700" data-testid="entry-change-status">
      <div className="flex flex-wrap items-center gap-1.5">
        <Chip tone={chip.tone}>{chip.label}</Chip>
        {request.requestedClockedInAt && request.requestedClockedOutAt && (
          <span>
            Asked for {guamTime(request.requestedClockedInAt)} – {guamTime(request.requestedClockedOutAt)}
            {request.requestedUnpaidBreakSeconds != null ? `, ${unpaidBreakWholeMinutes(request.requestedUnpaidBreakSeconds)} min unpaid break` : ''}
          </span>
        )}
      </div>
      <p className="mt-1">Your reason: {request.reason}</p>
      {request.decisionReason && <p className="mt-1">Reviewer note: {request.decisionReason}</p>}
    </div>
  );
}

function WithdrawForm({ shiftId, onDone, onCancel }: { shiftId: string; onDone: () => void; onCancel: () => void }): ReactElement {
  const { api, state: session } = useReadySession();
  const [reason, setReason] = useState('');
  const [actionKey, setActionKey] = useState(() => newActionKey('withdraw'));
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const reasonRef = useRef<HTMLInputElement>(null);
  useEffect(() => { reasonRef.current?.focus(); }, []);

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (submitting) return;
    if (reason.trim() === '') {
      setError('Say why you are withdrawing this entry.');
      return;
    }
    setSubmitting(true);
    setError(null);
    try {
      await api.withdrawEntry(session.link.id, actionKey, { shiftId, reason: reason.trim() });
      setActionKey(newActionKey('withdraw'));
      onDone();
    } catch (caught) {
      if (refusedByServer(caught)) setActionKey(newActionKey('withdraw'));
      setError(errorText(caught, "We couldn't withdraw this entry. Nothing changed."));
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <form onSubmit={submit} className="mt-3 space-y-2.5 rounded-lg border border-neutral-200 bg-neutral-50 p-3" aria-label="Withdraw this entry">
      <p className="text-sm font-semibold text-neutral-900">Withdraw this entry?</p>
      <p className="text-xs text-neutral-600">
        It stops counting toward your hours and leaves the review queue. It stays in your history marked Withdrawn.
      </p>
      <label className="block text-xs font-medium text-neutral-700">
        Reason
        <input
          ref={reasonRef}
          type="text"
          required
          maxLength={1000}
          className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-base"
          placeholder="Logged the wrong day"
          value={reason}
          onChange={(event) => { setReason(event.target.value); setActionKey(newActionKey('withdraw')); }}
        />
      </label>
      {error && <FormMessage tone="bad">{error}</FormMessage>}
      <div className="flex flex-wrap gap-2">
        <EmpButton type="submit" variant="danger" disabled={submitting}>
          <Undo2 aria-hidden="true" className="size-4" />
          {submitting ? 'Withdrawing…' : 'Withdraw entry'}
        </EmpButton>
        <EmpButton variant="quiet" onClick={onCancel} disabled={submitting}>Keep it</EmpButton>
      </div>
    </form>
  );
}

function ChangeRequestForm({ info, onDone, onCancel }: { info: ShiftEntryChanges; onDone: () => void; onCancel: () => void }): ReactElement {
  const { api, state: session } = useReadySession();
  const start = guamParts(info.effective.clockedInAt);
  const end = guamParts(info.effective.clockedOutAt);
  const [startDate, setStartDate] = useState(start.date);
  const [startTime, setStartTime] = useState(start.time);
  const [endDate, setEndDate] = useState(end.date);
  const [endTime, setEndTime] = useState(end.time);
  // The break starts as the history shows it. Left as it is, the request
  // sends no break, so the shift keeps its exact break seconds.
  const initialBreakMinutes = String(unpaidBreakWholeMinutes(info.effective.unpaidBreakSeconds));
  const [breakMinutes, setBreakMinutes] = useState(initialBreakMinutes);
  const [reason, setReason] = useState('');
  const [actionKey, setActionKey] = useState(() => newActionKey('change'));
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const startDateRef = useRef<HTMLInputElement>(null);
  useEffect(() => { startDateRef.current?.focus(); }, []);
  // A changed request is a new request, so it gets a new key.
  const edit = (set: (value: string) => void, value: string): void => {
    set(value);
    setActionKey(newActionKey('change'));
  };

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (submitting) return;
    const clockedInAt = guamIso(startDate, startTime);
    const clockedOutAt = guamIso(endDate, endTime);
    const breakUnchanged = breakMinutes.trim() === initialBreakMinutes;
    const minutes = breakMinutes.trim() === '' ? 0 : Number(breakMinutes);
    if (!clockedInAt || !clockedOutAt) {
      setError('Enter a start and end date and time.');
      return;
    }
    if (!Number.isInteger(minutes) || minutes < 0) {
      setError('Enter the unpaid break in whole minutes.');
      return;
    }
    if (reason.trim() === '') {
      setError('Say what should change and why.');
      return;
    }
    setSubmitting(true);
    setError(null);
    try {
      await api.requestShiftChange(session.link.id, actionKey, {
        shiftId: info.shiftId, clockedInAt, clockedOutAt, unpaidBreakMinutes: breakUnchanged ? null : minutes, reason: reason.trim(),
      });
      setActionKey(newActionKey('change'));
      onDone();
    } catch (caught) {
      if (refusedByServer(caught)) setActionKey(newActionKey('change'));
      setError(errorText(caught, "We couldn't send this request. Nothing changed."));
    } finally {
      setSubmitting(false);
    }
  };

  const inputClass = 'mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-base';
  return (
    <form onSubmit={submit} className="mt-3 space-y-2.5 rounded-lg border border-neutral-200 bg-neutral-50 p-3" aria-label="Request a change">
      <p className="text-sm font-semibold text-neutral-900">Request a change</p>
      <p className="text-xs text-neutral-600">
        Your shift stays as it is until a reviewer approves the change. Times are Guam time (ChST).
      </p>
      <div className="grid grid-cols-2 gap-2">
        <label className="block text-xs font-medium text-neutral-700">
          Start date
          <input ref={startDateRef} type="date" required className={inputClass} value={startDate} onChange={(event) => edit(setStartDate, event.target.value)} />
        </label>
        <label className="block text-xs font-medium text-neutral-700">
          Start time
          <input type="time" required className={inputClass} value={startTime} onChange={(event) => edit(setStartTime, event.target.value)} />
        </label>
        <label className="block text-xs font-medium text-neutral-700">
          End date
          <input type="date" required className={inputClass} value={endDate} onChange={(event) => edit(setEndDate, event.target.value)} />
        </label>
        <label className="block text-xs font-medium text-neutral-700">
          End time
          <input type="time" required className={inputClass} value={endTime} onChange={(event) => edit(setEndTime, event.target.value)} />
        </label>
      </div>
      <label className="block text-xs font-medium text-neutral-700">
        Unpaid break (minutes)
        <input
          type="number"
          inputMode="numeric"
          min={0}
          step={1}
          className={inputClass}
          value={breakMinutes}
          onChange={(event) => edit(setBreakMinutes, event.target.value)}
        />
      </label>
      <label className="block text-xs font-medium text-neutral-700">
        Reason
        <input
          type="text"
          required
          maxLength={1000}
          className={inputClass}
          placeholder="Forgot to clock out at 5:00"
          value={reason}
          onChange={(event) => edit(setReason, event.target.value)}
        />
      </label>
      {error && <FormMessage tone="bad">{error}</FormMessage>}
      <div className="flex flex-wrap gap-2">
        <EmpButton type="submit" disabled={submitting}>
          <PencilLine aria-hidden="true" className="size-4" />
          {submitting ? 'Sending…' : 'Send for approval'}
        </EmpButton>
        <EmpButton variant="quiet" onClick={onCancel} disabled={submitting}>Cancel</EmpButton>
      </div>
    </form>
  );
}

/** Withdraw / Request change controls and the latest change request, for one recent shift. */
export function ShiftEntryChangeControls({
  info,
  canEdit,
  onChanged,
}: {
  info: ShiftEntryChanges | undefined;
  canEdit: boolean;
  /** Called after a withdrawal or change request saves; the screen refreshes in place and moves focus to the result. */
  onChanged: (kind: 'withdraw' | 'change') => void;
}): ReactElement | null {
  const [open, setOpen] = useState<'withdraw' | 'change' | null>(null);
  // Cancel hands focus back to the button that opened the form.
  const returnFocusTo = useRef<'withdraw' | 'change' | null>(null);
  const changeButtonRef = useRef<HTMLButtonElement>(null);
  const withdrawButtonRef = useRef<HTMLButtonElement>(null);
  const close = useCallback(() => {
    returnFocusTo.current = open;
    setOpen(null);
  }, [open]);
  const done = useCallback(() => {
    const kind = open;
    setOpen(null);
    if (kind) onChanged(kind);
  }, [onChanged, open]);
  useEffect(() => {
    if (open !== null || returnFocusTo.current === null) return;
    (returnFocusTo.current === 'change' ? changeButtonRef : withdrawButtonRef).current?.focus();
    returnFocusTo.current = null;
  }, [open]);
  if (!info) return null;

  // Once a change is approved, asking again is the exception, so it steps back to a text button.
  const changeApproved = info.changeRequest?.status === 'approved';
  const showButtons = canEdit && open === null && (info.canWithdraw || info.canRequestChange);
  return (
    <div data-testid={`entry-changes-${info.shiftId}`}>
      {info.changeRequest && <ChangeRequestSummary request={info.changeRequest} />}
      {!info.canRequestChange && info.changeBlockedReason && open === null && (
        <p className="mt-2 text-xs text-neutral-700" data-testid={`entry-change-blocked-${info.shiftId}`}>{info.changeBlockedReason}</p>
      )}
      {showButtons && (
        <div className="mt-2.5 flex flex-wrap gap-2">
          {info.canRequestChange && (
            changeApproved ? (
              <button
                ref={changeButtonRef}
                type="button"
                className="inline-flex min-h-[44px] items-center text-xs font-medium text-neutral-600 underline hover:text-neutral-950"
                onClick={() => setOpen('change')}
              >
                Need another change?
              </button>
            ) : (
              <EmpButton ref={changeButtonRef} variant="secondary" onClick={() => setOpen('change')}>
                <PencilLine aria-hidden="true" className="size-4" />
                Request change
              </EmpButton>
            )
          )}
          {info.canWithdraw && (
            <EmpButton ref={withdrawButtonRef} variant="quiet" onClick={() => setOpen('withdraw')}>
              <Undo2 aria-hidden="true" className="size-4" />
              Withdraw
            </EmpButton>
          )}
        </div>
      )}
      {canEdit && open === 'withdraw' && <WithdrawForm shiftId={info.shiftId} onDone={done} onCancel={close} />}
      {canEdit && open === 'change' && <ChangeRequestForm info={info} onDone={done} onCancel={close} />}
    </div>
  );
}

function withdrawnDuration(entry: WithdrawnEntry): string | null {
  if (entry.workedSeconds == null) return null;
  const { hours, minutes } = workDurationParts(entry.workedSeconds);
  return hours > 0 ? `${hours}h ${minutes}m` : `${minutes}m`;
}

/** Entries the worker withdrew: read-only, so their record stays visible. */
export function WithdrawnEntriesList({ entries }: { entries: WithdrawnEntry[] }): ReactElement | null {
  if (entries.length === 0) return null;
  return (
    <div className="mt-4">
      <h3 className="text-sm font-semibold text-neutral-900">Withdrawn entries</h3>
      <ul className="mt-2 space-y-2" aria-label="Withdrawn entries">
        {entries.map((entry) => {
          const duration = withdrawnDuration(entry);
          return (
            // tabIndex -1: the clock screen moves focus here after a withdrawal.
            <li key={entry.shiftId} tabIndex={-1} data-withdrawn-shift={entry.shiftId} className="rounded-xl border border-dashed border-neutral-300 bg-neutral-50 p-3 text-sm text-neutral-700">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span className="font-semibold text-neutral-800">{shortDate(entry.clockInWorkDate)}</span>
                <Chip tone="neutral">Withdrawn</Chip>
              </div>
              <p className="mt-1 text-neutral-500 line-through decoration-neutral-400">
                {guamTime(entry.clockedInAt)} – {guamTime(entry.clockedOutAt)}{duration ? ` · ${duration}` : ''}
              </p>
              <p className="mt-1 text-xs">
                Withdrawn {guamDateTime(entry.withdrawnAt)}{entry.reason ? ` · ${entry.reason}` : ''}. It no longer counts toward your hours.
              </p>
            </li>
          );
        })}
      </ul>
    </div>
  );
}
