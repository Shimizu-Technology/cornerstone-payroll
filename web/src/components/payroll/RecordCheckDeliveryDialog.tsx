import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useRunWithFeedback } from '@/components/ui/run-with-feedback';
import { useId, useRef, useState } from 'react';
import { checksApi } from '@/services/api';
import type { CheckItem } from '@/types';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { checkDeliveryErrorCode, isStaleCheckListCode, issueYearMismatch, reviewChangedNotice, type ReviewChangedNotice } from './checkDelivery';
import { ReviewedChecks } from './ReviewedChecks';
import { useCheckIssueReview } from './useCheckIssueReview';

interface RecordCheckDeliveryDialogProps {
  item: CheckItem;
  /** The check's date (the pay date); an issue date in another year needs a confirmation. */
  payDate?: string | null;
  readOnly?: boolean;
  onClose: () => void;
  onComplete: () => Promise<void>;
  /** The server said the check changed since it was reviewed; the list behind the dialog is out of date. */
  onStale?: (message: string) => Promise<void> | void;
}

export function RecordCheckDeliveryDialog({ item, payDate, readOnly = false, onClose, onComplete, onStale }: RecordCheckDeliveryDialogProps) {
  const [deliveredOn, setDeliveredOn] = useState(guamBusinessDate());
  const [deliveryMethod, setDeliveryMethod] = useState<'hand_delivery' | 'mail' | 'courier' | 'other'>('hand_delivery');
  const [evidenceReference, setEvidenceReference] = useState('');
  const [note, setNote] = useState('');
  const [attested, setAttested] = useState(false);
  const [detailsChanged, setDetailsChanged] = useState(false);
  const confirmAgainId = useId();
  const [yearConfirmed, setYearConfirmed] = useState(false);
  const [serverYearMessage, setServerYearMessage] = useState<string | null>(null);
  const [changedNotice, setChangedNotice] = useState<ReviewChangedNotice | null>(null);
  // The check as it will be recorded, and the fingerprint the server checks.
  const review = useCheckIssueReview(item.pay_period_id, [ item.id ]);
  const reviewed = review.rows?.[0] ?? null;
  // The check as last shown, for the title while a newer review loads.
  const lastReviewed = useRef(reviewed);
  if (reviewed) lastReviewed.current = reviewed;
  const shown = reviewed ?? lastReviewed.current;
  // The confirmations are about this exact check; a reloaded or changed review needs them again.
  // Reset while rendering, not in an effect: a late effect could clear a box ticked after the review showed.
  const reviewedFingerprint = reviewed?.fingerprint ?? null;
  const [confirmedFingerprint, setConfirmedFingerprint] = useState(reviewedFingerprint);
  if (confirmedFingerprint !== reviewedFingerprint) {
    setConfirmedFingerprint(reviewedFingerprint);
    setAttested(false);
    setYearConfirmed(false);
    setDetailsChanged(false);
  }
  const yearMessage = issueYearMismatch(payDate ?? reviewed?.check_date, deliveredOn) ?? serverYearMessage;
  const [saving, setSaving] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const run = useRunWithFeedback();

  // The confirmation is about the date and method on screen; changing either one needs it again.
  const askAgain = (): void => {
    if (!attested) return;
    setAttested(false);
    setDetailsChanged(true);
  };

  const submit = async (): Promise<void> => {
    if (readOnly || !reviewed) return;
    setSaving(true);
    setError(null);
    setChangedNotice(null);
    // The dialog keeps its own error line; a failed reload after saving is a warning.
    const outcome = await run(() => checksApi.markDelivered(item.id, {
      delivered_on: deliveredOn,
      delivery_method: deliveryMethod,
      attestation: attested,
      expected_check_number: reviewed.check_number,
      expected_net_pay: reviewed.net_pay,
      expected_fingerprint: reviewed.fingerprint,
      year_change_confirmed: Boolean(yearMessage) && yearConfirmed,
      evidence_reference: evidenceReference.trim() || undefined,
      note: note.trim() || undefined,
    }), { success: 'Check delivery recorded.', error: 'Could not record check delivery.', silent: () => true, refresh: () => onComplete() });
    if (!outcome.ok) {
      const code = checkDeliveryErrorCode(outcome.error);
      if (code === 'issue_year_confirmation_required') {
        setServerYearMessage(outcome.message);
      } else {
        // The check changed since it was shown: nothing was recorded. Show it
        // again, say what changed, and ask again.
        if (isStaleCheckListCode(code)) {
          setAttested(false);
          setYearConfirmed(false);
          setDetailsChanged(false);
          const now = await review.reload();
          setChangedNotice(reviewChangedNotice(outcome.message, [ reviewed ], now));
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
          <DialogTitle>Record check issued</DialogTitle>
          <DialogDescription>
            Check #{shown?.check_number ?? item.check_number} for {shown?.payee || item.employee_name}. Record when it was released to the business or employee. The business&apos;s later distribution does not change this issue date.
          </DialogDescription>
        </DialogHeader>
        <ReviewedChecks rows={review.rows} loading={review.loading} error={review.error} onRetry={() => void review.reload()} changedNotice={changedNotice} />
        <div className="grid gap-4 sm:grid-cols-2">
          <Input label="Issue date" type="date" disabled={saving} value={deliveredOn} onChange={(event) => { setDeliveredOn(event.target.value); setServerYearMessage(null); setYearConfirmed(false); askAgain(); }} />
          <Select label="How it was issued" disabled={saving} value={deliveryMethod} onChange={(event) => { setDeliveryMethod(event.target.value as typeof deliveryMethod); askAgain(); }}>
            <option value="hand_delivery">Hand delivery</option>
            <option value="mail">Mailed</option>
            <option value="courier">Courier / delivery service</option>
            <option value="other">Other documented method</option>
          </Select>
          <Input className="sm:col-span-2" label="Reference (optional)" helperText="Mail receipt, courier reference, or internal handoff reference." disabled={saving} value={evidenceReference} onChange={(event) => setEvidenceReference(event.target.value)} />
          <Input className="sm:col-span-2" label="Note (optional)" disabled={saving} value={note} onChange={(event) => setNote(event.target.value)} />
        </div>
        <label className="flex items-start gap-2 rounded-xl border border-primary-200 bg-primary-50 p-4 text-sm leading-5 text-primary-900">
          <input className="mt-1 h-4 w-4" type="checkbox" checked={attested} disabled={saving || !reviewed} aria-describedby={detailsChanged ? confirmAgainId : undefined} onChange={(event) => { setAttested(event.target.checked); setDetailsChanged(false); }} />
          <span>I confirm this check was released using the method and date above. Any linked time tracking hours will be marked as paid.</span>
        </label>
        <p id={confirmAgainId} role="status" className="text-sm font-medium text-amber-800">{detailsChanged && 'You changed the date or method. Confirm again.'}</p>
        {yearMessage && (
          <label className="flex items-start gap-2 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm leading-5 text-amber-950">
            <input className="mt-1 h-4 w-4" type="checkbox" checked={yearConfirmed} disabled={saving} onChange={(event) => setYearConfirmed(event.target.checked)} aria-label="Confirm the issue year" />
            <span>{yearMessage}</span>
          </label>
        )}
        {readOnly && <p role="status" className="text-sm text-amber-800">Changes are unavailable with your current workspace access. Your entered details remain here; Cancel is available.</p>}
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        <DialogFooter className="gap-2 sm:gap-0">
          <Button className="max-sm:min-h-[44px]" variant="outline" onClick={onClose} disabled={saving}>Cancel</Button>
          <Button className="max-sm:min-h-[44px]" onClick={() => void submit()} disabled={readOnly || saving || !reviewed || !deliveredOn || !attested || (Boolean(yearMessage) && !yearConfirmed)}>{saving ? 'Recording…' : 'Record Issued'}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
