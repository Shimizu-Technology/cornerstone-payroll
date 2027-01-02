import { useState, type ReactElement, type ReactNode } from 'react';
import { Download } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { clientReportsApi } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import type { ClientPayrollTotals, PayrollItem } from '@/types';

// Every amount here comes from the server (PayrollRunTotals, the numbers the
// commit receipt records). This card only shows them; it adds nothing up.

function money(value: string | number | null | undefined): string {
  return formatCurrency(Number(value ?? 0));
}

function nonzero(value: string | number | null | undefined): boolean {
  return Number(value ?? 0) !== 0;
}

function people(count: number): string {
  return `${count} ${count === 1 ? 'person' : 'people'}`;
}

function Row({ label, value, note, strong }: { label: string; value: string; note?: ReactNode; strong?: boolean }): ReactElement {
  return (
    <div className={`flex flex-col gap-0.5 py-3 sm:flex-row sm:items-baseline sm:justify-between sm:gap-6 ${strong ? 'border-t-2 border-neutral-900' : 'border-t border-neutral-200'}`}>
      <dt className={`text-sm ${strong ? 'font-semibold text-neutral-950' : 'text-neutral-700'}`}>
        {label}
        {note && <span className="mt-0.5 block text-xs font-normal text-neutral-600">{note}</span>}
      </dt>
      <dd className={`tabular-nums ${strong ? 'text-xl font-semibold text-neutral-950' : 'text-base font-medium text-neutral-900'}`}>{value}</dd>
    </div>
  );
}

export function ClientPayrollTotalsCard({ totals, items, payPeriodId, companyId, payDate, canDownload }: {
  totals: ClientPayrollTotals;
  items: PayrollItem[];
  payPeriodId: number;
  companyId: number;
  payDate: string;
  canDownload: boolean;
}): ReactElement {
  const [downloading, setDownloading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const noPay = items.filter(item => item.payment_method === 'none').map(item => item.employee_name).filter(Boolean);

  const download = async (): Promise<void> => {
    setDownloading(true);
    setError(null);
    try {
      const file = await clientReportsApi.payrollRegisterPdf(payPeriodId, companyId);
      const url = URL.createObjectURL(file.blob);
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = file.filename || `Payroll_${payDate}.pdf`;
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      window.setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch {
      setError('Could not download this payroll. Try again.');
    } finally {
      setDownloading(false);
    }
  };

  return (
    <Card>
      <CardContent className="space-y-6 p-4 sm:p-6">
        <div className="grid gap-8 lg:grid-cols-2">
          <section aria-labelledby="payroll-cost-heading">
            <h2 id="payroll-cost-heading" className="text-lg font-semibold text-neutral-950">What this payroll costs</h2>
            <dl className="mt-2">
              <Row label="Pay before taxes" value={money(totals.gross_pay)}
                note={nonzero(totals.reported_tips) ? `Includes ${money(totals.reported_tips)} in tips` : undefined} />
              {nonzero(totals.non_taxable_pay) && <Row label="Other pay, not taxed" value={money(totals.non_taxable_pay)} />}
              <Row label="Employer Social Security and Medicare" value={money(totals.employer_taxes)}
                note="Your business’s own share. It’s on top of what comes out of paychecks." />
              {nonzero(totals.employer_contributions) && <Row label="Employer contributions" value={money(totals.employer_contributions)} note="Retirement match and benefits the business pays" />}
              <Row label="Total payroll cost" value={money(totals.total_payroll_cost)} strong />
            </dl>
          </section>

          <section aria-labelledby="payroll-staff-heading">
            <h2 id="payroll-staff-heading" className="text-lg font-semibold text-neutral-950">What goes to staff</h2>
            <dl className="mt-2">
              <Row label="Paper checks" value={money(totals.check_disbursement_total)} note={people(totals.check_count)} />
              <Row label="Bank deposits" value={money(totals.direct_deposit_disbursement_total)} note={people(totals.direct_deposit_count)} />
              {totals.no_pay_count > 0 && (
                <Row label="No pay this time" value={people(totals.no_pay_count)} note={noPay.length ? noPay.join(', ') : undefined} />
              )}
              {nonzero(totals.non_disbursed_adjustment) && <Row label="Correction not paid out" value={money(totals.non_disbursed_adjustment)} />}
              <Row label="Take-home pay" value={money(totals.net_pay)} note={`${people(totals.paycheck_count)}. What they get after taxes and deductions.`} strong />
            </dl>
            {nonzero(totals.tips_paid_out) && (
              <div className="mt-4 rounded-lg bg-neutral-100 p-4 text-sm text-neutral-800">
                <p className="flex flex-wrap items-baseline justify-between gap-x-4 font-semibold text-neutral-950">
                  <span>Tips already paid in cash</span><span className="tabular-nums">{money(totals.tips_paid_out)}</span>
                </p>
                <p className="mt-1">Staff already have this cash. It counts in pay before taxes and is taxed, but it isn’t in the checks or deposits above.</p>
              </div>
            )}
          </section>
        </div>

        {canDownload && (
          <div className="flex flex-col gap-2 border-t border-neutral-200 pt-4 sm:flex-row sm:items-center sm:justify-between">
            <p className="text-sm text-neutral-700">The official payroll record: everyone’s pay, taxes and deductions.</p>
            <Button variant="outline" className="min-h-11" disabled={downloading} onClick={() => void download()}>
              <Download className="mr-2 h-4 w-4" aria-hidden="true" />{downloading ? 'Downloading…' : 'Download this payroll'}
            </Button>
          </div>
        )}
        {error && <ActionFeedback tone="error" message={error} />}
      </CardContent>
    </Card>
  );
}
