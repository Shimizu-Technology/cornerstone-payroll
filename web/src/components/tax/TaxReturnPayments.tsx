import { useEffect, useId, useState, type FormEvent, type ReactElement } from 'react';
import { ArrowDown, Plus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import type { ReturnPaymentsState } from '@/hooks/useReturnPayments';
import {
  billOf, centsToDollarsInput, errorCode, formatCents, guamToday, INVOICE_VOIDED, parseDollarsToCents, PAYMENT_METHOD_LABELS, requestKey, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { taxPracticeApi, type TaxPaymentMethod, type TaxReturnPayment, type TaxReturnPayments as Payments } from '@/services/tax-practice';
import { Segmented, TaxDialog } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const METHODS = Object.keys(PAYMENT_METHOD_LABELS) as TaxPaymentMethod[];
const REFERENCE_LABELS: Record<TaxPaymentMethod, string> = {
  cash: 'Receipt number (optional)', check: 'Check number (optional)', card: 'Receipt number (optional)', other: 'Reference (optional)',
};

interface PaymentDraft { amount: string; receivedOn: string; method: TaxPaymentMethod; reference: string; note: string; key: string }
const emptyPayment = (): PaymentDraft => ({ amount: '', receivedOn: guamToday(), method: 'cash', reference: '', note: '', key: requestKey() });

interface Props {
  returnId: number;
  state: ReturnPaymentsState;
  /** After a payment is recorded, removed or corrected, so the fee summary and history reload. */
  onReturnChanged: () => void;
}

type Open = { kind: 'record' } | { kind: 'remove'; payment: TaxReturnPayment } | { kind: 'before' } | null;

/**
 * What the client has paid for this return, one line per payment. The total
 * paid comes from this list plus "Paid before", the amount entered before
 * payments were listed. With a linked invoice, payments go on the invoice
 * instead, so the same money is never counted twice.
 */
export function TaxReturnPayments({ returnId, state, onReturnChanged }: Props): ReactElement {
  const { data, failed: loadFailed } = state;
  const [open, setOpen] = useState<Open>(null);
  const [notice, setNotice] = useState<string>();
  const [already, setAlready] = useState<string>();

  function done(next: Payments, message: string): void {
    state.replace(next);
    setOpen(null);
    setNotice(message);
    onReturnChanged();
  }

  /** The payment had already been saved, with other details: say so, and show the list as it is. */
  function alreadySaved(message: string): void {
    setOpen(null);
    setAlready(message);
    state.retry();
    onReturnChanged();
  }

  const onInvoice = data?.recorded_on === 'invoice';
  const bill = data && billOf(data);
  const waived = data?.payment_status === 'waived';
  const start = (next: Open) => { setNotice(undefined); setAlready(undefined); setOpen(next); };

  return (
    <section aria-labelledby="tax-payments-title" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h2 id="tax-payments-title" className="text-base font-bold text-neutral-950">Payments received</h2>
          {data && !onInvoice && (
            <p className="mt-1 text-sm text-neutral-600">
              {formatCents(data.amount_paid_cents)} paid{waived ? '. The fee is waived, so nothing is owed.' : ` · ${formatCents(data.balance_due_cents)} still owed`}
            </p>
          )}
        </div>
        {data && !onInvoice && !waived && (
          <Button type="button" onClick={() => start({ kind: 'record' })}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Record a payment</Button>
        )}
      </div>
      <div aria-live="polite">
        {notice && <Alert tone="success">{notice}</Alert>}
        {already && <Alert tone="warning">{already}</Alert>}
      </div>
      {loadFailed && (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>The payments couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={state.retry}>Try again</Button>
        </Alert>
      )}
      {!data && !loadFailed && <WorkspaceLoader label="Loading payments" minHeightClassName="min-h-20" />}
      {onInvoice && bill && (
        <Alert tone={bill.source === 'voided_invoice' ? 'warning' : 'info'} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>
            {bill.source === 'voided_invoice' ? INVOICE_VOIDED : 'This return is billed with an invoice, so its payments are recorded on the invoice, in one place.'}
            {bill.source === 'invoice' && ` The invoice shows ${formatCents(bill.paid_cents)} paid and ${formatCents(bill.balance_cents)} still owed.`}
          </span>
          <a href="#tax-invoice-title" className="inline-flex min-h-11 shrink-0 items-center gap-1.5 font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">
            Go to the invoice<ArrowDown aria-hidden="true" className="h-4 w-4" />
          </a>
        </Alert>
      )}
      {data && (data.payments.length > 0 || data.paid_before_cents > 0) && (
        <ul aria-label="Payments" className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
          {data.payments.map((payment) => <PaymentRow key={payment.id} payment={payment} onRemove={() => start({ kind: 'remove', payment })} />)}
          {data.paid_before_cents > 0 && (
            <li className="flex items-start justify-between gap-3 px-3.5 py-3 text-sm">
              <div className="min-w-0">
                <p className="font-semibold text-neutral-950">Paid before</p>
                <p className="mt-0.5 text-neutral-600">Entered before payments were listed one by one.</p>
              </div>
              <div className="flex shrink-0 flex-col items-end gap-1">
                <span className="font-semibold tabular-nums text-neutral-950">{formatCents(data.paid_before_cents)}</span>
                <Button type="button" variant="ghost" size="sm" onClick={() => start({ kind: 'before' })}>Correct</Button>
              </div>
            </li>
          )}
        </ul>
      )}
      {data && !onInvoice && !waived && data.payments.length === 0 && data.paid_before_cents === 0 && (
        <p className="text-sm text-neutral-700">No payments yet. Record one when the client pays by cash, check or card.</p>
      )}

      <RecordPaymentDialog
        open={open?.kind === 'record'} returnId={returnId} balanceCents={data?.balance_due_cents ?? 0}
        onClose={() => setOpen(null)}
        onAlreadySaved={alreadySaved}
        onDone={(next, saved) => done(next, `${saved ? formatCents(saved.amount_cents) : 'The payment is'} recorded. ${next.balance_due_cents > 0 ? `${formatCents(next.balance_due_cents)} still owed.` : 'Nothing more is owed.'}`)}
      />
      <RemovePaymentDialog
        payment={open?.kind === 'remove' ? open.payment : null} returnId={returnId} onClose={() => setOpen(null)}
        onDone={(next, cents) => done(next, `The ${formatCents(cents)} payment was removed from the total.`)}
      />
      <PaidBeforeDialog
        open={open?.kind === 'before'} returnId={returnId} current={data?.paid_before_cents ?? 0} onClose={() => setOpen(null)}
        onDone={(next) => done(next, `“Paid before” is now ${formatCents(next.paid_before_cents)}.`)}
      />
    </section>
  );
}

function PaymentRow({ payment, onRemove }: { payment: TaxReturnPayment; onRemove: () => void }): ReactElement {
  const removed = Boolean(payment.removed_at);
  const how = PAYMENT_METHOD_LABELS[payment.payment_method] ?? 'Other';
  const reference = payment.reference
    ? payment.payment_method === 'check' ? `check ${payment.reference}` : payment.payment_method === 'other' ? payment.reference : `receipt ${payment.reference}`
    : undefined;
  return (
    <li className="flex items-start justify-between gap-3 px-3.5 py-3 text-sm">
      <div className="min-w-0">
        <p className="font-semibold text-neutral-950">
          {formatDate(payment.received_on)} · {how}{reference ? <span className="break-words font-normal text-neutral-700">, {reference}</span> : null}
        </p>
        {payment.note && <p className="mt-0.5 break-words text-neutral-700">{payment.note}</p>}
        <p className="mt-0.5 text-xs text-neutral-600">
          Recorded{payment.recorded_by ? ` by ${payment.recorded_by}` : ''} {formatGuamDate(payment.recorded_at)}
        </p>
        {removed && (
          <p className="mt-1 break-words text-xs font-medium text-neutral-700">
            Removed{payment.removed_by ? ` by ${payment.removed_by}` : ''} {formatGuamDate(payment.removed_at!)}: {payment.removal_reason}
          </p>
        )}
      </div>
      <div className="flex shrink-0 flex-col items-end gap-1">
        <span className={removed ? 'tabular-nums text-neutral-500 line-through' : 'font-semibold tabular-nums text-neutral-950'}>{formatCents(payment.amount_cents)}</span>
        {!removed && (
          <Button type="button" variant="ghost" size="sm" aria-label={`Remove the ${formatCents(payment.amount_cents)} payment from ${formatDate(payment.received_on)}`} onClick={onRemove}>Remove</Button>
        )}
      </div>
    </li>
  );
}

function RecordPaymentDialog({ open, returnId, balanceCents, onClose, onDone, onAlreadySaved }: {
  open: boolean; returnId: number; balanceCents: number; onClose: () => void;
  /** With the payment as it was saved, never as it was typed. */
  onDone: (next: Payments, saved?: TaxReturnPayment) => void;
  onAlreadySaved: (message: string) => void;
}): ReactElement {
  const [draft, setDraft] = useState<PaymentDraft>(emptyPayment);
  const [errors, setErrors] = useState<{ amount?: string; date?: string }>({});
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const formId = useId();
  useEffect(() => {
    if (!open) return;
    setDraft(emptyPayment());
    setErrors({});
    setFailure(undefined);
  }, [open]);
  const change = (changes: Partial<PaymentDraft>) => setDraft((current) => ({ ...current, ...changes }));

  function submit(event: FormEvent): void {
    event.preventDefault();
    const cents = parseDollarsToCents(draft.amount);
    const found = {
      amount: cents === null || cents <= 0 ? 'Enter the amount received, like 150.00.' : undefined,
      date: !draft.receivedOn ? 'Choose the day it was received.' : draft.receivedOn > guamToday() ? 'Choose today or an earlier day.' : undefined,
    };
    setErrors(found);
    if (found.amount || found.date || cents === null) return;
    void run(async () => {
      setFailure(undefined);
      try {
        const next = await taxPracticeApi.recordPayment(returnId, {
          amount_cents: cents, received_on: draft.receivedOn, payment_method: draft.method,
          reference: draft.reference.trim() || null, note: draft.note.trim() || null, request_key: draft.key,
        });
        onDone(next, next.payment);
      } catch (error) {
        if (['payment_already_recorded', 'payment_already_removed'].includes(errorCode(error) ?? '')) {
          onAlreadySaved(validationMessage(error, 'This payment was already recorded.'));
          return;
        }
        setFailure(validationMessage(error, 'We couldn’t tell whether the payment was recorded. Try again: it will be recorded only once.'));
      }
    });
  }

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Record a payment"
      description={balanceCents > 0 ? `${formatCents(balanceCents)} is still owed on this return.` : 'Nothing is owed on this return right now. A payment will show as a credit.'}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form={formId} loading={busy}>Record payment</Button>
      </>}
    >
      <form id={formId} noValidate className="space-y-4" onSubmit={submit}>
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="grid gap-3 sm:grid-cols-2">
          <Input label="Amount received ($)" inputMode="decimal" autoComplete="off" value={draft.amount} error={errors.amount} onChange={(event) => change({ amount: event.target.value })} />
          <Input label="Date received" type="date" max={guamToday()} value={draft.receivedOn} error={errors.date} onChange={(event) => change({ receivedOn: event.target.value })} />
        </div>
        <Segmented<TaxPaymentMethod> label="How they paid" value={draft.method} options={METHODS.map((value) => ({ value, label: PAYMENT_METHOD_LABELS[value] }))} onChange={(method) => change({ method })} />
        <Input label={REFERENCE_LABELS[draft.method]} autoComplete="off" maxLength={100} value={draft.reference}
          helperText={draft.method === 'card' ? 'Never enter a card number here.' : undefined} onChange={(event) => change({ reference: event.target.value })} />
        <Input label="Note for your team (optional)" autoComplete="off" maxLength={500} helperText="The client doesn’t see this." value={draft.note} onChange={(event) => change({ note: event.target.value })} />
      </form>
    </TaxDialog>
  );
}

