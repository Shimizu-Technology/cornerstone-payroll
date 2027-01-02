import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { FileText, Plus, Send } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { useReturnPayments } from '@/hooks/useReturnPayments';
import { billAction, billClientName, billOf, formatCents, taxClientPath } from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import type { TaxReturnDetail } from '@/services/tax-practice';
import { FactRow, Fold, ReturnCard, WhenSeen } from './ReturnCard';
import { TaxBillSharing } from './TaxBillSharing';
import { TaxInvoiceLinkPanel } from './TaxInvoiceLinkPanel';
import { FeeDialog } from './TaxReturnFees';
import { TaxReturnPayments, type ClosingWithPayment } from './TaxReturnPayments';

interface Props {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
  onReload: () => void;
  onSendBill: () => void;
  /** The page's next step and this card's button open the same form. */
  recording: boolean;
  onRecordingChange: (recording: boolean) => void;
  closing: ClosingWithPayment;
  /** The address asked for this part (from Bills or Invoices). */
  billNow: boolean;
  /** A new value opens the invoice and goes to it. */
  invoiceAsked: number;
  onGoToInvoice: () => void;
  /** True when the page says it next to the next step, so the card doesn't say it too. */
  onRecorded: (message: string) => boolean;
}

/** Everything about money on one return: the fee, what's paid and owed, what the client sees, and an invoice if there is one. */
export function TaxReturnBilling({ taxReturn, onSaved, onReload, onSendBill, recording, onRecordingChange, closing, billNow, invoiceAsked, onGoToInvoice, onRecorded }: Props): ReactElement {
  const { user } = useAuth();
  const [wanted, setWanted] = useState(false);
  const payments = useReturnPayments(taxReturn, wanted);
  const [editingFee, setEditingFee] = useState(false);
  const [saved, setSaved] = useState(false);
  const [linesOpen, setLinesOpen] = useState(false);
  const [invoiceOpen, setInvoiceOpen] = useState(Boolean(taxReturn.linked_invoice_id));
  const hasInvoices = user?.organization_modules?.includes('org.firm_ops') === true;
  const bill = billOf(taxReturn);
  const issued = bill.source === 'invoice';
  const waived = taxReturn.payment_status === 'waived' && !issued;
  // A fee discounted down to nothing was still set.
  const hasFee = bill.fee_cents > 0 || waived || (taxReturn.gross_fee_cents ?? 0) > 0;
  const hasMoney = hasFee || bill.paid_cents > 0 || bill.overpaid_cents > 0;
  const lines = taxReturn.fee_line_items ?? [];
  const send = billAction(taxReturn);
  const cannotEmail = Boolean(send) && !taxReturn.linked_invoice_id && Boolean(taxReturn.client) && !taxReturn.client?.email && !taxReturn.portal_visible;
  const BillIcon = taxReturn.linked_invoice_id ? FileText : Send;
  const takesPayments = !taxReturn.linked_invoice_id && payments.data?.recorded_on !== 'invoice' && !waived;

  useEffect(() => { if (billNow && taxReturn.linked_invoice_id) setInvoiceOpen(true); }, [billNow, taxReturn.linked_invoice_id]);
  useEffect(() => { if (taxReturn.linked_invoice_id) setInvoiceOpen(true); }, [taxReturn.linked_invoice_id]);

  // The invoice's heading is there once its part is open.
  const goneTo = useRef(invoiceAsked);
  useEffect(() => {
    if (goneTo.current === invoiceAsked) return;
    if (!invoiceOpen) {
      setInvoiceOpen(true);
      return;
    }
    // An invoice somebody else just made shows once the return has been read again.
    const heading = document.getElementById('tax-invoice-title');
    if (!heading) return;
    goneTo.current = invoiceAsked;
    heading.scrollIntoView?.({ block: 'center' });
    heading.focus({ preventScroll: true });
  }, [invoiceAsked, invoiceOpen, taxReturn.linked_invoice_id]);

  const badge = waived ? <Badge variant="success">Fee waived</Badge>
    : !hasFee ? <span className="text-sm text-neutral-600">No fee yet</span>
      : bill.balance_cents > 0 ? <Badge variant="warning">Owes {formatCents(bill.balance_cents)}</Badge>
        : <Badge variant="success">{bill.fee_cents > 0 ? 'Paid' : 'Nothing owed'}</Badge>;

  return (
    <ReturnCard part="fees" title="Our fee" badge={badge}
      actions={<Button type="button" variant="outline" size="sm" onClick={() => { setSaved(false); setEditingFee(true); }}>{hasFee ? 'Change the fee' : 'Add the fee'}</Button>}
    >
      {(hasMoney || taxReturn.payment_notes) && (
        <dl aria-label="What is owed" className="mt-1">
          {hasMoney && <>
            <FactRow label={issued ? 'Invoice total' : taxReturn.discount_amount_cents > 0 ? 'Fee after discount' : 'Fee'}>{formatCents(bill.fee_cents)}</FactRow>
            {!issued && taxReturn.discount_amount_cents > 0 && (
              <FactRow label="Discount">{formatCents(taxReturn.discount_amount_cents)}{taxReturn.discount_reason ? <span className="font-normal text-neutral-700">, {taxReturn.discount_reason}</span> : null}</FactRow>
            )}
            <FactRow label="Paid">
              {formatCents(bill.paid_cents)}{taxReturn.paid_at && bill.paid_cents > 0 ? <span className="font-normal text-neutral-700">, {formatGuamDate(taxReturn.paid_at)}</span> : null}
            </FactRow>
            <FactRow label="Still owed">{formatCents(bill.balance_cents)}</FactRow>
            {bill.credit_cents > 0 && <FactRow label="Credit">{formatCents(bill.credit_cents)}</FactRow>}
            {bill.overpaid_cents > 0 && <FactRow label={hasFee ? 'Overpaid by' : 'Paid ahead'}>{formatCents(bill.overpaid_cents)}</FactRow>}
          </>}
          {taxReturn.payment_notes && <FactRow label="Payment notes"><span className="whitespace-pre-line font-normal">{taxReturn.payment_notes}</span></FactRow>}
        </dl>
      )}
      {lines.length > 0 && (
        <Fold label="What the fee is for" open={linesOpen} onOpenChange={setLinesOpen}>
          <dl aria-label="What the fee is for">
            {(taxReturn.base_fee_cents ?? 0) > 0 && <FactRow label="Base fee">{formatCents(taxReturn.base_fee_cents)}</FactRow>}
            {lines.map((line, index) => <FactRow key={`${index}-${line.label}`} label={line.label}>{formatCents(line.amount_cents)}</FactRow>)}
          </dl>
        </Fold>
      )}
      {cannotEmail && (
        <p className="mt-2 text-sm text-neutral-800">
          {billClientName(taxReturn)} has no email, so a bill can’t be emailed. Print it and hand it over, or <Link to={`${taxClientPath(taxReturn.tax_client_id)}?edit=1`} className="font-semibold text-primary-800 underline underline-offset-4">add an email</Link>.
        </p>
      )}
      <div className="mt-2 flex flex-wrap gap-2">
        {send && (
          <Button type="button" variant="outline" onClick={onSendBill}><BillIcon aria-hidden="true" className="mr-2 h-4 w-4" />{send}</Button>
        )}
        {takesPayments && (
          <Button type="button" variant="outline" onClick={() => onRecordingChange(true)}><Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />Record a payment</Button>
        )}
      </div>
      {saved && <p className="mt-2 text-sm text-success-800" role="status">Fee saved.</p>}
      <div className="mt-2">
        <WhenSeen now={recording} label="Show payments" onSeen={() => setWanted(true)}>
          <TaxReturnPayments
            returnId={taxReturn.id} state={payments} onReturnChanged={onReload} recording={recording} onRecordingChange={onRecordingChange} closing={closing}
            balanceCents={bill.balance_cents}
            onRecorded={onRecorded} onGoToInvoice={onGoToInvoice}
          />
        </WhenSeen>
      </div>
      {(hasFee || taxReturn.bill_shared || taxReturn.bill_delivery?.last) && (
        <TaxBillSharing taxReturn={taxReturn} onSaved={onSaved} />
      )}
      {taxReturn.linked_invoice_id && (
        <p className="py-2 text-sm text-neutral-700">
          {bill.source === 'voided_invoice'
            ? 'The invoice was voided. Unlink it before sending a new bill.'
            : issued
              ? 'This return is billed through Invoices. Send any reminder from that invoice.'
              : 'This return has a draft in Invoices. Send that invoice so the client gets one bill.'}
        </p>
      )}
      {taxReturn.bill_delivery?.blocked_by_invoice && (
        <p className="py-2 text-sm text-neutral-700">{taxReturn.bill_delivery.invoice_message ?? 'An invoice from this return is still in Invoices. Open it there before preparing a new bill.'}</p>
      )}
      {hasInvoices && (taxReturn.linked_invoice_id || (!waived && (bill.balance_cents > 0 || !hasMoney))) && (
        <div className="border-t border-neutral-200 pt-1">
          <Fold label={taxReturn.linked_invoice_id ? 'Invoice' : 'Bill through Invoices instead'} open={invoiceOpen} onOpenChange={setInvoiceOpen}>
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
            setSaved(true);
          }}
        />
      )}
    </ReturnCard>
  );
}
