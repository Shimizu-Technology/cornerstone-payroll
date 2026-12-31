import { useCallback, useEffect, useState } from 'react';
import { taxPracticeApi, type TaxReturnDetail, type TaxReturnPayments as Payments } from '@/services/tax-practice';

/** The return's payments, reloaded whenever the return changes (a save, a payment sync, a linked invoice). */
export interface ReturnPaymentsState {
  data?: Payments;
  failed: boolean;
  retry: () => void;
  replace: (next: Payments) => void;
}

export function useReturnPayments({ id, updated_at: updatedAt, amount_paid_cents: paidCents, linked_invoice_id: linkedInvoiceId }: TaxReturnDetail): ReturnPaymentsState {
  const [data, replace] = useState<Payments>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listPayments(id, controller.signal)
      .then((next) => { if (!controller.signal.aborted) replace(next); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [id, updatedAt, paidCents, linkedInvoiceId, attempt]);
  const retry = useCallback(() => setAttempt((value) => value + 1), []);
  return { data, failed, retry, replace };
}
