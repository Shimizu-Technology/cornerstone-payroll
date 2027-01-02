import { formatGuamDateTime } from '@/lib/utils';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
/**
 * CPR-66: ReprintCheckModal
 * Confirms reissue: voids the old physical check number, assigns a new one in-place.
 */
import { useMemo, useState } from 'react';
import type { RefObject } from 'react';
import type { BankStopPaymentAnswer, CheckItem } from '@/types';
import { checksApi } from '@/services/api';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { Label } from '@/components/ui/label';
import { lostCheckState } from '@/components/checks/lostCheck';
import type { PaymentHoldCode } from '@/lib/payrollSourceHold';
import { PaymentHoldNote } from './PaymentHoldNote';
import { StopPaymentQuestion } from '@/components/checks/StopPaymentQuestion';

interface ReprintCheckModalProps {
  item: CheckItem;
  readOnly?: boolean;
  purpose?: 'reissue' | 'lost';
  onClose: () => void;
  returnFocusRef?: RefObject<HTMLElement | null>;
  onComplete: () => Promise<void>;
  /** The payroll's hold, while the payment hold rule is on: no new check can be made until it is cleared. */
  hold?: { code: PaymentHoldCode; companyId: number; payPeriodId: number };
}

const reasonExamples = [
  'Damaged check stock',
  'Printer alignment issue',
  'Original check never received',
];

