import { useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { FIELD_LABEL, ICON_CONTROL_SIZE } from '@/components/ui/field-styles';
import { Textarea } from '@/components/ui/textarea';
import { billOf, centsToDollarsInput, formatCents, hasBillToShow, parseDollarsToCents, PAYMENT_STATUS_LABELS, validationMessage } from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';
import { ShareBillOffer } from './TaxBillSharing';
import { CheckboxRow, FieldGroup } from './TaxFormParts';
import { useReturnDraft } from './useReturnDraft';

interface LineDraft { key: number; label: string; amount: string }

interface FeeDraft {
  base: string;
  lines: LineDraft[];
  discount: string;
  discountReason: string;
  waived: boolean;
  paymentNotes: string;
}

function draftFrom(taxReturn: TaxReturnDetail): FeeDraft {
  return {
    base: centsToDollarsInput(taxReturn.base_fee_cents),
    lines: (taxReturn.fee_line_items ?? []).map((item, index) => ({ key: index, label: item.label, amount: centsToDollarsInput(item.amount_cents) })),
    discount: centsToDollarsInput(taxReturn.discount_amount_cents),
    discountReason: taxReturn.discount_reason ?? '',
    waived: taxReturn.payment_status === 'waived',
    paymentNotes: taxReturn.payment_notes ?? '',
  };
}

type FieldErrors = Record<string, string>;

/**
 * The return's fee: a base fee, itemized lines and a discount with its
 * reason. The server works out the totals, payment status and balance due; a
 * waived fee stays waived. Payments are listed below it (TaxReturnPayments).
 */
export function TaxReturnFees({ taxReturn, onSaved }: { taxReturn: TaxReturnDetail; onSaved: (saved: TaxReturnDetail) => void }): ReactElement {
  // Unsaved fee edits survive a reload (a recorded payment, an invoice payment sync); untouched fields follow it.
  const { draft, edit, settle } = useReturnDraft(taxReturn, draftFrom);
  const [errors, setErrors] = useState<FieldErrors>({});
  const [failure, setFailure] = useState<string>();
  const [saved, setSavedNote] = useState(false);
  // Offered after a save that leaves a fee the client can't see, with whether their portal shows the return.
  const [offerShare, setOfferShare] = useState<{ portalVisible: boolean }>();
  const [busy, setBusy] = useState(false);
  const running = useRef(false);
  const nextKey = useRef(1000);

  const bill = billOf(taxReturn);
  const onIssuedInvoice = bill.source === 'invoice';
  const paymentStatus = !onIssuedInvoice ? taxReturn.payment_status ?? 'unpaid'
    : bill.balance_cents <= 0 ? 'paid' : bill.paid_cents > 0 ? 'partially_paid' : 'unpaid';

  const update = (changes: Partial<FeeDraft>) => {
    edit(changes);
    setSavedNote(false);
    setOfferShare(undefined);
  };
  const updateLine = (key: number, changes: Partial<LineDraft>) =>
    update({ lines: draft.lines.map((line) => (line.key === key ? { ...line, ...changes } : line)) });

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    if (running.current) return;
    const found: FieldErrors = {};
    const money = (value: string, key: string) => {
      const cents = parseDollarsToCents(value);
      if (cents === null) found[key] = 'Enter an amount like 150.00.';
      return cents ?? 0;
    };
    const base = money(draft.base, 'base');
    const lines = draft.lines.map((line) => {
      if (!line.label.trim()) found[`label-${line.key}`] = 'Name this fee.';
      return { label: line.label.trim(), amount_cents: money(line.amount, `amount-${line.key}`) };
    });
    const discount = money(draft.discount, 'discount');
    if (discount > 0 && !draft.discountReason.trim()) found.discountReason = 'Say why the discount was given.';
    setErrors(found);
    if (Object.keys(found).length > 0) {
      setFailure('Fix the highlighted fields, then save again.');
      return;
    }
    running.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      const next = await taxPracticeApi.updateReturn(taxReturn.id, {
        base_fee_cents: base, fee_line_items: lines, discount_amount_cents: discount,
        discount_reason: discount > 0 ? draft.discountReason.trim() : null,
        // Without a waiver the server sets the status from the amounts.
        payment_status: draft.waived ? 'waived' : 'unpaid', payment_notes: draft.paymentNotes.trim() || null,
      });
      settle();
      onSaved(next);
      setSavedNote(true);
      const hidden = !next.bill_shared && hasBillToShow(next) && next.payment_status !== 'waived';
      setOfferShare(hidden ? { portalVisible: next.portal_visible === true } : undefined);
    } catch (error) {
      setFailure(`${validationMessage(error, 'The fees couldn’t be saved.')} Nothing was saved.`);
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  return (
    <section aria-labelledby="tax-fees-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <h2 id="tax-fees-title" className="text-base font-bold text-neutral-950">Fee</h2>
      <dl className="mt-3 grid grid-cols-2 gap-3 rounded-xl bg-neutral-50 p-3 text-sm sm:grid-cols-4">
        <div><dt className="text-xs font-semibold text-neutral-600">{onIssuedInvoice ? 'Invoice total' : 'Fee after discount'}</dt><dd className="font-semibold tabular-nums text-neutral-950">{formatCents(bill.fee_cents)}</dd></div>
        <div><dt className="text-xs font-semibold text-neutral-600">Paid</dt><dd className="font-semibold tabular-nums text-neutral-950">{formatCents(bill.paid_cents)}</dd></div>
        <div><dt className="text-xs font-semibold text-neutral-600">Balance due</dt><dd className="font-semibold tabular-nums text-neutral-950">{formatCents(bill.balance_cents)}</dd></div>
        <div>
          <dt className="text-xs font-semibold text-neutral-600">Status</dt>
          <dd className="font-semibold text-neutral-950">
            {PAYMENT_STATUS_LABELS[paymentStatus]}
            {taxReturn.paid_at && paymentStatus !== 'unpaid' ? <span className="block text-xs font-normal text-neutral-600">Paid {formatGuamDate(taxReturn.paid_at)}</span> : null}
          </dd>
        </div>
        {bill.credit_cents > 0 && <div className="col-span-2 sm:col-span-4 text-sm text-neutral-700">Credit of {formatCents(bill.credit_cents)}.</div>}
        {bill.overpaid_cents > 0 && <div className="col-span-2 sm:col-span-4 text-sm text-neutral-700">Overpaid by {formatCents(bill.overpaid_cents)}.</div>}
      </dl>
      {onIssuedInvoice && (
        <p className="mt-3 text-sm text-neutral-700">
          These amounts are the invoice’s. Changing the fee here doesn’t change that invoice: void it in Invoices, then make a new one.
        </p>
      )}
      <form noValidate onSubmit={(event) => { void submit(event); }} className="mt-4 space-y-5">
        {failure && <Alert tone="error">{failure}</Alert>}
        <FieldGroup title="Fee">
          <div className="sm:w-60">
            <Input label="Base fee ($)" inputMode="decimal" value={draft.base} error={errors.base} onChange={(event) => update({ base: event.target.value })} />
          </div>
          {draft.lines.length > 0 && (
            <ul aria-label="Itemized fees" className="space-y-2">
              {draft.lines.map((line, index) => (
                <li key={line.key} className="grid grid-cols-[minmax(0,1fr)_7.5rem_auto] items-end gap-2">
                  <Input label={`Fee ${index + 1}`} placeholder="For example Schedule C" value={line.label} error={errors[`label-${line.key}`]} onChange={(event) => updateLine(line.key, { label: event.target.value })} />
                  <Input label="Amount ($)" inputMode="decimal" value={line.amount} error={errors[`amount-${line.key}`]} onChange={(event) => updateLine(line.key, { amount: event.target.value })} />
                  <Button type="button" variant="ghost" className={ICON_CONTROL_SIZE} aria-label={`Remove fee ${index + 1}`} onClick={() => update({ lines: draft.lines.filter((item) => item.key !== line.key) })}>
                    <Trash2 aria-hidden="true" className="h-4 w-4" />
                  </Button>
                </li>
              ))}
            </ul>
          )}
          <Button type="button" variant="outline" onClick={() => update({ lines: [...draft.lines, { key: nextKey.current++, label: '', amount: '' }] })}>
            <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a fee line
          </Button>
        </FieldGroup>
        <FieldGroup title="Discount">
          <div className="grid gap-3 sm:grid-cols-[15rem_minmax(0,1fr)]">
            <Input label="Discount ($)" inputMode="decimal" value={draft.discount} error={errors.discount} onChange={(event) => update({ discount: event.target.value })} />
            <Input label="Reason for the discount" helperText="Needed when there’s a discount." value={draft.discountReason} error={errors.discountReason} onChange={(event) => update({ discountReason: event.target.value })} />
          </div>
        </FieldGroup>
        <FieldGroup title="Other">
          <CheckboxRow label="Waive the fee" hint="Nothing is owed, whatever was charged." checked={draft.waived} onChange={(value) => update({ waived: value })} />
          <div className="space-y-1.5">
            <label htmlFor={`tax-payment-notes-${taxReturn.id}`} className={FIELD_LABEL}>Payment notes for your team (optional)</label>
            <Textarea id={`tax-payment-notes-${taxReturn.id}`} rows={2} value={draft.paymentNotes} onChange={(event) => update({ paymentNotes: event.target.value })} />
          </div>
        </FieldGroup>
        <div className="flex items-center gap-3">
          <Button type="submit" loading={busy}>Save fees</Button>
          <span role="status" className="min-h-5 text-sm text-success-800">{saved ? 'Saved.' : ''}</span>
        </div>
        {offerShare && <ShareBillOffer returnId={taxReturn.id} portalVisible={offerShare.portalVisible} onShared={onSaved} />}
      </form>
    </section>
  );
}
