import { useEffect, useState } from 'react';
import { CalendarClock, ChevronDown } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { formatDate, formatDateRange, shortDate } from '@/lib/display-date';
import { formatCurrency } from '@/lib/utils';
import { getRemittanceEstimates, type RemittanceEstimateRow, type RemittanceEstimates } from '@/services/remittance-estimates';

const REVIEW_TEXT: Record<string, string> = {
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
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    void getRemittanceEstimates(companyId, controller.signal).then(result => {
      if (controller.signal.aborted) return;
      setData(result);
      setFailed(false);
    }).catch(() => {
      if (!controller.signal.aborted) setFailed(true);
    });
    return () => controller.abort();
  }, [companyId, revision, attempt]);

  if (!data) return null;

  const { coverage, rows, uncovered_deductions } = data;
  return (
    <details className="group border-b border-neutral-200 bg-neutral-50">
      <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 px-4 py-3 font-semibold text-neutral-950 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary-600 sm:px-6 [&::-webkit-details-marker]:hidden">
        <CalendarClock aria-hidden="true" className="h-4 w-4 text-primary-700" />
        Due-date estimates
        <ChevronDown aria-hidden="true" className="ml-auto h-4 w-4 group-open:rotate-180" />
      </summary>
      {failed ? (
        <div className="space-y-2 px-4 pb-4 sm:px-6">
          <p role="status" className="text-sm text-neutral-700">Due-date estimates could not be refreshed.</p>
          <Button variant="outline" size="sm" onClick={() => setAttempt(value => value + 1)}>Retry estimates</Button>
        </div>
      ) : (
        <div className="space-y-4 px-4 pb-4 text-sm text-neutral-700 sm:px-6 sm:pb-6">
          <p>Liability postings cover {coverage.covered} of {coverage.total} committed periods.
            {' '}{coverage.reversed_only} reversed only · {coverage.no_liability_expected} no liability expected · {coverage.missing} missing.
            {coverage.missing > 0 && <> <a className="font-medium text-primary-800 underline"
              href="https://github.com/Shimizu-Technology/cornerstone-payroll/blob/main/docs/PHASE_1A_PAYROLL_LIABILITY_FOUNDATION_2026-07-13.md#historical-payroll">Liability backfill procedure</a></>}
          </p>
          {uncovered_deductions.length > 0 && (
            <div>
              <h3 className="font-semibold text-neutral-950">Deductions not tracked here</h3>
              <ul className="mt-1 list-disc space-y-1 pl-5">
                {uncovered_deductions.map(({ label, amount }) => (
                  <li className="break-words" key={label}>{label} · {formatCurrency(amount)}</li>
                ))}
              </ul>
            </div>
          )}
          {rows.length === 0 ? <p>No liability rows to review.</p> : (
            <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
              {rows.map(row => <EstimateRow key={JSON.stringify([row.pay_period_id, row.authority])} row={row} />)}
            </ul>
          )}
        </div>
      )}
    </details>
  );
}

function EstimateRow({ row }: { row: RemittanceEstimateRow }) {
  const hasFlag = (flag: string) => row.flags.includes(flag);
  const wageEvidence = row.wage_delivery;
  const payment = row.remittance;
  const estimate = row.estimated_latest_on;
  return (
    <li className="grid gap-2 p-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,2fr)] lg:gap-6">
      <div className="min-w-0">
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
            {hasFlag('wage_delivery_after_scheduled_payday') ? ', after the scheduled payday. Review with Dafne.' : '.'}</p>
        ) : <p>Delivery date unverified.</p>}
        {hasFlag('wage_delivery_after_wage_due_on') && <p>Wages were delivered after the wage-due date. Review with Dafne.</p>}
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
      </div>
    </li>
  );
}
