import type { ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import { formatDate } from '@/lib/display-date';
import { formatCents } from '@/lib/tax-practice';
import type { TaxPortalBill } from '@/services/tax-portal';

function Amount({ label, cents, strong = false }: { label: string; cents: number; strong?: boolean }): ReactElement {
  return (
    <div className={`flex items-baseline justify-between gap-4 py-2 ${strong ? 'text-lg font-bold text-neutral-950' : 'text-sm text-neutral-800'}`}>
      <dt>{label}</dt>
      <dd className="tabular-nums">{formatCents(cents)}</dd>
    </div>
  );
}

/** "Your bill" on a return, only once the firm shares it. There is no online payment. */
export function PortalBill({ bill, firmName }: { bill: TaxPortalBill; firmName: string }): ReactElement {
  return (
    <section aria-labelledby="portal-bill-title" className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 id="portal-bill-title" className="text-lg font-bold text-neutral-950">Your bill</h2>
        {bill.status !== 'waived' && bill.balance_cents <= 0 && <Badge variant="success">Paid</Badge>}
      </div>
      {bill.status === 'waived' ? (
        <p className="text-base font-semibold text-neutral-950">Nothing owed</p>
      ) : (
        <>
          <dl className="divide-y divide-neutral-200">
            <Amount label="Fee" cents={bill.fee_cents} />
            <Amount label="Paid so far" cents={bill.paid_cents} />
            {bill.credit_cents > 0 && <Amount label="Credit" cents={bill.credit_cents} />}
            <Amount label="You owe" cents={bill.balance_cents} strong />
            {bill.overpaid_cents > 0 && <Amount label="You paid extra" cents={bill.overpaid_cents} />}
          </dl>
          {bill.balance_cents > 0 && (
            <>
              {bill.due_on && <p className="text-sm font-semibold text-neutral-950">Please pay by {formatDate(bill.due_on)}</p>}
              <div className="rounded-xl bg-neutral-50 p-3">
                <h3 className="text-sm font-bold text-neutral-950">How to pay</h3>
                <p className="mt-1 whitespace-pre-line break-words text-sm leading-6 text-neutral-800">
                  {bill.how_to_pay ?? `Ask ${firmName} how to pay. You can’t pay in this portal.`}
                </p>
              </div>
            </>
          )}
        </>
      )}
    </section>
  );
}
