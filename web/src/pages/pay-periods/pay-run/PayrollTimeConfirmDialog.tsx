import { useCallback, useEffect, useId, useMemo, useRef, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { apiErrorCode } from '@/lib/api-error-code';
import { CONFIRM_TITLE, DECISION_LABELS, OWED_NEXT_STEP, type PayrollTimeDecision } from '@/lib/payrollSourceHold';
import { useStepUpPost } from '@/lib/useStepUpPost';
import { formatDate } from '@/lib/utils';
import { payPeriodsApi } from '@/services/api';
import type { PayrollSourceFreshness, PayrollTimeConfirmationWorker } from '@/types';

type Props = {
  open: boolean;
  payPeriodId: number;
  freshness: PayrollSourceFreshness;
  onOpenChange: (open: boolean) => void;
  onConfirmed: (next: PayrollSourceFreshness, owed: boolean) => void;
  // Load this payroll's hours again, in place. Resolves true once the newest
  // answer is on screen, and false if it didn't load.
  onReload: () => Promise<boolean>;
  // There is nothing left to confirm here: close, and show the payroll as it is now.
  onLeave: () => void;
};

const REASON_MIN = 10;
const REASON_MAX = 1000;
// A refusal the person can't fix in this form: one sentence, and the one button
// that does what comes next. "reload" shows the new hours here; "leave" closes
// the window on a payroll with nothing left to confirm.
type Refusal = { message: string; next: 'reload' | 'leave' };
const CHANGED: Refusal = { message: 'Time or a paycheck changed while you were reviewing, so nothing was saved.', next: 'reload' };
const NOT_CONFIRMABLE: Refusal = { message: "This payroll's time can't be confirmed any more, so nothing was saved.", next: 'leave' };
const REFUSALS: Readonly<Record<string, Refusal>> = {
  payroll_source_changed_again: CHANGED,
  idempotency_key_reused: CHANGED,
  decisions_mismatch: { message: 'The list of workers changed while you were reviewing, so nothing was saved.', next: 'reload' },
  payroll_time_already_confirmed: { message: "Someone already confirmed the time for this payroll, so your answers weren't saved.", next: 'leave' },
  payroll_voided: { message: 'This payroll was voided, so there is no time to confirm. Nothing was saved.', next: 'leave' },
  confirmation_not_allowed: NOT_CONFIRMABLE,
  nothing_to_confirm: NOT_CONFIRMABLE,
  payroll_source_missing_seal: NOT_CONFIRMABLE,
};
const UNAVAILABLE: Refusal = { message: "Confirming time isn't available for this payroll right now. Nothing was saved.", next: 'leave' };
const NEXT_LABEL = { reload: 'Show the new hours', leave: 'Show this payroll' } as const;
const RELOAD_FAILED = "The new hours didn't load. Check your connection and try again.";
export const TIME_CHANGED_NOTICE = 'Time changed. Review the updated hours and answer again.';

function newKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return `confirm-time-${crypto.randomUUID()}`;
  return `confirm-time-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

// "needs_review" → "Needs review"
function statusWords(status: string): string {
  const words = status.replace(/_/g, ' ').trim();
  return words ? words[0].toUpperCase() + words.slice(1) : 'Unknown';
}

function reviewStatus(worker: PayrollTimeConfirmationWorker): string {
  const entries = Object.entries(worker.shift_statuses ?? {});
  if (entries.length === 0) return 'No shifts';
  return entries.map(([status, count]) => `${statusWords(status)}${count > 1 ? ` (${count})` : ''}`).join(', ');
}

function hoursWords(hours: string): string {
  const value = Number(hours);
  if (!Number.isFinite(value)) return hours;
  const shown = value.toLocaleString('en-US', { maximumFractionDigits: 2 });
  return `${shown} hour${value === 1 ? '' : 's'}`;
}

function datesWords(dates: string[]): string {
  if (dates.length === 0) return 'No dates';
  if (dates.length <= 3) return dates.map((date) => formatDate(date)).join(', ');
  return `${formatDate(dates[0])} to ${formatDate(dates[dates.length - 1])} (${dates.length} days)`;
}

export function PayrollTimeConfirmDialog({ open, payPeriodId, freshness, onOpenChange, onConfirmed, onReload, onLeave }: Props) {
  const post = useStepUpPost();
  const reasonId = useId();
  const reasonErrorId = `${reasonId}-error`;
  const workers = useMemo(() => freshness.confirmation_workers ?? [], [freshness.confirmation_workers]);
  const [decisions, setDecisions] = useState<Record<number, PayrollTimeDecision>>({});
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [refusal, setRefusal] = useState<Refusal | null>(null);
  const [notice, setNotice] = useState('');
  const [reloading, setReloading] = useState(false);
  const noticeRef = useRef<HTMLParagraphElement>(null);
  const nextRef = useRef<HTMLButtonElement>(null);
  const [fieldErrors, setFieldErrors] = useState<{ decisions?: string; reason?: string }>({});
  const submitting = useRef(false);
  const formRef = useRef<HTMLFormElement>(null);
  const digestRef = useRef(freshness.expected_source_digest);
  // One key per exact request, so a retry after a dropped connection replays
  // it, and a changed answer is a new request.
  const keyRef = useRef<{ signature: string; key: string } | null>(null);

  // Opening starts fresh.
  useEffect(() => {
    if (!open) return;
    setDecisions({});
    setReason('');
    setError('');
    setRefusal(null);
    setNotice('');
    setFieldErrors({});
    keyRef.current = null;
  }, [open]);

  // The answers were for the hours on screen before, so ask again. The reason stays.
  const askAgain = useCallback(() => {
    setDecisions({});
    setFieldErrors({});
    setError('');
    setRefusal(null);
    setNotice(TIME_CHANGED_NOTICE);
    keyRef.current = null;
  }, []);

  // The hours changed while the dialog is open.
  const digest = freshness.expected_source_digest;
  useEffect(() => {
    const previous = digestRef.current;
    digestRef.current = digest;
    if (!open || previous === undefined || previous === digest) return;
    askAgain();
  }, [open, digest, askAgain]);

  // The one button replaces Confirm, so the keyboard lands on it; once the new
  // hours are up, on the note above them.
  useEffect(() => { if (refusal) nextRef.current?.focus(); }, [refusal]);
  const focusNotice = useRef(false);
  useEffect(() => {
    if (!notice || !focusNotice.current) return;
    focusNotice.current = false;
    noticeRef.current?.focus();
  }, [notice]);

  async function doNext() {
    if (!refusal || reloading) return;
    if (refusal.next === 'leave') { onLeave(); return; }
    setReloading(true);
    focusNotice.current = true;
    if (await onReload()) askAgain();
    else {
      focusNotice.current = false;
      setRefusal({ message: RELOAD_FAILED, next: 'reload' });
    }
    setReloading(false);
  }

  const owed = workers.some((worker) => decisions[worker.employee_id] === 'still_owed');
  const close = (next: boolean) => {
    if (saving || reloading) return;
    // Closing on a refusal with nothing left to confirm still shows what is true now.
    if (!next && refusal?.next === 'leave') onLeave();
    else onOpenChange(next);
  };

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (submitting.current || refusal || !freshness.expected_source_digest) return;
    const errors: typeof fieldErrors = {};
    const undecided = workers.filter((worker) => !decisions[worker.employee_id]).length;
    if (undecided > 0) errors.decisions = undecided === 1 ? 'Choose an answer for 1 more worker.' : `Choose an answer for ${undecided} more workers.`;
    const text = reason.trim();
    if (text.length < REASON_MIN) errors.reason = `Explain your answer in at least ${REASON_MIN} characters.`;
    setFieldErrors(errors);
    if (errors.decisions || errors.reason) {
      // Take the person to the first thing to fix.
      const firstUndecided = workers.find((worker) => !decisions[worker.employee_id]);
      const target = errors.decisions && firstUndecided
        ? formRef.current?.querySelector<HTMLInputElement>(`input[name="${reasonId}-worker-${firstUndecided.employee_id}"]`)
        : formRef.current?.ownerDocument.getElementById(reasonId);
      target?.focus();
      return;
    }

    const body = {
      expected_source_digest: freshness.expected_source_digest,
      decisions: workers.map((worker) => ({ employee_id: worker.employee_id, decision: decisions[worker.employee_id] })),
      reason: text,
    };
    const signature = JSON.stringify(body);
    if (keyRef.current?.signature !== signature) keyRef.current = { signature, key: newKey() };

    submitting.current = true;
    setSaving(true);
    setError('');
    setNotice('');
    try {
      const response = await payPeriodsApi.confirmPayrollTime(payPeriodId, { ...body, idempotency_key: keyRef.current.key }, post);
      onConfirmed(response.source_freshness, owed);
    } catch (err) {
      const code = apiErrorCode(err);
      const refused = (err as { status?: unknown } | null)?.status === 404 ? UNAVAILABLE : code ? REFUSALS[code] : undefined;
      if (refused) setRefusal(refused);
      else if (code === 'invalid_idempotency_key') {
        keyRef.current = null;
        setError("Your answers couldn't be sent, so nothing was saved. Try again.");
      } else setError(err instanceof Error && err.message ? err.message : 'Could not confirm the time. Your answers are still here. Try again.');
    } finally {
      submitting.current = false;
      setSaving(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={close} dismissOnEscape={!saving && !reloading}>
      <DialogContent className="max-h-[calc(100dvh-2rem)] overflow-y-auto">
        <form ref={formRef} onSubmit={(event) => void submit(event)} noValidate className="min-w-0 space-y-4">
          <DialogHeader>
            <DialogTitle>{CONFIRM_TITLE}</DialogTitle>
            <DialogDescription>
              These workers have time clock hours on this payroll's dates that weren't part of it when it was committed.
              For each one, say whether this payroll already paid those hours. You can't undo this.
            </DialogDescription>
          </DialogHeader>

          {notice && <p role="status" ref={noticeRef} tabIndex={-1} className="rounded-lg border border-primary-200 bg-primary-50 p-3 text-sm text-primary-900 outline-none focus-visible:ring-2 focus-visible:ring-primary-500">{notice}</p>}

          <fieldset disabled={saving || refusal !== null} className="min-w-0 space-y-3" aria-describedby={fieldErrors.decisions ? `${reasonId}-decisions-error` : undefined}>
            <legend className="text-sm font-semibold text-neutral-950">Workers with time clock hours ({workers.length})</legend>
            <p className="text-sm text-neutral-700">
              Already paid means the hours were included when this payroll was entered, so nothing more is owed.
              Still owed means they weren't paid here, and you'll choose a later payroll that pays them.
            </p>
            <ul className="space-y-3">
              {workers.map((worker) => {
                const name = worker.employee_name ?? `Worker #${worker.employee_id}`;
                const group = `${reasonId}-worker-${worker.employee_id}`;
                return (
                  <li key={worker.employee_id} className="min-w-0 rounded-xl border border-neutral-200 p-3">
                    <p id={`${group}-name`} className="break-words font-semibold text-neutral-950">{name}</p>
                    <dl className="mt-1 grid gap-x-4 gap-y-1 text-sm text-neutral-700 sm:grid-cols-2">
                      <div className="min-w-0"><dt className="inline">Dates: </dt><dd className="inline break-words">{datesWords(worker.work_dates)}</dd></div>
                      <div className="min-w-0"><dt className="inline">Clocked: </dt><dd className="inline">{hoursWords(worker.clocked_hours)}</dd></div>
                      <div className="min-w-0"><dt className="inline">Review status: </dt><dd className="inline break-words">{reviewStatus(worker)}</dd></div>
                      <div className="min-w-0"><dt className="inline">This payroll paid: </dt><dd className="inline">{worker.on_this_payroll ? hoursWords(worker.paid_hours) : 'Not on this payroll'}</dd></div>
                    </dl>
                    <div role="radiogroup" aria-labelledby={`${group}-name`} className="mt-3 grid gap-2 sm:grid-cols-2">
                      {(Object.keys(DECISION_LABELS) as PayrollTimeDecision[]).map((decision) => {
                        const chosen = decisions[worker.employee_id] === decision;
                        return (
                          <label key={decision} className={`flex min-h-11 cursor-pointer items-center gap-3 rounded-lg border px-3 py-2 text-sm ${chosen ? 'border-primary-300 bg-primary-50/60' : 'border-neutral-200'}`}>
                            <input type="radio" name={group} value={decision} checked={chosen} className="h-5 w-5 shrink-0 text-primary-700"
                              onChange={() => { setDecisions((current) => ({ ...current, [worker.employee_id]: decision })); setFieldErrors((current) => ({ ...current, decisions: undefined })); }} />
                            <span className="font-medium text-neutral-950">{DECISION_LABELS[decision]}</span>
                          </label>
                        );
                      })}
                    </div>
                  </li>
                );
              })}
            </ul>
            {fieldErrors.decisions && <p role="alert" id={`${reasonId}-decisions-error`} className="text-sm text-danger-600">{fieldErrors.decisions}</p>}
          </fieldset>

          <div className="space-y-1.5">
            <Label htmlFor={reasonId}>Why you're sure</Label>
            <Textarea id={reasonId} value={reason} onChange={(event) => { setReason(event.target.value); setFieldErrors((current) => ({ ...current, reason: undefined })); }} maxLength={REASON_MAX} rows={3} required disabled={saving || refusal !== null}
              placeholder="For example: checked the paper timesheets entered for this payroll."
              aria-invalid={fieldErrors.reason ? 'true' : 'false'} aria-describedby={fieldErrors.reason ? reasonErrorId : `${reasonId}-hint`} />
            {fieldErrors.reason
              ? <p role="alert" id={reasonErrorId} className="text-sm text-danger-600">{fieldErrors.reason}</p>
              : <p id={`${reasonId}-hint`} className="text-sm text-neutral-600">{REASON_MIN} to {REASON_MAX.toLocaleString('en-US')} characters. It's saved with your name.</p>}
          </div>

          {owed && !refusal && <p role="status" className="rounded-lg border border-primary-200 bg-primary-50 p-3 text-sm text-primary-900">{OWED_NEXT_STEP}</p>}
          {(refusal || error) && <p role="alert" className="break-words rounded-lg border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800">{refusal?.message ?? error}</p>}

          <DialogFooter className="gap-2 sm:gap-0">
            {refusal?.next !== 'leave' && <Button type="button" variant="outline" className="min-h-11" onClick={() => close(false)} disabled={saving || reloading}>Cancel</Button>}
            {refusal
              ? <Button key="next" ref={nextRef} type="button" className="min-h-11" loading={reloading} loadingLabel="Loading the new hours" onClick={() => void doNext()}>{NEXT_LABEL[refusal.next]}</Button>
              : <Button key="confirm" type="submit" className="min-h-11" loading={saving} loadingLabel="Confirming time">Confirm time</Button>}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