function RemovePaymentDialog({ payment, returnId, onClose, onDone }: {
  payment: TaxReturnPayment | null; returnId: number; onClose: () => void; onDone: (next: Payments, cents: number) => void;
}): ReactElement {
  const [reason, setReason] = useState('');
  const [problem, setProblem] = useState<string>();
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const formId = useId();
  useEffect(() => { setReason(''); setProblem(undefined); setFailure(undefined); }, [payment]);

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!payment) return;
    if (!reason.trim()) {
      setProblem('Say why, for example “Typed twice”.');
      return;
    }
    void run(async () => {
      setProblem(undefined);
      setFailure(undefined);
      try {
        onDone(await taxPracticeApi.removePayment(returnId, payment.id, reason.trim()), payment.amount_cents);
      } catch (error) {
        setFailure(validationMessage(error, 'The payment couldn’t be removed. Try again.'));
      }
    });
  }

  return (
    <TaxDialog
      open={payment !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title={payment ? `Remove the ${formatCents(payment.amount_cents)} payment?` : 'Remove the payment?'}
      description="It comes off the total paid. The line stays in the list, crossed out, with your reason."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Keep it</Button>
        <Button type="submit" form={formId} variant="danger" loading={busy}>Remove payment</Button>
      </>}
    >
      <form id={formId} noValidate className="space-y-3" onSubmit={submit}>
        {failure && <Alert tone="error">{failure}</Alert>}
        <Input label="Why is it being removed?" autoComplete="off" maxLength={500} value={reason} error={problem} onChange={(event) => setReason(event.target.value)} />
      </form>
    </TaxDialog>
  );
}

