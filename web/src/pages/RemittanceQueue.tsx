import { useEffect, useState } from 'react';
import { Link, useNavigate } from 'react-router';
import { Header } from '@/components/layout/Header';
import { EstimateRow } from '@/components/payroll/RemittanceEstimatePanel';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { formatCurrency } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { remittanceCountLabels, remittanceQueueApi, type Form500Comparison, type RemittanceQueuePage } from '@/services/remittance-queue';
import { useCompany } from '@/contexts/CompanyContext';

const comparisonText: Record<Form500Comparison['state'], string> = {
  form_500_higher: 'Form 500 shows more paid than Payroll.',
  payroll_higher: 'Payroll shows more paid than Form 500.',
  matches: 'The recorded payment amounts match.',
  form_500_amount_unknown: 'Form 500 has no recorded payment amount.',
  payroll_only: 'Payroll has a payment record and Form 500 has none.',
  no_payment_record: 'Neither source shows a payment record.',
};

export function RemittanceQueue() {
  const { activeOrganizationId } = useCompany();
  return <RemittanceQueueView key={activeOrganizationId} />;
}

function RemittanceQueueView() {
  const { switchCompany } = useCompany();
  const navigate = useNavigate();
  const [page, setPage] = useState<RemittanceQueuePage | null>(null);
  const [cursorStack, setCursorStack] = useState<(string | null)[]>([null]);
  const [revision, setRevision] = useState(0);
  const [busy, setBusy] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [unavailable, setUnavailable] = useState(false);
  const cursor = cursorStack.at(-1) ?? null;

  useEffect(() => {
    const controller = new AbortController();
    void remittanceQueueApi.page(cursor, controller.signal).then(
      data => {
        if (controller.signal.aborted) return;
        setPage(data);
        setBusy(false);
      },
      failure => {
        if (controller.signal.aborted) return;
        setPage(null);
        setBusy(false);
        if (failure instanceof ApiError && [403, 404].includes(failure.status)) setUnavailable(true);
        else setError('Could not load withheld money. Refresh to try again.');
      },
    );
    return () => controller.abort();
  }, [cursor, revision]);

  const load = (cursors: (string | null)[]) => {
    setBusy(true);
    setError(null);
    setUnavailable(false);
    setCursorStack(cursors);
    setRevision(current => current + 1);
  };

  if (unavailable) return <div className="space-y-4 p-6">
    <p>This view is unavailable for your accessible clients.</p>
    <Link className="text-sm font-semibold text-primary-800 underline underline-offset-4" to="/app/client-inbox">Back to Client Inbox</Link>
  </div>;

  const nextCursor = page?.meta.next_cursor;
  return <>
    <Header contextLabel="Workspace" contextValue="Client Inbox" title="Withheld money"
      description="Open obligations and the last 90 days for eligible live clients." />
    <div className="space-y-5 p-4 sm:p-6 lg:p-8" aria-busy={busy}>
      <div className="flex flex-wrap items-center justify-between gap-3">
        <Link className="text-sm font-semibold text-primary-800 underline underline-offset-4" to="/app/client-inbox">Back to Client Inbox</Link>
        <Button variant="outline" disabled={busy} onClick={() => load([null])}>Refresh</Button>
      </div>
      {busy && <p role="status">Loading withheld money…</p>}
      {error && <p role="alert" className="rounded-lg border border-danger-200 bg-danger-50 p-4 text-danger-900">{error}</p>}
      {page && !busy && <>
        {page.meta.tax_dates_timed_out && <p role="status">Tax deposit dates took too long to load. Refresh to try again.</p>}
        <dl aria-label="Remittance counts" className="grid grid-cols-2 gap-3 md:grid-cols-4">
          {Object.entries(remittanceCountLabels).map(([key, label]) => {
            const count = page.counts[key as keyof typeof remittanceCountLabels];
            return count === undefined ? null : <div className="rounded-lg border border-neutral-200 bg-white p-3" key={key}>
              <dt className="text-sm text-neutral-700">{label}</dt>
              <dd className={`mt-1 text-xl font-semibold tabular-nums ${key === 'confirmed_overdue' && count ? 'text-danger-800' : 'text-neutral-950'}`}>{count}</dd>
            </div>;
          })}
        </dl>
        {page.coverage.length > 0 && (
          <details className="rounded-lg border border-neutral-200 bg-white p-4 text-sm text-neutral-700">
            <summary className="cursor-pointer font-semibold text-neutral-950">Posting coverage by client</summary>
            <ul className="mt-3 divide-y divide-neutral-200">
              {[...page.coverage].sort((a, b) => a.company_name.localeCompare(b.company_name)).map(company => (
                <li key={company.company_id} className="py-2">
                  <strong className="block break-words">{company.company_name}</strong>
                  {company.covered} of {company.total} committed periods covered · {company.reversed_only} reversed only · {company.no_liability_expected} no liability expected · {company.missing} missing
                </li>
              ))}
            </ul>
          </details>
        )}
        {page.data.length ? (
          <ul aria-label="Withheld obligations" className="divide-y divide-neutral-200 rounded-xl border border-neutral-200 bg-white text-sm text-neutral-700">
            {page.data.map(row => (
              <EstimateRow key={JSON.stringify([row.pay_period_id, row.authority])} row={row} showTypedDate
                context={<button type="button" className="mb-1 block break-words text-left font-semibold text-primary-800 underline underline-offset-2"
                  onClick={() => { if (switchCompany(row.company_id)) navigate('/checks-payments'); }}>{row.company_name}</button>}>
                {row.status === 'overdue' && (row.firm_date_from_draft_drt
                  ? <Badge className="bg-warning-100 text-warning-900">Draft date passed</Badge>
                  : <Badge className="bg-danger-100 text-danger-800">Confirmed overdue</Badge>)}
                <p>{formatCurrency(row.paid_amount)} recorded paid · {formatCurrency(row.outstanding_amount)} balance in Payroll</p>
                {row.form_500_comparison && <Form500Details comparison={row.form_500_comparison} />}
              </EstimateRow>
            ))}
          </ul>
        ) : <p className="rounded-lg border border-neutral-200 bg-white p-5 text-neutral-700">No withheld obligations on this page.</p>}
        {(cursorStack.length > 1 || nextCursor) && (
          <nav className="flex flex-wrap items-center gap-3" aria-label="Remittance pages">
            <Button variant="outline" disabled={cursorStack.length === 1} onClick={() => load(cursorStack.slice(0, -1))}>Previous</Button>
            <span aria-live="polite">Page {cursorStack.length}</span>
            <Button variant="outline" disabled={!nextCursor} onClick={() => { if (nextCursor) load([...cursorStack, nextCursor]); }}>Next</Button>
          </nav>
        )}
      </>}
    </div>
  </>;
}

function Form500Details({ comparison }: { comparison: Form500Comparison }) {
  return <div className="mt-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
    <p className="font-semibold text-neutral-950">Form 500 payment comparison</p>
    <p>{comparison.state === 'form_500_higher' || comparison.state === 'payroll_higher' || comparison.state === 'payroll_only'
      ? <><strong>Payment mismatch. </strong>{comparisonText[comparison.state]}</> : comparisonText[comparison.state]}</p>
    <p>Payroll {formatCurrency(comparison.payroll_paid_amount)} · Form 500 {comparison.form_500_paid_amount == null ? 'amount unavailable' : formatCurrency(comparison.form_500_paid_amount)}</p>
  </div>;
}
