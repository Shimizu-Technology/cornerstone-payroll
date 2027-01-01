import type { ReactElement } from 'react';
import { plainDay } from '@/lib/tax-portal';
import { formatCents } from '@/lib/tax-practice';
import type { TaxPortalBill } from '@/services/tax-portal';

/** What the client owes the firm, only once the firm shows it. There is no online payment. */
export function PortalBill({ bill, firmName, letter }: { bill: TaxPortalBill; firmName: string; letter: boolean }): ReactElement {
  return (
    <section aria-labelledby="portal-bill-title" className="space-y-1 rounded-2xl border border-neutral-200 bg-white p-4 text-base leading-7 text-neutral-700 [overflow-wrap:anywhere] sm:p-5">
      <h2 id="portal-bill-title" className="font-display text-lg font-bold text-neutral-950">Your bill</h2>
      {bill.status === 'waived' ? <p>You don’t owe {firmName} anything.</p> : <Amounts bill={bill} firmName={firmName} letter={letter} />}
    </section>
  );
}

function Amounts({ bill, firmName, letter }: { bill: Exclude<TaxPortalBill, { status: 'waived' }>; firmName: string; letter: boolean }): ReactElement {
  if (bill.balance_cents <= 0) {
    return (
      <p>
        <span className="font-semibold text-neutral-950">Paid, thank you.</span> Our fee was {formatCents(bill.fee_cents)}.
        {bill.overpaid_cents > 0 && ` You paid ${formatCents(bill.overpaid_cents)} extra.`}
      </p>
    );
  }
  // What already came off the fee, so the amount owed adds up.
  const soFar = [
    bill.paid_cents > 0 && `you’ve paid ${formatCents(bill.paid_cents)}`,
    bill.credit_cents > 0 && `we took off ${formatCents(bill.credit_cents)}`,
  ].filter(Boolean);
  return (
    <>
      <p className="flex flex-wrap items-baseline justify-between gap-x-4 font-semibold text-neutral-950">
        <span className="min-w-0">You owe {firmName}</span>
        <span className="text-xl font-bold tabular-nums">{formatCents(bill.balance_cents)}</span>
      </p>
      <p>
        This is our fee for {letter ? 'answering your letter' : 'preparing your return'}. It isn’t your tax.
        {bill.due_on && <strong className="font-semibold text-neutral-950"> Please pay by {plainDay(bill.due_on)}.</strong>}
      </p>
      {soFar.length > 0 && <p>The fee is {formatCents(bill.fee_cents)}, and {soFar.join(' and ')}.</p>}
      <p className="whitespace-pre-line">{bill.how_to_pay ?? `Ask ${firmName} how to pay. You can’t pay here.`}</p>
    </>
  );
}