function PaidBeforeDialog({ open, returnId, current, onClose, onDone }: {
  open: boolean; returnId: number; current: number; onClose: () => void; onDone: (next: Payments) => void;
}): ReactElement {
  const [amount, setAmount] = useState('');
  const [problem, setProblem] = useState<string>();
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const formId = useId();
  useEffect(() => {
    if (!open) return;
    setAmount(centsToDollarsInput(current));
    setProblem(undefined);
    setFailure(undefined);
  }, [open, current]);

  function submit(event: FormEvent): void {
    event.preventDefault();
    const cents = amount.trim() === '' ? null : parseDollarsToCents(amount);
    if (cents === null) {
      setProblem('Enter an amount like 150.00, or 0 if nothing was paid before.');
      return;
    }
    void run(async () => {
      setProblem(undefined);
      setFailure(undefined);
      try {
        onDone(await taxPracticeApi.correctPaidBefore(returnId, cents, current));
      } catch (error) {
        setFailure(validationMessage(error, 'The amount couldn’t be corrected. Try again.'));
      }
    });
  }

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Correct “Paid before”"
      description="This is the one amount entered before payments were listed. Record new payments as their own lines instead."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form={formId} loading={busy}>Save</Button>
      </>}
    >
      <form id={formId} noValidate className="space-y-3" onSubmit={submit}>
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="sm:w-60"><Input label="Paid before ($)" inputMode="decimal" autoComplete="off" value={amount} error={problem} onChange={(event) => setAmount(event.target.value)} /></div>
      </form>
    </TaxDialog>
  );
}
