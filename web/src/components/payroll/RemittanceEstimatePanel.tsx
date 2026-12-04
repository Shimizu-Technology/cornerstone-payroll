import { useEffect, useState, type ReactNode } from 'react';
import { CalendarClock, ChevronDown } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { formatDate, formatDateRange, shortDate } from '@/lib/display-date';
import { formatCurrency } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { getRemittanceEstimates, type RemittanceEstimateFlag, type RemittanceEstimateReviewReason,
  type RemittanceEstimateRow, type RemittanceEstimates } from '@/services/remittance-estimates';

const REVIEW_TEXT: Record<RemittanceEstimateReviewReason, string> = {
  tax_deposits_out_of_scope: 'Tax deposit dates come later.',
  employer_only: 'Employer amounts follow plan or carrier terms and are outside §3217(b).',
  no_positive_withholding: 'There is no positive covered withholding for this recipient.',
  non_regular_run: 'Deadline needs review for this non-regular run.',
  schedule_unconfirmed: 'Deadline needs review because the pay schedule is unconfirmed.',
  possible_final_wages: 'Deadline needs review because this run may include final wages.',
  earlier_term_applies: 'An earlier term applies. Use the typed due date.',
  recipient_terms_unreviewed: 'Deadline needs review because earlier plan, carrier or order terms have not been checked.',
};

export function RemittanceEstimatePanel({ companyId, revision }: { companyId: number; revision: object }) {
  const [data, setData] = useState<RemittanceEstimates | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [open, setOpen] = useState(false);
  const [page, setPage] = useState(1);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    void getRemittanceEstimates(companyId, controller.signal, page).then(result => {
      if (controller.signal.aborted) return;
      setData(result);
      setError(null);
    }).catch((failure: unknown) => {
      if (controller.signal.aborted) return;
      setOpen(true);
      const timedOut = failure instanceof ApiError && failure.status === 503 &&
        (failure.data as { code?: string } | null | undefined)?.code === 'remittance_estimates_timeout';
      setError(timedOut ? 'Due-date estimates took too long to load. Try again.' : 'Due-date estimates could not be loaded.');
    });
    return () => controller.abort();
  }, [companyId, revision, attempt, page]);

  if (!data && !error) return null;

  return (
    <details open={open} onToggle={event => setOpen(event.currentTarget.open)} className="group border-b border-neutral-200 bg-neutral-50">
      <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 px-4 py-3 font-semibold text-neutral-950 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary-600 sm:px-6 [&::-webkit-details-marker]:hidden">
        <CalendarClock aria-hidden="true" className="h-4 w-4 text-primary-700" />
        Due-date estimates
        <ChevronDown aria-hidden="true" className="ml-auto h-4 w-4 group-open:rotate-180" />
      </summary>
      {error ? (
        <div className="space-y-2 px-4 pb-4 sm:px-6">
          <p role="status" className="text-sm text-neutral-700">{error}</p>
          <Button variant="outline" size="sm" onClick={() => setAttempt(value => value + 1)}>Retry estimates</Button>
        </div>
      ) : data && <EstimateResults data={data} loading={data.pagination.page !== page} onPage={setPage} />}
    </details>
  );
}

