import { useEffect, useId, useLayoutEffect, useState, type FormEvent, type ReactElement } from 'react';
import { ArrowDown } from 'lucide-react';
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
import {
  taxPracticeApi, type TaxPaymentMethod, type TaxReturnPayment, type TaxReturnPaymentRecorded, type TaxReturnPayments as Payments, type TaxWorkflowStage,
} from '@/services/tax-practice';
import { Segmented, TaxDialog } from './TaxFormParts';
import { noAnswer, REVIEW_REFUSAL, SIGNATURE_REFUSAL, useMoveEmail } from './useJoinedMove';
import { useSingleFlight } from './useSingleFlight';

const METHODS = Object.keys(PAYMENT_METHOD_LABELS) as TaxPaymentMethod[];
const REFERENCE_LABELS: Record<TaxPaymentMethod, string> = {
  cash: 'Receipt number (optional)', check: 'Check number (optional)', card: 'Receipt number (optional)', other: 'Reference (optional)',
};

interface PaymentDraft { amount: string; receivedOn: string; method: TaxPaymentMethod; reference: string; note: string; key: string }
/** Starts on what's still owed: most people pay it all at once, and it is easy to change. */
const emptyPayment = (owedCents = 0): PaymentDraft => ({ amount: owedCents > 0 ? centsToDollarsInput(owedCents) : '', receivedOn: guamToday(), method: 'cash', reference: '', note: '', key: requestKey() });

/** What taking the payment can also do, and the ways out when the server says it can't. */
export interface ClosingWithPayment {
  /** The firm's finished stage, when the return can be closed now. */
  stage?: TaxWorkflowStage;
  recordFiling: () => void;
  addSignedForm: () => void;
  sendForReview?: () => void;
  /** The stages read earlier are out of date. */
  onStagesOld?: () => void;
}

interface Props {
  returnId: number;
  closing: ClosingWithPayment;
  state: ReturnPaymentsState;
  /** After a payment is recorded, removed or corrected, so the fee summary and history reload. */
  onReturnChanged: () => void;
  /** Open to record a payment: from the card's own button or the page's next step. */
  recording: boolean;
  onRecordingChange: (recording: boolean) => void;
  /** What the return itself says is owed, until the payments have loaded. */
  balanceCents: number;
  onGoToInvoice: () => void;
  /** True when the page itself says it was recorded. */
  onRecorded: (message: string) => boolean;
}

type Open = { kind: 'remove'; payment: TaxReturnPayment } | { kind: 'before' } | null;

/**
 * What the client has paid for this return, one line per payment. The total
 * paid comes from this list plus "Paid before", the amount entered before
 * payments were listed. With a linked invoice, payments go on the invoice
 * instead, so the same money is never counted twice.
 */
