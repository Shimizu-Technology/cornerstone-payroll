import { useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Eye, EyeOff } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { billOf, formatCents, INVOICE_VOIDED, SHARE_BILL, TAX_SETTINGS_PATH, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail, type TaxReturnInput } from '@/services/tax-practice';
import { useTaxPractice } from './TaxPracticeContext';
import { useReturnDraft } from './useReturnDraft';
import { useSingleFlight } from './useSingleFlight';

const RETURN_SHOWS_TOO = 'This also shows them the return: its progress and any files marked for them.';

const BILL_SHOWN = 'The client sees this bill when they sign in to their portal.';

/** Offered right after a fee is saved or a bill is sent. The client sees nothing until someone chooses this. */
export function ShareBillOffer({ returnId, portalVisible, onShared }: {
  returnId: number; portalVisible: boolean; onShared: (saved: TaxReturnDetail) => void;
}): ReactElement {
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [shared, setShared] = useState(false);
  if (shared) return <Alert tone="success">{BILL_SHOWN}</Alert>;
  return (
    <Alert tone="info" className="space-y-3">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <p>The client can’t see this bill yet.{portalVisible ? '' : ` ${RETURN_SHOWS_TOO}`}</p>
        <Button
          type="button" variant="outline" className="shrink-0" loading={busy}
          onClick={() => {
            void run(async () => {
              setFailure(undefined);
              try {
                const saved = await taxPracticeApi.updateReturn(returnId, SHARE_BILL);
                setShared(true);
                onShared(saved);
              } catch (error) {
                setFailure(`${validationMessage(error, 'The bill couldn’t be shown to the client.')} They still can’t see it.`);
              }
            });
          }}
        >
          <Eye aria-hidden="true" className="mr-2 h-4 w-4" />Show this bill to the client
        </Button>
      </div>
      {failure && <p role="alert" className="font-semibold text-danger-800">{failure}</p>}
    </Alert>
  );
}

const dueDraft = (taxReturn: TaxReturnDetail) => ({ dueOn: taxReturn.bill_due_on ?? '' });

interface Props {
  taxReturn: TaxReturnDetail;
  /** Whether Tax settings say how clients pay; undefined while that's loading. */
  paymentInstructionsSet?: boolean;
  onSaved: (saved: TaxReturnDetail) => void;
}

/** Whether the client sees "Your bill" in their portal, and exactly what it says. Off until staff choose it. */
export function TaxBillSharing({ taxReturn, paymentInstructionsSet, onSaved }: Props): ReactElement {
  const { tax_role: taxRole } = useTaxPractice();
  const { draft, edit, settle } = useReturnDraft(taxReturn, dueDraft);
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const bill = billOf(taxReturn);
  const issued = bill.source === 'invoice';
  const voided = bill.source === 'voided_invoice';
  // An issued invoice is still owed, whatever the return says.
  const waived = taxReturn.payment_status === 'waived' && !issued;
  const hasFee = bill.fee_cents > 0;
  const onInvoice = Boolean(taxReturn.linked_invoice_id);
  const shared = taxReturn.bill_shared === true;
  // A shared bill still needs the return in the client's portal; both are turned on together.
  const showing = shared && taxReturn.portal_visible === true;
  const owed = bill.balance_cents;
  const dueOn = issued ? bill.due_on : onInvoice ? null : draft.dueOn;

  function save(input: TaxReturnInput, message: string): void {
    void run(async () => {
      setFailure(undefined);
      setNotice(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, input);
        settle();
        onSaved(saved);
        setNotice(message);
      } catch (error) {
        setFailure(`${validationMessage(error, 'That couldn’t be saved.')} Nothing was changed.`);
      }
    });
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    const dueOn = onInvoice || waived ? {} : { bill_due_on: draft.dueOn || null };
    if (showing) save(dueOn, draft.dueOn ? `The due date is ${formatDate(draft.dueOn)}.` : 'The bill shows no due date.');
    else save({ ...SHARE_BILL, ...dueOn }, BILL_SHOWN);
  }

  return (
    <section aria-labelledby="tax-bill-sharing-title" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div>
        <h2 id="tax-bill-sharing-title" className="text-base font-bold text-neutral-950">What the client sees</h2>
        <p className="mt-1 max-w-3xl text-sm text-neutral-600">
          {showing
            ? 'The client sees “Your bill” on this return in their portal.'
            : 'The client doesn’t see what they owe until you choose to show it.'}
        </p>
      </div>
      {!hasFee && !waived && !showing ? (
        <p className="text-sm text-neutral-700">Save a fee above, then you can show the bill to the client.</p>
      ) : (
        <form noValidate onSubmit={submit} className="space-y-4">
          <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3.5 text-sm text-neutral-800" data-testid="client-bill-preview">
            <p className="font-semibold text-neutral-950">{showing ? 'They see' : 'They would see'}</p>
            {voided ? <p className="mt-1">No bill, because this return’s invoice was voided.</p> : waived ? <p className="mt-1">Nothing owed.</p> : (
              <p className="mt-1">
                Fee {formatCents(bill.fee_cents)}, paid {formatCents(bill.paid_cents)}
                {bill.credit_cents > 0 ? `, credit ${formatCents(bill.credit_cents)}` : ''}, still owed {formatCents(owed)}
                {owed > 0 && dueOn ? `, due ${formatDate(dueOn)}` : ''}.
                {onInvoice && !issued ? ' Once the invoice is sent, its own amounts and due date show instead.' : ''}
              </p>
            )}
            <p className="mt-1 text-neutral-600">Never shown: fee lines, discounts and their reasons, receipt numbers or your notes.</p>
          </div>
          {voided && <Alert tone="warning">{INVOICE_VOIDED}</Alert>}
          {!waived && !voided && paymentInstructionsSet === false && (
            <Alert tone="warning">
              The bill doesn’t say how to pay yet.{' '}
              {taxRole === 'admin'
                ? <Link to={TAX_SETTINGS_PATH} className="font-semibold underline underline-offset-4">Write it once in Tax settings</Link>
                : 'A Tax admin can write it once in Tax settings'}
              {' '}and it shows on every bill.
            </Alert>
          )}
          {!waived && !onInvoice && (
            <div className="sm:w-60">
              <Input label="Due date (optional)" type="date" value={draft.dueOn} onChange={(event) => { edit({ dueOn: event.target.value }); setNotice(undefined); }} />
            </div>
          )}
          {!showing && taxReturn.portal_visible !== true && <p className="text-sm text-neutral-700">{RETURN_SHOWS_TOO}</p>}
          {failure && <Alert tone="error">{failure}</Alert>}
          <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
            {!showing && <Button type="submit" loading={busy}><Eye aria-hidden="true" className="mr-2 h-4 w-4" />Show this bill to the client</Button>}
            {showing && !waived && !onInvoice && <Button type="submit" variant="outline" loading={busy}>Save due date</Button>}
            {showing && (
              <Button type="button" variant="ghost" disabled={busy} onClick={() => save({ bill_shared: false }, 'The client no longer sees this bill.')}>
                <EyeOff aria-hidden="true" className="mr-2 h-4 w-4" />Stop showing the bill
              </Button>
            )}
          </div>
          <p role="status" className={notice ? 'text-sm text-success-800' : 'sr-only'}>{notice ?? ''}</p>
        </form>
      )}
    </section>
  );
}
