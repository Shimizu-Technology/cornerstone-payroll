import { useCallback, useEffect, useState } from 'react';
import { useRefreshMark } from '@/hooks/useRefreshMark';
import { taxPracticeApi, type TaxReturnDetail, type TaxReturnPayments as Payments } from '@/services/tax-practice';

/**
 * The return's payments, read again whenever the money on the return changes (a payment, a fee, an invoice), also when
 * one payment took the place of another of the same amount, and not for a save that has nothing to do with it. Nothing is read until `wanted`.
 */
export interface ReturnPaymentsState {
  data?: Payments;
  failed: boolean;
  retry: () => void;
  replace: (next: Payments) => void;
}

export function useReturnPayments(taxReturn: TaxReturnDetail, wanted = true): ReturnPaymentsState {
  const { id } = taxReturn;
  const money = JSON.stringify([
    taxReturn.amount_paid_cents, taxReturn.final_fee_cents, taxReturn.balance_due_cents, taxReturn.payment_status, taxReturn.payment_notes,
    taxReturn.linked_invoice_id, taxReturn.bill, taxReturn.events?.filter((event) => event.event_type === 'payment_updated').at(-1)?.id,
  ]);
  const [data, replace] = useState<Payments>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const byItself = useRefreshMark(data !== undefined, attempt);
  useEffect(() => {
    if (!wanted) return undefined;
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listPayments(id, controller.signal, byItself())
      .then((next) => { if (!controller.signal.aborted) replace(next); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [id, money, attempt, wanted, byItself]);
  const retry = useCallback(() => setAttempt((value) => value + 1), []);
  return { data, failed, retry, replace };
}
