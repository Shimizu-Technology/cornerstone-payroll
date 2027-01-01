import { Info } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { NOT_RECONCILABLE, OBLIGATION_STATUS, OUTSIDE_APP, PAYMENT_STATUS } from './paymentStatus';

/** The page's one plain-words key to its status words, closed until opened. */
export function PaymentStatusLegend() {
  return (
    <details className="group rounded-xl border border-neutral-200 bg-white text-sm">
      <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 px-4 font-semibold text-neutral-800 [&::-webkit-details-marker]:hidden">
        <Info className="h-4 w-4 shrink-0 text-neutral-500" aria-hidden="true" />
        What the statuses mean
        <span className="ml-auto text-xs font-medium text-neutral-500 group-open:hidden">Show</span>
        <span className="ml-auto hidden text-xs font-medium text-neutral-500 group-open:inline">Hide</span>
      </summary>
      <div className="grid gap-6 border-t border-neutral-200 p-4 md:grid-cols-2">
        <section aria-label="Payments and checks">
          <h3 className="text-xs font-semibold text-neutral-600">Payments and checks</h3>
          <dl className="mt-2 space-y-2">
            {Object.values(PAYMENT_STATUS).map((status) => (
              <div key={status.label} className="grid grid-cols-[9.5rem_minmax(0,1fr)] items-start gap-2">
                <dt><Badge variant={status.tone}>{status.label}</Badge></dt>
                <dd className="text-neutral-700">{status.meaning}</dd>
              </div>
            ))}
            <div className="grid grid-cols-[9.5rem_minmax(0,1fr)] items-start gap-2">
              <dt><Badge variant="outline" wrap>{OUTSIDE_APP.label}</Badge></dt>
              <dd className="text-neutral-700">{OUTSIDE_APP.meaning}</dd>
            </div>
            <div className="grid grid-cols-[9.5rem_minmax(0,1fr)] items-start gap-2">
              <dt><Badge variant="outline" wrap>No check number</Badge></dt>
              <dd className="text-neutral-700">{NOT_RECONCILABLE}. A past check recorded as paid without its number. It isn’t counted as outstanding.</dd>
            </div>
          </dl>
        </section>
        <section aria-label="Taxes owed">
          <h3 className="text-xs font-semibold text-neutral-600">Taxes owed</h3>
          <dl className="mt-2 space-y-2">
            {Object.values(OBLIGATION_STATUS).map((status) => (
              <div key={status.label} className="grid grid-cols-[9.5rem_minmax(0,1fr)] items-start gap-2">
                <dt><Badge variant={status.tone}>{status.label}</Badge></dt>
                <dd className="text-neutral-700">{status.meaning}</dd>
              </div>
            ))}
          </dl>
        </section>
      </div>
    </details>
  );
}
