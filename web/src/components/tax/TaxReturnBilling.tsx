import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Plus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { useReturnPayments } from '@/hooks/useReturnPayments';
import { billOf, formatCents, hasBillToShow } from '@/lib/tax-practice';
import type { TaxReturnDetail } from '@/services/tax-practice';
import { FactRow, Fold, ReturnCard, WhenNear } from './ReturnCard';
import { ShareBillOffer, TaxBillSharing } from './TaxBillSharing';
import { TaxInvoiceLinkPanel } from './TaxInvoiceLinkPanel';
import { FeeDialog } from './TaxReturnFees';
import { TaxReturnPayments } from './TaxReturnPayments';

interface Props {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
  onReload: () => void;
  /** The page's next step and this card's button open the same form. */
  recording: boolean;
  onRecordingChange: (recording: boolean) => void;
  /** The address asked for this part (from Bills or Invoices), so the bill and the invoice are open. */
  billNow: boolean;
  /** A new value opens the invoice and goes to it. */
  invoiceAsked: number;
  onGoToInvoice: () => void;
  /** True when the page says it next to the next step, so the card doesn't say it too. */
  onRecorded: (message: string) => boolean;
}

/** Everything about money on one return: the fee, what's paid and owed, what the client sees, and an invoice if there is one. */
export function TaxReturnBilling({ taxReturn, onSaved, onReload, recording, onRecordingChange, billNow, invoiceAsked, onGoToInvoice, onRecorded }: Props): ReactElement {
  const { user } = useAuth();
  const [wanted, setWanted] = useState(false);
  const payments = useReturnPayments(taxReturn, wanted);
  const [editingFee, setEditingFee] = useState(false);
  const [saved, setSaved] = useState<{ share: boolean }>();
  const [billOpen, setBillOpen] = useState(billNow);
  const [invoiceOpen, setInvoiceOpen] = useState(billNow || Boolean(taxReturn.linked_invoice_id));
  const hasInvoices = user?.organization_modules?.includes('org.firm_ops') === true;
  const bill = billOf(taxReturn);
  const issued = bill.source === 'invoice';
  const waived = taxReturn.payment_status === 'waived' && !issued;
  const hasFee = bill.fee_cents > 0 || waived;
  const hasMoney = hasFee || bill.paid_cents > 0;
  const shown = taxReturn.bill_shared === true && taxReturn.portal_visible === true;
  const takesPayments = !taxReturn.linked_invoice_id && !waived;

  useEffect(() => { if (billNow) { setBillOpen(true); setInvoiceOpen(true); } }, [billNow]);
  useEffect(() => { if (taxReturn.linked_invoice_id) setInvoiceOpen(true); }, [taxReturn.linked_invoice_id]);

  // The invoice's heading is there once its part is open.
  const goneTo = useRef(invoiceAsked);
  useEffect(() => {
    if (goneTo.current === invoiceAsked) return;
    if (!invoiceOpen) {
      setInvoiceOpen(true);
      return;
    }
    goneTo.current = invoiceAsked;
    const heading = document.getElementById('tax-invoice-title');
    heading?.scrollIntoView?.({ block: 'center' });
    heading?.focus({ preventScroll: true });
  }, [invoiceAsked, invoiceOpen]);

  const badge = waived ? <Badge variant="success">Fee waived</Badge>
    : !hasFee ? <span className="text-sm text-neutral-600">No fee yet</span>
      : bill.balance_cents > 0 ? <Badge variant="warning">Owes {formatCents(bill.balance_cents)}</Badge>
        : <Badge variant="success">Paid</Badge>;

  return (
    <ReturnCard part="fees" title="Our fee" badge={badge}
      actions={<Button type="button" variant="outline" size="sm" onClick={() => { setSaved(undefined); setEditingFee(true); }}>{hasFee ? 'Change the fee' : 'Add the fee'}</Button>}
    >
      {hasMoney && (
        <dl aria-label="What is owed" className="mt-1">
          <FactRow label={issued ? 'Invoice total' : taxReturn.discount_amount_cents > 0 ? 'Fee after discount' : 'Fee'}>{formatCents(bill.fee_cents)}</FactRow>
          {!issued && taxReturn.discount_amount_cents > 0 && (
            <FactRow label="Discount">{formatCents(taxReturn.discount_amount_cents)}{taxReturn.discount_reason ? <span className="font-normal text-neutral-700">, {taxReturn.discount_reason}</span> : null}</FactRow>
          )}
          <FactRow label="Paid">{formatCents(bill.paid_cents)}</FactRow>
          <FactRow label="Still owed">{formatCents(bill.balance_cents)}</FactRow>
          {bill.credit_cents > 0 && <FactRow label="Credit">{formatCents(bill.credit_cents)}</FactRow>}
          {bill.overpaid_cents > 0 && <FactRow label="Overpaid by">{formatCents(bill.overpaid_cents)}</FactRow>}
          {taxReturn.payment_notes && <FactRow label="Payment notes"><span className="whitespace-pre-line font-normal">{taxReturn.payment_notes}</span></FactRow>}
        </dl>
      )}
      {takesPayments && hasFee && (
        <Button type="button" variant="outline" size="sm" className="mt-1" onClick={() => onRecordingChange(true)}><Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />Record a payment</Button>
      )}
      {saved && (
        <div className="mt-2 space-y-2" aria-live="polite">
          <p className="text-sm text-success-800">Fee saved.</p>
          {saved.share && <ShareBillOffer returnId={taxReturn.id} portalVisible={taxReturn.portal_visible === true} onShared={onSaved} />}
        </div>
      )}
      <div className="mt-2">
        <WhenNear now={recording} label="Show payments" onNear={() => setWanted(true)}>
          <TaxReturnPayments
            returnId={taxReturn.id} state={payments} onReturnChanged={onReload} recording={recording} onRecordingChange={onRecordingChange}
            balanceCents={bill.balance_cents}
            onRecorded={onRecorded} onGoToInvoice={onGoToInvoice}
          />
        </WhenNear>
      </div>
      {(hasBillToShow(taxReturn) || shown || bill.source === 'voided_invoice') && (
        <div className="border-t border-neutral-200 pt-1">
          <Fold label={shown ? 'Bill: the client can see it' : 'Bill: the client can’t see it'} open={billOpen} onOpenChange={setBillOpen}>
            <TaxBillSharing taxReturn={taxReturn} paymentInstructionsSet={payments.data?.payment_instructions_set} onSaved={onSaved} />
          </Fold>
        </div>
      )}
      {hasInvoices && (
        <div className="border-t border-neutral-200 pt-1">
          <Fold label={taxReturn.linked_invoice_id ? 'Invoice' : 'Make an invoice'} openLabel="Hide the invoice" open={invoiceOpen} onOpenChange={setInvoiceOpen}>
            <TaxInvoiceLinkPanel taxReturn={taxReturn} onReturnChanged={onReload} />
          </Fold>
        </div>
      )}
      {editingFee && (
        <FeeDialog
          taxReturn={taxReturn}
          onClose={() => setEditingFee(false)}
          onSaved={(next) => {
            setEditingFee(false);
            onSaved(next);
            // Offered after a save that leaves a fee the client can't see.
            setSaved({ share: !next.bill_shared && hasBillToShow(next) && next.payment_status !== 'waived' });
          }}
        />
      )}
    </ReturnCard>
  );
}
