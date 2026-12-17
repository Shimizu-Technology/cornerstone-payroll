import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useRunWithFeedback } from '@/components/ui/run-with-feedback';
import { useId, useState } from 'react';
import { checksApi, type CheckDeliveryMethod } from '@/services/api';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { checkDeliveryErrorCode, isStaleCheckListCode, issueYearMismatch, reviewChangedNotice, type ReviewChangedNotice } from './checkDelivery';
import { ReviewedChecks } from './ReviewedChecks';
import { useCheckIssueReview } from './useCheckIssueReview';

/** A check to record; the dialog loads what it shows and records from the server's review. */
export interface IssuableCheck {
  id: number;
  check_number: string | null;
  employee_name: string;
  net_pay: number | string;
}

interface RecordChecksIssuedDialogProps {
  payPeriodId: number;
  checks: IssuableCheck[];
  /** The checks' date (the pay date); an issue date in another year needs a confirmation. */
  payDate?: string | null;
  readOnly?: boolean;
  /** Shown under the list, for checks this dialog leaves out (for example non-employee checks). */
  footnote?: string | null;
  onClose: () => void;
  onComplete: () => Promise<void> | void;
  /** Reloads the list after the server reports a check changed since it was reviewed. */
  onStale?: (message: string) => Promise<void> | void;
}

/**
 * One handoff for several paychecks. The dialog loads each check as it will be
 * recorded (number, amount, legal payee, mailing address) and sends back the
 * fingerprint of what it showed. The server records each check exactly as the
 * single-check dialog does, and records none when any one changed or is refused.
 */
