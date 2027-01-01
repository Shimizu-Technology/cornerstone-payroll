import { useState, type ReactElement } from 'react';
import { ChevronRight, Landmark, Search } from 'lucide-react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import type { TaxBillsState } from '@/hooks/useTaxBills';
import { formatDate } from '@/lib/display-date';
import { RETURN_TYPE_LABELS, taxReturnPath, validationMessage } from '@/lib/tax-practice';
import { formatCurrency } from '@/lib/utils';
import { taxPracticeApi, type TaxBill, type TaxReturnDetail } from '@/services/tax-practice';
import { ShowToClient } from './ShowToClient';
import { Segmented } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const PAGE = 10;
const CLOSED = new Set(['paid', 'voided', 'uncollectible', 'archived']);

type BillFilter = 'draft' | 'open' | 'all';

/** A bill's state in plain words: whether it still has to be sent comes before how much is paid. */
function billState(bill: TaxBill): { label: string; variant: 'success' | 'warning' | 'danger' | 'outline' | 'info' } {
  if (bill.status === 'draft') return { label: 'Draft, not sent', variant: 'warning' };
  if (bill.status === 'paid') return { label: 'Paid', variant: 'success' };
  if (bill.status === 'voided') return { label: 'Cancelled', variant: 'outline' };
  if (bill.status === 'uncollectible') return { label: 'Written off', variant: 'outline' };
  if (!bill.sent) return { label: 'Issued, not sent', variant: 'warning' };
  if (bill.status === 'overdue') return { label: 'Overdue', variant: 'danger' };
  return bill.status === 'partially_paid' ? { label: 'Partly paid', variant: 'info' } : { label: 'Sent', variant: 'info' };
}

/**
 * Tax bills in Invoices. They stay out of the ordinary list, totals and
 * reports on purpose, so this list is the one place that finds them.
 */
export function TaxBillsCard({ state, onOpen, disabled }: { state: TaxBillsState; onOpen: (bill: TaxBill) => void; disabled?: boolean }): ReactElement {
  const { bills, truncated, failed, reload } = state;
  const [filter, setFilter] = useState<BillFilter>('open');
  const [search, setSearch] = useState('');
  const [limit, setLimit] = useState(PAGE);
  const needle = search.trim().toLowerCase();
  const matching = (bills ?? []).filter((bill) =>
    (filter === 'all' || (filter === 'draft' ? bill.status === 'draft' : !CLOSED.has(bill.status)))
    && (!needle || [bill.invoice_number, bill.recipient_name, bill.tax_return?.client_name].some((value) => value?.toLowerCase().includes(needle))));
  const shown = matching.slice(0, limit);

  return (
    <Card>
      <CardContent className="p-0">
        <section aria-labelledby="tax-bills-title">
          <div className="space-y-3 border-b border-neutral-200 p-4">
            <div>
              <h2 id="tax-bills-title" className="flex items-center gap-2 font-semibold text-neutral-950"><Landmark aria-hidden="true" className="h-4 w-4 text-primary-700" />Tax bills</h2>
              <p className="mt-1 text-sm text-neutral-600">Bills made from tax returns. They’re kept apart from the invoices and totals on this page. Open one to send it or record a payment.</p>
            </div>
            {bills && bills.length > 0 && (
              <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                <Segmented<BillFilter>
                  label="Which tax bills" hideLabel value={filter}
                  options={[{ value: 'open', label: 'To send or collect' }, { value: 'draft', label: 'Drafts' }, { value: 'all', label: 'All' }]}
                  onChange={(value) => { setFilter(value); setLimit(PAGE); }}
                />
                <div className="relative">
                  <Search aria-hidden="true" className="absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
                  <Input aria-label="Search tax bills" placeholder="Search client or number" className="pl-9 sm:w-64" value={search} onChange={(event) => { setSearch(event.target.value); setLimit(PAGE); }} />
                </div>
              </div>
            )}
          </div>
          {failed && (
            <Alert tone="error" className="m-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <span>The tax bills couldn’t be loaded.</span>
              <Button type="button" variant="outline" onClick={() => { void reload(); }}>Try again</Button>
            </Alert>
          )}
          {!bills && !failed && <p role="status" className="p-4 text-sm text-neutral-600">Loading tax bills…</p>}
          {bills && matching.length === 0 && (
            <p className="p-4 text-sm text-neutral-700">
              {bills.length === 0 ? 'No tax bills yet. Make one on a tax return, under Fees and payments.' : 'No tax bills match. Try All.'}
            </p>
          )}
          {shown.length > 0 && (
            <ul aria-label="Tax bills" className="divide-y divide-neutral-100">
              {shown.map((bill) => {
                const status = billState(bill);
                return (
                  <li key={bill.invoice_id}>
                    <button
                      type="button" disabled={disabled} onClick={() => onOpen(bill)}
                      className="flex w-full items-center gap-3 px-4 py-3.5 text-left transition-colors hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 disabled:opacity-60"
                    >
                      <span className="min-w-0 flex-1">
                        <span className="flex flex-wrap items-center gap-2">
                          <span className="break-words font-semibold text-neutral-950">{bill.tax_return?.client_name ?? bill.recipient_name ?? 'Tax client'}</span>
                          <Badge variant={status.variant}>{status.label}</Badge>
                        </span>
                        <span className="mt-0.5 block text-sm text-neutral-600">
                          {bill.tax_return ? `${bill.tax_return.tax_year} ${RETURN_TYPE_LABELS[bill.tax_return.return_type] ?? 'return'}` : 'Not linked to a return'}
                          {bill.status === 'draft' ? '' : ` · ${bill.invoice_number ?? ''}`}
                          {bill.due_date ? ` · due ${formatDate(bill.due_date)}` : ''}
                        </span>
                      </span>
                      <span className="shrink-0 text-right">
                        <span className="block font-semibold tabular-nums text-neutral-950">{formatCurrency(bill.balance_due)}</span>
                        <span className="block text-xs text-neutral-600">{Number(bill.balance_due) > 0 ? `owed of ${formatCurrency(bill.total)}` : 'nothing owed'}</span>
                      </span>
                      <ChevronRight aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-400" />
                    </button>
                  </li>
                );
              })}
            </ul>
          )}
          {matching.length > shown.length && (
            <div className="border-t border-neutral-100 p-3 text-center">
              <Button type="button" variant="ghost" onClick={() => setLimit((value) => value + 25)}>Show more ({matching.length - shown.length} left)</Button>
            </div>
          )}
          {truncated && <p className="border-t border-neutral-100 px-4 py-3 text-xs text-neutral-600">Only the newest 1,000 tax bills are listed. Older ones open from their return.</p>}
        </section>
      </CardContent>
    </Card>
  );
}

