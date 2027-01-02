import { InAppLink } from '@/components/checks/InAppLink';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { OPEN_PAY_RUN_ACTION, REVIEW_TIME_ACTION, paymentHoldPath, paymentHoldWords, type PaymentHoldCode } from '@/lib/payrollSourceHold';

interface PaymentHoldNoteProps {
  code: PaymentHoldCode;
  companyId: number;
  payPeriodId: number;
  onFollow?: () => void;
}

/**
 * What is on hold, why and the next step, with a link to it. For a window or
 * refusal away from the pay run's own time check, and only while the hold
 * rule is on.
 */
export function PaymentHoldNote({ code, companyId, payPeriodId, onFollow }: PaymentHoldNoteProps) {
  const canConfirmTime = useOptionalAuth()?.hasCapability('confirm_payroll_time_source') === true;
  return (
    <span className="block space-y-2">
      <span className="block break-words">{paymentHoldWords(code, canConfirmTime)}</span>
      <InAppLink to={paymentHoldPath(companyId, payPeriodId)} onClick={onFollow}
        className="inline-flex min-h-11 items-center font-semibold underline underline-offset-2">
        {code === 'payroll_source_unconfirmed' && canConfirmTime ? REVIEW_TIME_ACTION : OPEN_PAY_RUN_ACTION}
      </InAppLink>
    </span>
  );
}
