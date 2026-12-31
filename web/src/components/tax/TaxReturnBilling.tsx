import type { ReactElement } from 'react';
import type { TaxReturnDetail } from '@/services/tax-practice';
import { TaxBillSharing } from './TaxBillSharing';
import { TaxInvoiceLinkPanel } from './TaxInvoiceLinkPanel';
import { TaxReturnFees } from './TaxReturnFees';
import { TaxReturnPayments } from './TaxReturnPayments';
import { useReturnPayments } from '@/hooks/useReturnPayments';

/** Everything about money on one return, in the order it happens: the fee, what's paid, what the client sees, and an invoice if there is one. */
export function TaxReturnBilling({ taxReturn, onSaved, onReload }: {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
  onReload: () => void;
}): ReactElement {
  const payments = useReturnPayments(taxReturn);
  return (
    <div className="space-y-5">
      <TaxReturnFees taxReturn={taxReturn} onSaved={onSaved} />
      <TaxReturnPayments returnId={taxReturn.id} state={payments} onReturnChanged={onReload} />
      <TaxBillSharing taxReturn={taxReturn} paymentInstructionsSet={payments.data?.payment_instructions_set} onSaved={onSaved} />
      <TaxInvoiceLinkPanel taxReturn={taxReturn} onReturnChanged={onReload} />
    </div>
  );
}