export function RecordChecksIssuedDialog({ payPeriodId, checks, payDate, readOnly = false, footnote, onClose, onComplete, onStale }: RecordChecksIssuedDialogProps) {
  const [deliveredOn, setDeliveredOn] = useState(guamBusinessDate());
  const [deliveryMethod, setDeliveryMethod] = useState<CheckDeliveryMethod>('hand_delivery');
  const [evidenceReference, setEvidenceReference] = useState('');
  const [note, setNote] = useState('');
  const [attested, setAttested] = useState(false);
  const [detailsChanged, setDetailsChanged] = useState(false);
  const confirmAgainId = useId();
  const [yearConfirmed, setYearConfirmed] = useState(false);
  const [serverYearMessage, setServerYearMessage] = useState<string | null>(null);
  const [changedNotice, setChangedNotice] = useState<ReviewChangedNotice | null>(null);
  const [saving, setSaving] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const run = useRunWithFeedback();
  const review = useCheckIssueReview(payPeriodId, checks.map((check) => check.id));
  const rows = review.rows;
  const count = rows?.length ?? checks.length;
  const plural = count === 1 ? '' : 's';
  const yearMessage = issueYearMismatch(payDate ?? rows?.[0]?.check_date, deliveredOn) ?? serverYearMessage;
  // The confirmations are about these exact checks; a reloaded or changed
  // review needs them again. The typed reference and note stay. Reset while
  // rendering, not in an effect: a late effect could clear a box ticked after the review showed.
  const reviewedSet = (rows ?? []).map((row) => row.fingerprint).join('|');
  const [confirmedSet, setConfirmedSet] = useState(reviewedSet);
  if (confirmedSet !== reviewedSet) {
    setConfirmedSet(reviewedSet);
    setAttested(false);
    setYearConfirmed(false);
    setDetailsChanged(false);
  }

  // The confirmation is about the date and method on screen; changing either one needs it again.
  const askAgain = (): void => {
    if (!attested) return;
    setAttested(false);
    setDetailsChanged(true);
  };

  const submit = async (): Promise<void> => {
    if (readOnly || !rows || rows.length === 0) return;
    setSaving(true);
    setError(null);
    setChangedNotice(null);
    const outcome = await run(() => checksApi.markAllDelivered(payPeriodId, {
      checks: rows.map((row) => ({ payroll_item_id: row.payroll_item_id, check_number: row.check_number, net_pay: row.net_pay, fingerprint: row.fingerprint })),
      delivered_on: deliveredOn,
      delivery_method: deliveryMethod,
      attestation: attested,
      year_change_confirmed: Boolean(yearMessage) && yearConfirmed,
      evidence_reference: evidenceReference.trim() || undefined,
      note: note.trim() || undefined,
    }), {
      success: (result) => {
        const { recorded_count: recorded, already_delivered_count: already } = result.meta;
        const recordedText = `${recorded} check${recorded === 1 ? '' : 's'} recorded as issued.`;
        return already > 0 ? `${recordedText} ${already} ${already === 1 ? 'was' : 'were'} already recorded.` : recordedText;
      },
      error: 'Could not record these checks as issued. Nothing was recorded.',
      silent: () => true,
      refresh: () => onComplete(),
    });
    if (!outcome.ok) {
      const code = checkDeliveryErrorCode(outcome.error);
      if (code === 'issue_year_confirmation_required') {
        setServerYearMessage(outcome.message);
      } else {
        // What was reviewed is out of date: nothing was recorded. Load it
        // again and say above the list which checks changed and how, so the
        // person reviews what's there now.
        if (isStaleCheckListCode(code)) {
          setAttested(false);
          setYearConfirmed(false);
          setDetailsChanged(false);
          const now = await review.reload();
          setChangedNotice(reviewChangedNotice(outcome.message, rows, now));
          await Promise.resolve(onStale?.(outcome.message)).catch(() => undefined);
        } else {
          setError(outcome.message);
        }
      }
    }
    setSaving(false);
  };

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Record {count} check{plural} as issued</DialogTitle>
          <DialogDescription>
            Do this after the printed checks are handed to the business or the employees. The date and method below apply to every check in the list.
          </DialogDescription>
        </DialogHeader>
        <ReviewedChecks rows={rows} loading={review.loading} error={review.error} onRetry={() => void review.reload()} changedNotice={changedNotice} />
        {footnote && <p className="text-xs leading-5 text-neutral-600">{footnote}</p>}
        <div className="grid gap-4 sm:grid-cols-2">
          <Input label="Issue date" type="date" disabled={saving} value={deliveredOn} onChange={(event) => { setDeliveredOn(event.target.value); setServerYearMessage(null); setYearConfirmed(false); askAgain(); }} />
          <Select label="How they were issued" disabled={saving} value={deliveryMethod} onChange={(event) => { setDeliveryMethod(event.target.value as CheckDeliveryMethod); askAgain(); }}>
            <option value="hand_delivery">Hand delivery</option>
            <option value="mail">Mailed</option>
            <option value="courier">Courier / delivery service</option>
            <option value="other">Other documented method</option>
          </Select>
          <Input className="sm:col-span-2" label="Reference (optional)" helperText="Mail receipt, courier reference, or internal handoff reference." disabled={saving} value={evidenceReference} onChange={(event) => setEvidenceReference(event.target.value)} />
          <Input className="sm:col-span-2" label="Note (optional)" disabled={saving} value={note} onChange={(event) => setNote(event.target.value)} />
        </div>
        <label className="flex min-h-11 items-start gap-3 rounded-xl border border-primary-200 bg-primary-50 p-4 text-sm leading-5 text-primary-900">
          <input className="mt-0.5 h-5 w-5 shrink-0" type="checkbox" checked={attested} disabled={saving || !rows} aria-describedby={detailsChanged ? confirmAgainId : undefined} onChange={(event) => { setAttested(event.target.checked); setDetailsChanged(false); }} />
          <span>I confirm {count === 1 ? 'this check was' : `these ${count} checks were`} released using the method and date above. Any linked time tracking hours will be marked as paid.</span>
        </label>
        <p id={confirmAgainId} role="status" className="text-sm font-medium text-amber-800">{detailsChanged && 'You changed the date or method. Confirm again.'}</p>
        {yearMessage && (
          <label className="flex min-h-11 items-start gap-3 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm leading-5 text-amber-950">
            <input className="mt-0.5 h-5 w-5 shrink-0" type="checkbox" checked={yearConfirmed} disabled={saving} onChange={(event) => setYearConfirmed(event.target.checked)} aria-label="Confirm the issue year" />
            <span>{yearMessage}</span>
          </label>
        )}
        {readOnly && <p role="status" className="text-sm text-amber-800">Changes are unavailable with your current workspace access. Cancel is available.</p>}
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        <DialogFooter className="gap-2 sm:gap-0">
          <Button className="max-sm:min-h-[44px]" variant="outline" onClick={onClose} disabled={saving}>Cancel</Button>
          <Button className="max-sm:min-h-[44px]" onClick={() => void submit()} loading={saving} loadingLabel="Recording…" disabled={readOnly || saving || !rows || rows.length === 0 || !deliveredOn || !attested || (Boolean(yearMessage) && !yearConfirmed)}>
            Record {count} as issued
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