function EstimateResults({ data, loading, onPage }: {
  data: RemittanceEstimates;
  loading: boolean;
  onPage: (page: number) => void;
}) {
  const { coverage, rows, uncovered_deductions, pagination } = data;
  return (
    <div className="space-y-4 px-4 pb-4 text-sm text-neutral-700 sm:px-6 sm:pb-6" aria-busy={loading}>
      <p>Liability postings cover {coverage.covered} of {coverage.total} committed periods in the last six months.
        {' '}{coverage.reversed_only} reversed only · {coverage.no_liability_expected} no liability expected · {coverage.missing} missing.
        {coverage.missing > 0 && ' Ask Leon to run the liability preview for missing periods.'}
      </p>
      {uncovered_deductions.length > 0 && (
        <div>
          <h3 className="font-semibold text-neutral-950">Deductions not tracked here</h3>
          <p>Track them outside Payroll.</p>
          <ul className="mt-1 list-disc space-y-1 pl-5">
            {uncovered_deductions.map(({ label, amount, period_count }) => (
              <li className="break-words" key={label}>{label} · {formatCurrency(amount)} across {period_count} {period_count === 1 ? 'period' : 'periods'}</li>
            ))}
          </ul>
        </div>
      )}
      {rows.length === 0 ? <p>No liability rows to review on this page.</p> : (
        <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
          {rows.map(row => <EstimateRow key={JSON.stringify([row.pay_period_id, row.authority])} row={row} />)}
        </ul>
      )}
      {(pagination.page > 1 || pagination.next_page !== null) && (
        <nav className="flex flex-wrap items-center gap-2" aria-label="Estimate pages">
          <Button variant="outline" size="sm" disabled={loading || pagination.page === 1}
            onClick={() => onPage(pagination.page - 1)}>Previous</Button>
          <span aria-live="polite">Page {pagination.page}</span>
          <Button variant="outline" size="sm" disabled={loading || pagination.next_page === null}
            onClick={() => onPage(pagination.page + 1)}>Next</Button>
        </nav>
      )}
    </div>
  );
}

export function EstimateRow({ row, context, children }: { row: RemittanceEstimateRow; context?: ReactNode; children?: ReactNode }) {
  const hasFlag = (flag: RemittanceEstimateFlag) => row.flags.includes(flag);
  const wageEvidence = row.wage_delivery;
  const payment = row.remittance;
  const estimate = row.estimated_latest_on;
  return (
    <li className="grid gap-2 p-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,2fr)] lg:gap-6">
      <div className="min-w-0">
        {context}
        <h3 className="break-words font-semibold text-neutral-950">{row.authority}</h3>
        <p>{formatDateRange(row.period_start, row.period_end)}</p>
        {row.withheld_amount !== 0 && <p>{formatCurrency(row.withheld_amount)} employee withheld</p>}
        {row.employer_amount !== 0 && <p>{formatCurrency(row.employer_amount)} employer contribution</p>}
      </div>
      <div className="space-y-1">
        {estimate && <>
          <p className="font-semibold text-neutral-950">Estimated latest date {formatDate(estimate)}</p>
          <p>{row.basis_label} ({shortDate(row.wage_due_on)}). Applies to regular wages under Guam §3217(b).</p>
          {row.scheduled_payday !== row.wage_due_on && <p>The scheduled {shortDate(row.scheduled_payday)} payday is later than §3201 allows.</p>}
        </>}
        {row.review_reasons.map(reason => <p key={reason}>{REVIEW_TEXT[reason]}</p>)}
        {wageEvidence.date ? (
          <p>Wages delivered {shortDate(wageEvidence.date)} ({wageEvidence.state})
            {hasFlag('wage_delivery_after_scheduled_payday') ? ', after the scheduled payday. Review with Cornerstone’s payroll lead.' : '.'}</p>
        ) : hasFlag('delivery_date_unverified') && <p>Delivery date unverified.</p>}
        {hasFlag('wage_delivery_after_wage_due_on') && <p>Wages were delivered after the wage-due date. Review with Cornerstone’s payroll lead.</p>}
        {hasFlag('pay_date_after_scheduled_payday') && (
          <p>Pay date {shortDate(row.pay_date)} is after the scheduled {shortDate(row.scheduled_payday)} payday.</p>
        )}
        {payment.date ? (
          <p>Paid {shortDate(payment.date)} ({payment.state})
            {hasFlag('paid_after_estimate') && `, after the estimated ${shortDate(estimate)}`}
            {hasFlag('paid_by_estimate') && `, by the estimated ${shortDate(estimate)}`}.</p>
        ) : hasFlag('payment_date_unverified') && <>
          <p>Payment date unverified.</p>
          {hasFlag('no_payment_recorded') && !hasFlag('estimate_passed_no_record') && <p>No payment recorded in Payroll.</p>}
        </>}
        {hasFlag('estimate_passed_no_record') && (
          <p>Estimated date passed. Payroll has no payment record for some or all of the withheld amount. Money may have gone out outside Payroll.</p>
        )}
        {hasFlag('typed_date_later') && <p>Your typed due date ({shortDate(row.typed_due_on)}) is later than the estimate.</p>}
        {children}
      </div>
    </li>
  );
}