export function ReprintCheckModal({ item, readOnly = false, purpose = 'reissue', onClose, onComplete, returnFocusRef, hold }: ReprintCheckModalProps) {
  const lost = purpose === 'lost';
  const lostState = lostCheckState(item);
  const [reason, setReason] = useState('');
  const [bankAnswer, setBankAnswer] = useState<BankStopPaymentAnswer | ''>('');
  const [replacementCheckNumber, setReplacementCheckNumber] = useState('');
  const [loading, setLoading] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);

  const trimmedReason = reason.trim();
  const trimmedReplacementCheckNumber = replacementCheckNumber.trim();
  const replacementCheckNumberInvalid = trimmedReplacementCheckNumber.length > 0 && !/^\d+$/.test(trimmedReplacementCheckNumber);
  const canSubmit = Boolean(lost ? bankAnswer : trimmedReason) && !replacementCheckNumberInvalid && !loading && !hold;
  const previousReissue = useMemo(() => {
    const reissues = item.events?.filter((event) => event.event_type === 'reprinted') || [];
    return reissues[reissues.length - 1];
  }, [item.events]);

  const handleReissue = async () => {
    if (readOnly) return;
    if (lost && !bankAnswer) return;
    if (!lost && !trimmedReason) {
      setError('Enter a reason before reissuing this check.');
      return;
    }

    if (replacementCheckNumberInvalid) {
      setError('Replacement check number must be numeric.');
      return;
    }

    setLoading(true);
    setError(null);
    try {
      await checksApi.reprint(item.id, {
        expected_check_number: item.check_number,
        replacement_check_number: trimmedReplacementCheckNumber || undefined,
        ...(lost && bankAnswer ? { purpose: 'lost_check', bank_stop_payment: bankAnswer } : { reason: trimmedReason }),
      });
      await onComplete();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to reissue check');
      setLoading(false);
    }
  };

  return (
    <Dialog open returnFocusRef={returnFocusRef} onOpenChange={(open) => { if (!open && !loading) onClose(); }} dismissOnEscape={!loading}>
      <DialogContent className="flex max-h-[92dvh] flex-col overflow-hidden p-0! sm:mx-0!">
        <div className="min-h-0 space-y-4 overflow-y-auto overscroll-contain p-4 sm:p-6">
          <div>
            <DialogTitle className="leading-snug text-orange-800">{lost ? `Lost, stolen or damaged check #${item.check_number}` : `Reissue Check #${item.check_number}`}</DialogTitle>
            <p className="mt-1 text-sm text-gray-600">
              Employee: <span className="font-medium">{item.employee_name}</span> &mdash;{' '}
              Net pay:{' '}
              <span className="font-medium">
                {new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(item.net_pay)}
              </span>
            </p>
            {item.reprint_of_check_number && (
              <p className="mt-1 text-xs text-orange-700">
                Current check #{item.check_number} already replaced original check #{item.reprint_of_check_number}.
              </p>
            )}
          </div>

          {hold && (
            <div role="note" className="rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm leading-6 text-warning-900">
              <p className="font-semibold">This payroll is on hold. The new check can&apos;t be made until the hold is cleared.</p>
              <PaymentHoldNote {...hold} onFollow={onClose} />
            </div>
          )}

          {lost && (
            <div className="rounded-lg border border-blue-200 bg-blue-50 p-3 text-sm leading-6 text-blue-950">
              <p className="font-semibold">If check #{item.check_number} was lost or stolen, ask the bank to stop payment on it.</p>
              <p className="mt-1">Payroll can only update its own records. Ask the bank to confirm the status of the check.</p>
              {lostState.kind === 'replace' && !lostState.handedOver && <p className="mt-2">Payroll has a record of this check being saved for printing or printed. It may already be on paper.</p>}
            </div>
          )}

          {lost && item.check_number && (
            <StopPaymentQuestion checkNumber={item.check_number} value={bankAnswer} onChange={setBankAnswer} disabled={loading || readOnly} />
          )}

          <div className="rounded-lg border border-orange-200 bg-orange-50 p-3 text-sm text-orange-900">
            <strong>{lost ? 'What this does:' : 'Physical check replacement only:'}</strong>
            <ul className="mt-1 list-inside list-disc space-y-1">
              <li>Check #{item.check_number} is recorded as voided in the check audit trail.</li>
              <li>Enter the replacement check number below, or leave it blank to use the next available company check number.</li>
              <li>Payroll wages, taxes, deductions, and net pay stay exactly the same.</li>
              <li>The replacement check appears as unprinted and ready for check stock.</li>
            </ul>
          </div>

          {previousReissue && (
            <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-xs text-neutral-600">
              Last reissue event: check #{previousReissue.check_number} by {previousReissue.user_name || 'Unknown user'} on{' '}
              {formatGuamDateTime(previousReissue.created_at)}.
            </div>
          )}

          <div className="space-y-2">
            <Label htmlFor="replacement-check-number">Replacement check number</Label>
            <input
              id="replacement-check-number"
              type="text"
              inputMode="numeric"
              placeholder="Leave blank to use next available"
              value={replacementCheckNumber}
              onChange={(e) => setReplacementCheckNumber(e.target.value)}
              className={`w-full rounded-xl border px-3.5 py-2.5 text-sm shadow-sm focus-visible:outline-none focus-visible:ring-2 ${replacementCheckNumberInvalid ? 'border-red-400 focus-visible:ring-red-100' : 'border-neutral-300 focus-visible:border-primary-400 focus-visible:ring-primary-200'}`}
            />
            <p className="text-xs text-gray-500">
              Use this when you already know the physical check stock number being issued as the replacement.
            </p>
            {replacementCheckNumberInvalid && (
              <p className="text-xs text-red-600">Replacement check number must be numeric.</p>
            )}
          </div>

          {!lost && (
            <div className="space-y-2">
              <Label htmlFor="reissue-reason">Reason <span className="text-red-600">*</span></Label>
              <Textarea
                id="reissue-reason"
                placeholder="e.g., Damaged check stock"
                value={reason}
                onChange={(e) => setReason(e.target.value)}
                rows={3}
                className="text-sm"
              />
              <div className="flex flex-wrap gap-1.5">
                {reasonExamples.map((example) => (
                  <button
                    key={example}
                    type="button"
                    onClick={() => setReason(example)}
                    className="rounded-full border border-orange-200 bg-white px-2.5 py-1 text-xs font-medium text-orange-800 hover:bg-orange-50"
                  >
                    {example}
                  </button>
                ))}
              </div>
            </div>
          )}

          {readOnly && <p role="status" className="text-sm text-amber-800">Changes are unavailable with your current workspace access. Your entered details remain here; Cancel is available.</p>}
          {error && (
            <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
          )}
        </div>

        <div className="flex shrink-0 justify-end gap-2 border-t border-neutral-200 px-4 py-3 sm:px-6">
          <Button variant="outline" onClick={onClose} disabled={loading}>
            Cancel
          </Button>
          <Button
            onClick={handleReissue}
            disabled={readOnly || !canSubmit}
            className="bg-orange-600 text-white hover:bg-orange-700"
          >
            {loading ? 'Processing…' : lost ? 'Make the new check' : 'Reissue Check'}
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
}