export function TaxReturnPayments({ returnId, closing, state, onReturnChanged, recording, onRecordingChange, balanceCents, onGoToInvoice, onRecorded }: Props): ReactElement {
  const { data, failed: loadFailed } = state;
  const [open, setOpen] = useState<Open>(null);
  const [notice, setNotice] = useState<string>();
  const [already, setAlready] = useState<string>();

  function done(next: Payments, message: string, wasRecorded = false): void {
    state.replace(next);
    setOpen(null);
    onRecordingChange(false);
    setNotice(wasRecorded && onRecorded(message) ? undefined : message);
    onReturnChanged();
  }

  /** The payment had already been saved, with other details: say so, and show the list as it is. */
  function alreadySaved(message: string): void {
    setOpen(null);
    onRecordingChange(false);
    setAlready(message);
    readAgain();
  }

  function readAgain(): void {
    state.retry();
    onReturnChanged();
  }

  const onInvoice = data?.recorded_on === 'invoice';
  const bill = data && billOf(data);
  const start = (next: Open) => { setNotice(undefined); setAlready(undefined); setOpen(next); };

  return (
    <div className="space-y-2">
      <div aria-live="polite">
        {notice && <Alert tone="success">{notice}</Alert>}
        {already && <Alert tone="warning">{already}</Alert>}
      </div>
      {loadFailed && (
        <Alert tone="error" className="flex flex-col items-start gap-3">
          <span>The payments couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={state.retry}>Try again</Button>
        </Alert>
      )}
      {!data && !loadFailed && <WorkspaceLoader label="Loading payments" minHeightClassName="min-h-10" />}
      {onInvoice && bill && (
        <Alert tone={bill.source === 'voided_invoice' ? 'warning' : 'info'} className="flex flex-col items-start gap-1">
          <span>
            {bill.source === 'voided_invoice' ? INVOICE_VOIDED : 'This return is billed with an invoice, so its payments are recorded on the invoice, in one place.'}
            {bill.source === 'invoice' && ` The invoice shows ${formatCents(bill.paid_cents)} paid and ${formatCents(bill.balance_cents)} still owed.`}
          </span>
          <Button type="button" variant="ghost" size="sm" className="-ml-3" onClick={onGoToInvoice}>
            Go to the invoice<ArrowDown aria-hidden="true" className="ml-1.5 h-4 w-4" />
          </Button>
        </Alert>
      )}
      {data && (data.payments.length > 0 || data.paid_before_cents > 0) && (
        <ul aria-label="Payments" className="divide-y divide-neutral-200 border-t border-neutral-200">
          {data.payments.map((payment) => <PaymentRow key={payment.id} payment={payment} onRemove={() => start({ kind: 'remove', payment })} />)}
          {data.paid_before_cents > 0 && (
            <li className="flex items-start justify-between gap-3 py-2 text-sm">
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

      <RecordPaymentDialog
        open={recording} returnId={returnId} balanceCents={data?.balance_due_cents ?? balanceCents} closing={closing} onGoToInvoice={onGoToInvoice}
        onClose={(unsure) => {
          onRecordingChange(false);
          // It may have been saved after all: show what's there.
          if (unsure) readAgain();
        }}
        onOutOfDate={readAgain}
        onAlreadySaved={alreadySaved}
        onDone={(next, said) => done(next, [
          `${next.payment ? formatCents(next.payment.amount_cents) : 'The payment is'} recorded.`,
          next.balance_due_cents > 0 ? `${formatCents(next.balance_due_cents)} still owed.` : 'Nothing more is owed.', ...said,
        ].join(' '), true)}
      />
      <RemovePaymentDialog
        payment={open?.kind === 'remove' ? open.payment : null} returnId={returnId} onClose={() => setOpen(null)}
        onDone={(next, cents) => done(next, `The ${formatCents(cents)} payment was removed from the total.`)}
      />
      <PaidBeforeDialog
        open={open?.kind === 'before'} returnId={returnId} current={data?.paid_before_cents ?? 0} onClose={() => setOpen(null)}
        onDone={(next) => done(next, `“Paid before” is now ${formatCents(next.paid_before_cents)}.`)}
      />
    </div>
  );
}

function PaymentRow({ payment, onRemove }: { payment: TaxReturnPayment; onRemove: () => void }): ReactElement {
  const removed = Boolean(payment.removed_at);
  const how = PAYMENT_METHOD_LABELS[payment.payment_method] ?? 'Other';
  const reference = payment.reference
    ? payment.payment_method === 'check' ? `check ${payment.reference}` : payment.payment_method === 'other' ? payment.reference : `receipt ${payment.reference}`
    : undefined;
  return (
    <li className="flex items-start justify-between gap-3 py-2 text-sm">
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

interface PaymentRefusal { code?: string; text: string }

/** Taking the payment, and closing the return in the same save when that is what's left. */
function RecordPaymentDialog({ open, returnId, balanceCents, closing, onClose, onDone, onAlreadySaved, onOutOfDate, onGoToInvoice }: {
  open: boolean; returnId: number; balanceCents: number; closing: ClosingWithPayment;
  /** True when a payment was sent and nobody knows whether it was saved. */
  onClose: (unsure: boolean) => void;
  /** With the payment as it was saved, never as it was typed, and what to say about the close. */
  onDone: (next: TaxReturnPaymentRecorded, said: string[]) => void;
  onAlreadySaved: (message: string) => void;
  /** Somebody else took a payment or billed it with an invoice meanwhile: read the return again. */
  onOutOfDate: () => void;
  onGoToInvoice: () => void;
}): ReactElement {
  const [draft, setDraft] = useState<PaymentDraft>(emptyPayment);
  const [errors, setErrors] = useState<{ amount?: string; date?: string }>({});
  const [refusal, setRefusal] = useState<PaymentRefusal>();
  const [saving, setSaving] = useState<'close' | 'only'>();
  const [owed, setOwed] = useState(balanceCents);
  const [unsure, setUnsure] = useState(false);
  const [busy, run] = useSingleFlight();
  const formId = useId();
  const { stage } = closing;
  const email = useMoveEmail(returnId, open ? stage : undefined, busy);
  // Before the form is shown, so nothing typed the moment it appears is overwritten.
  useLayoutEffect(() => {
    if (!open) return;
    setDraft(emptyPayment(balanceCents));
    setOwed(balanceCents);
    setErrors({});
    setRefusal(undefined);
    setUnsure(false);
    // Only as it opens: a balance that changes behind it never overwrites what's being typed.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);
  const change = (changes: Partial<PaymentDraft>) => setDraft((current) => ({ ...current, ...changes }));
  const cents = parseDollarsToCents(draft.amount);

  function submit(close: boolean): void {
    const found = {
      amount: cents === null || cents <= 0 ? 'Enter the amount received, like 150.00.' : undefined,
      date: !draft.receivedOn ? 'Choose the day it was received.' : draft.receivedOn > guamToday() ? 'Choose today or an earlier day.' : undefined,
    };
    setErrors(found);
    if (found.amount || found.date || cents === null) return;
    setSaving(close ? 'close' : 'only');
    // What's owed as the form says it now, so a payment in part still goes through after somebody else took one.
    setOwed(owedNow);
    void run(async () => {
      setRefusal(undefined);
      try {
        // One key for every try, so the same money is only ever recorded once.
        const next = await taxPracticeApi.recordPayment(returnId, {
          amount_cents: cents, received_on: draft.receivedOn, payment_method: draft.method,
          reference: draft.reference.trim() || null, note: draft.note.trim() || null, request_key: draft.key,
        }, { expectedBalanceCents: owedNow, ...(close ? { close, ...email.choice } : {}) });
        if (next.closed && email.changed(next.client_email)) closing.onStagesOld?.();
        onDone(next, !close ? [] : next.closed
          ? [`The return is closed${next.stage ? `, in ${next.stage.name}` : ''}.`, ...email.said(next.client_email)]
          : ['The return wasn’t closed, because someone moved it since.']);
      } catch (error) {
        const code = errorCode(error);
        if (['payment_already_recorded', 'payment_already_removed'].includes(code ?? '')) {
          onAlreadySaved(validationMessage(error, 'This payment was already recorded.'));
          return;
        }
        if (noAnswer(error)) {
          setUnsure(true);
          setRefusal({ text: 'We couldn’t tell whether the payment was recorded. Try again: it will be recorded only once.' });
          return;
        }
        // Only an answer about what's owed says an earlier try never arrived: a saved payment is found before that is checked.
        const kept = unsure && code !== 'payment_balance_changed' ? 'An earlier try may have been recorded: close this to see the payments.' : 'Nothing was recorded.';
        setRefusal({ code, text: `${validationMessage(error, 'The payment couldn’t be recorded.').replace(/([^.!?])$/, '$1.')} ${kept}` });
        if (code === 'payment_balance_changed' || code === 'payment_on_invoice') onOutOfDate();
      }
    });
  }

  // Once told somebody else took a payment, the old amount isn't said next to the new one, nor used to work out the rest.
  const owedNow = refusal?.code === 'payment_balance_changed' ? balanceCents : owed;
  const left = cents === null ? owedNow : owedNow - cents;
  const closeAnd = (next: () => void) => () => { onClose(unsure); next(); };
  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(unsure); }}
      busy={busy}
      wide={stage !== undefined}
      title="Record a payment"
      description={owedNow > 0 ? `${formatCents(owedNow)} is still owed on this return.` : 'Nothing is owed on this return right now. A payment will show as a credit.'}
      footer={<>
        <Button type="button" variant="ghost" onClick={() => onClose(unsure)} disabled={busy}>Cancel</Button>
        {stage && <Button type="button" variant="outline" onClick={() => submit(false)} disabled={busy} loading={busy && saving === 'only'}>Record the payment only</Button>}
        <Button type="submit" form={formId} disabled={busy || !email.ready} loading={busy && saving !== 'only'}>{stage ? 'Take payment and close' : 'Record payment'}</Button>
      </>}
    >
      <form id={formId} noValidate className="space-y-4" onSubmit={(event: FormEvent) => { event.preventDefault(); submit(stage !== undefined); }}>
        {refusal && (
          <Alert tone="error" className="space-y-3">
            <p>{refusal.text}</p>
            {refusal.code === 'return_not_filed' && <Button type="button" variant="outline" onClick={closeAnd(closing.recordFiling)}>Record the filing</Button>}
            {refusal.code === SIGNATURE_REFUSAL && <Button type="button" variant="outline" onClick={closeAnd(closing.addSignedForm)}>Add the signed form</Button>}
            {refusal.code === REVIEW_REFUSAL && closing.sendForReview && <Button type="button" variant="outline" onClick={closeAnd(closing.sendForReview)}>Send for review</Button>}
            {refusal.code === 'payment_on_invoice' && <Button type="button" variant="outline" onClick={closeAnd(onGoToInvoice)}>Go to the invoice</Button>}
            {refusal.code === 'payment_balance_changed' && (
              <Button type="button" variant="outline" disabled={balanceCents === owed} onClick={() => { setOwed(balanceCents); setRefusal(undefined); change({ amount: balanceCents > 0 ? centsToDollarsInput(balanceCents) : '' }); }}>
                Use what’s owed now
              </Button>
            )}
          </Alert>
        )}
        <div className="grid gap-3 sm:grid-cols-2">
          <Input label="Amount received ($)" inputMode="decimal" autoComplete="off" value={draft.amount} error={errors.amount}
            helperText={owedNow > 0 && left < 0 ? `That’s ${formatCents(-left)} more than what’s owed. The extra will show as a credit.` : undefined}
            onChange={(event) => change({ amount: event.target.value })} />
          <Input label="Date received" type="date" max={guamToday()} value={draft.receivedOn} error={errors.date} onChange={(event) => change({ receivedOn: event.target.value })} />
        </div>
        <Segmented<TaxPaymentMethod> label="How they paid" value={draft.method} options={METHODS.map((value) => ({ value, label: PAYMENT_METHOD_LABELS[value] }))} onChange={(method) => change({ method })} />
        <Input label={REFERENCE_LABELS[draft.method]} autoComplete="off" maxLength={100} value={draft.reference}
          helperText={draft.method === 'card' ? 'Never enter a card number here.' : undefined} onChange={(event) => change({ reference: event.target.value })} />
        <Input label="Note for your team (optional)" autoComplete="off" maxLength={500} helperText="The client doesn’t see this." value={draft.note} onChange={(event) => change({ note: event.target.value })} />
        {stage && left > 0 && <p className="text-sm text-neutral-800">{formatCents(left)} will still be owed. Closing the return keeps that on it.</p>}
        {email.notice}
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
  useLayoutEffect(() => {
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
