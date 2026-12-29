import type { ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { Card, CardContent } from '@/components/ui/card';
import { Skeleton } from '@/components/ui/skeleton';
import type { AnnualPayrollSummaryRow } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import { useFirmName } from '@/hooks/useFirmName';
import { clientUnconfirmedEmployerNote } from '@/lib/annual-payroll-notes';
import { formatDate } from '@/lib/display-date';

/** The home page's "This year's payroll cost" links here. */
export const YEAR_COST_ANCHOR = 'this-years-payroll-cost';
export const ANNUAL_TOTALS_ANCHOR = 'annual-payroll-totals';

/**
 * The first thing in Reports: the annual summary's row for this year (the
 * server's payroll clock picks the year), the same number the home page shows.
 * It only shows the server's figure; it adds nothing up.
 */
export function ClientYearPayrollCost({ years, currentYear, failed }: {
  years: AnnualPayrollSummaryRow[] | null;
  currentYear: number;
  failed: boolean;
}): ReactElement {
  const row = years?.find(candidate => candidate.year === currentYear) ?? null;
  const earlierRecords = row ? row.quickbooks_record_count + row.adjustment_count > 0 : false;
  const leftOut = row?.excluded_unlinked_paycheck_count ?? 0;
  const unconfirmed = row?.unconfirmed_employer_paycheck_count ?? 0;
  const firm = useFirmName();
  const { search } = useLocation();
  // No earlier records for the year: a part-year total says where it starts.
  const onlyHere = Boolean(row && row.cornerstone_payroll_count > 0 && !earlierRecords);
  // Where the total starts: when the pay schedule tells the client's first
  // payday of the year, say so only if the first one counted came later;
  // without that, always name the first payday counted.
  const firstCounted = onlyHere ? row?.first_cornerstone_pay_date ?? null : null;
  const firstScheduled = row?.first_scheduled_pay_date ?? null;
  const startNote = !firstCounted ? null
    : firstScheduled
      ? firstCounted > firstScheduled
        ? `This counts only payroll ${firm} ran here, starting with the ${formatDate(firstCounted)} payday. Earlier ${currentYear} paydays aren’t included.`
        : null
      : `Counts paydays from ${formatDate(firstCounted)}.`;
  const paydays = !row ? 'No finished paydays yet this year'
    : row.payroll_count > 0 ? `${row.payroll_count} ${row.payroll_count === 1 ? 'payday' : 'paydays'}`
      : earlierRecords ? 'From earlier payroll records' : 'No finished paydays yet this year';

  return (
    <Card id={YEAR_COST_ANCHOR} className="scroll-mt-24">
      <CardContent className="space-y-3 p-4 sm:p-6">
        <h2 className="text-lg font-semibold text-neutral-950">This year&apos;s payroll cost</h2>
        {years ? (
          <>
            <p className="text-3xl font-semibold tracking-tight text-neutral-950 tabular-nums sm:text-4xl">{formatCurrency(row?.total_payroll_cost ?? 0)}</p>
            <p className="text-sm text-neutral-600">
              {currentYear} · {paydays}
            </p>
            {startNote && (
              <p className="max-w-3xl text-sm font-medium leading-6 text-neutral-800">{startNote}</p>
            )}
            {unconfirmed > 0 && (
              <p className="max-w-3xl text-sm font-medium leading-6 text-amber-800">
                {clientUnconfirmedEmployerNote(unconfirmed, firm)}
              </p>
            )}
            <p className="max-w-3xl text-sm leading-6 text-neutral-700">
              What the business paid for payroll: pay before taxes, untaxed pay like reimbursements, the business&apos;s share of Social Security and Medicare, and what it put toward benefits like a retirement match.
              {earlierRecords && ' For paydays from your earlier payroll records, it uses the total cost those records show.'}
            </p>
            {leftOut > 0 && (
              <p className="max-w-3xl text-sm leading-6 text-neutral-700">
                It leaves out {leftOut === 1 ? '1 earlier paycheck' : `${leftOut} earlier paychecks`} not matched to a person. See every year for {leftOut === 1 ? 'it' : 'them'}.
              </p>
            )}
            {/* A router link: a plain #link gives the section the page's own history key, so Back would stay at the section. */}
            <Link to={{ search, hash: ANNUAL_TOTALS_ANCHOR }} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-2">See every year</Link>
          </>
        ) : failed ? (
          <p role="alert" className="text-sm text-neutral-700">This figure didn&apos;t load. Reload the page to try again.</p>
        ) : (
          <div aria-hidden="true">
            <Skeleton className="h-10 w-40" />
            <Skeleton className="mt-3 h-4 w-64" />
          </div>
        )}
      </CardContent>
    </Card>
  );
}
