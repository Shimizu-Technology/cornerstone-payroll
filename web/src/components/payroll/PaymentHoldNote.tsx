import { InAppLink } from '@/components/checks/InAppLink';
import { useCanConfirmTime } from '@/lib/useCanConfirmTime';
import { ALREADY_SENT_PAYMENT, OPEN_PAY_RUN_ACTION, REVIEW_TIME_ACTION, paymentHoldPath, paymentHoldWords, type PaymentHoldCode } from '@/lib/payrollSourceHold';

interface PaymentHoldNoteProps {
  code: PaymentHoldCode;
  companyId: number;
  payPeriodId: number;
  /** The refusal was to record a payment as printed or paid, so say what to do if it already went out. */
  recording?: boolean;
  onFollow?: () => void;
}

/**
 * What is on hold, why and the next step, with a link to it. For a window or
 * refusal away from the pay run's own time check, and only while the hold
 * rule is on.
 */
export function PaymentHoldNote({ code, companyId, payPeriodId, recording = false, onFollow }: PaymentHoldNoteProps) {
  const canConfirmTime = useCanConfirmTime(companyId);
  return (
    <span className="block space-y-2">
      <span className="block break-words">{paymentHoldWords(code, canConfirmTime)}</span>
      {recording && <span className="block break-words">{ALREADY_SENT_PAYMENT}</span>}
      <InAppLink to={paymentHoldPath(companyId, payPeriodId)} onClick={onFollow}
        className="inline-flex min-h-11 items-center font-semibold underline underline-offset-2">
        {code === 'payroll_source_unconfirmed' && canConfirmTime ? REVIEW_TIME_ACTION : OPEN_PAY_RUN_ACTION}
      </InAppLink>
    </span>
  );
}
