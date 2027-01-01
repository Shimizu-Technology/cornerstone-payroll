import { useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { FIELD_LABEL, ICON_CONTROL_SIZE } from '@/components/ui/field-styles';
import { Textarea } from '@/components/ui/textarea';
import { billOf, centsToDollarsInput, parseDollarsToCents, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';
import { CheckboxRow, FieldGroup, TaxDialog } from './TaxFormParts';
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
 * waived fee stays waived.
 */
export function FeeDialog({ taxReturn, onSaved, onClose }: { taxReturn: TaxReturnDetail; onSaved: (saved: TaxReturnDetail) => void; onClose: () => void }): ReactElement {
  // Unsaved fee edits survive a reload (a recorded payment, an invoice payment sync); untouched fields follow it.
  const { draft, edit, settle } = useReturnDraft(taxReturn, draftFrom);
  const [errors, setErrors] = useState<FieldErrors>({});
  const [failure, setFailure] = useState<string>();
  const [busy, setBusy] = useState(false);
  const running = useRef(false);
  const nextKey = useRef(1000);

  const update = edit;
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
    } catch (error) {
      setFailure(`${validationMessage(error, 'The fees couldn’t be saved.')} Nothing was saved.`);
      running.current = false;
      setBusy(false);
    }
  }

  return (
    <TaxDialog
      open
      wide
      busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title="Our fee"
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
        <Button type="submit" form="tax-fee-form" loading={busy}>Save fees</Button>
      </>}
    >
      <form id="tax-fee-form" noValidate onSubmit={(event) => { void submit(event); }} className="space-y-5">
        {failure && <Alert tone="error">{failure}</Alert>}
        {billOf(taxReturn).source === 'invoice' && (
          <Alert tone="info">This return’s bill is an invoice. Changing the fee here doesn’t change that invoice: void it in Invoices, then make a new one.</Alert>
        )}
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
      </form>
    </TaxDialog>
  );
}