/** What to do next with an open tax bill, a way back to its return, and the offer to show it to the client once it's issued. */
export function TaxBillNextSteps({ status, sent, taxReturn, returnId, onShared }: {
  status: string;
  sent: boolean;
  taxReturn?: TaxBill['tax_return'];
  returnId?: number;
  onShared: () => void;
}): ReactElement {
  const draft = status === 'draft';
  const closed = CLOSED.has(status);
  return (
    <div className="space-y-3">
      <Alert tone="info">
        <p className="font-semibold text-neutral-950">
          {draft ? 'Next: issue this bill' : closed ? 'This is a tax bill' : sent ? 'This bill is sent' : 'Next: send this bill'}
        </p>
        <p className="mt-0.5 text-neutral-800">
          {draft
            ? 'Issuing gives it a number and makes the PDF. Then you download the PDF and send it to the client yourself.'
            : closed
              ? 'It’s kept apart from the other invoices and totals.'
              : sent
                ? 'When the client pays, choose Record payment.'
                : 'Choose Download original, email or hand the PDF to the client, then choose Mark as sent.'}
        </p>
        {returnId && (
          <p className="mt-2">
            <Link to={taxReturnPath(returnId, 'fees')} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">
              {taxReturn ? `Back to ${taxReturn.client_name}’s ${taxReturn.tax_year} return` : 'Back to the tax return'}
            </Link>
          </p>
        )}
      </Alert>
      {taxReturn && !taxReturn.bill_shared && !draft && !closed && (
        <ShareInvoiceBillOffer key={taxReturn.id} returnId={taxReturn.id} portalVisible={taxReturn.portal_visible} onShared={onShared} />
      )}
    </div>
  );
}

function ShareInvoiceBillOffer({ returnId, portalVisible, onShared }: {
  returnId: number; portalVisible: boolean; onShared: (saved: TaxReturnDetail) => void;
}): ReactElement {
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [shared, setShared] = useState(false);
  if (shared) return <Alert tone="success">The client can now see this bill in their portal.</Alert>;
  return (
    <ShowToClient
      thing="bill" returnShown={portalVisible} busy={busy} failure={failure}
      onShow={() => {
        void run(async () => {
          setFailure(undefined);
          try {
            const saved = await taxPracticeApi.updateReturn(returnId, { bill_shared: true, portal_visible: true });
            setShared(true);
            onShared(saved);
          } catch (error) {
            setFailure(validationMessage(error, 'The bill couldn’t be shown to the client.'));
          }
        });
      }}
    />
  );
}
