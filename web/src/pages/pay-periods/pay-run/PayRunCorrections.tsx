import { Link } from 'react-router';

import { Card } from '@/components/ui/card';

import { CorrectionPanel } from '@/components/payroll/CorrectionPanel';
import { payRunPath } from '@/lib/routes';

import type { PayRunSectionProps } from './usePayRunController';

export function PayRunCorrections({
  commitRouteGenerationRef,
  correctionRouteGeneration,
  isCommitted,
  isCorrection,
  isVoided,
  loadPayPeriod,
  payPeriod,
  payRunId,
  returnTo,
  setCheckPrintRefreshToken,
  setPayPeriod,
  setPayrollItems
}: PayRunSectionProps<'corrections'>) {
  // One person's pay is fixed from their row in Results; this section only
  // voids and redoes the whole payroll. Say only what can be done here.
  const companyId = payPeriod.company_id;
  const regularRun = payPeriod.cycle !== 'supplemental';
  // Results offers Correct and Replace check on employees' rows, never on a contractor's.
  const employeeItems = (payPeriod.payroll_items ?? []).filter(item => item.employment_type !== 'contractor');
  const fixesOnePerson = isCommitted && !isVoided && regularRun && !!payPeriod.can_issue_corrective_paycheck && !!companyId && employeeItems.length > 0;
  const replacesCheck = employeeItems.some(item => !!item.check_number && !item.voided);
  // can_void is the server's flag for both Reopen unpaid payroll and Void
  // below. Neither is promised: each checks the payments when it opens and
  // says why if it can't go ahead. So say what each is for, in order.
  const redoText = !isCommitted || isVoided || !regularRun ? null
    : payPeriod.can_void ? [
      'If nobody has been paid yet, use Reopen unpaid payroll below. The app checks every payment first and tells you if it can’t be reopened. Reopening makes a new draft with the same people and hours and keeps this payroll in history.',
      fixesOnePerson
        ? 'If money has already gone out, use Fix one person’s pay above for one person, or for the whole payroll use Void This Pay Period and then a correction run. Voiding checks the payments first too.'
        : 'If money has already gone out, use Void This Pay Period and then a correction run. Voiding checks the payments first too.',
    ].join(' ')
      : 'To redo the whole payroll, ask an admin. They can check whether it can be reopened, or void it and start a correction run.';
  const resultsPath = companyId ? `${payRunPath(companyId, payRunId, 'work', { returnTo })}#payroll-results` : '';
  return (<>
{(isCommitted || isVoided || isCorrection) && (
          <Card>
            <div className="space-y-3 border-b p-4">
              <h3 className="font-semibold text-neutral-900">Payroll corrections</h3>
              {fixesOnePerson && (
                <div className="rounded-lg border border-primary-100 bg-primary-50 p-3 text-sm text-primary-950">
                  <p className="font-semibold">Fix one person’s pay</p>
                  <p className="mt-1">
                    If someone was paid wrong, for example 10 hours short, go to Results and choose <strong>Correct</strong> for that person. It’s
                    a button on their row when tax detail is shown, or in the <span aria-hidden="true">⋯</span> menu on their row (“More actions”)
                    when it isn’t. That pays the difference on a separate check and leaves this payroll as it is.
                  </p>
                  {replacesCheck && <p className="mt-1">For an uncashed paper check with the wrong amount, choose <strong>Replace check</strong> the same way. A lost, stolen or damaged check with the right amount goes to <Link className="font-semibold text-primary-800 underline" to={payRunPath(companyId, payRunId, 'checks', { returnTo })}>Lost check on the Paychecks tab</Link>.</p>}
                  <Link className="mt-2 inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={resultsPath}>Go to Results</Link>
                </div>
              )}
              <p className="text-sm text-neutral-600">
                {redoText
                  ? `${redoText} Earlier corrections are listed here too.`
                  : 'Earlier corrections, and the correction run for this payroll, are listed here.'}
              </p>
            </div>
            <div className="p-4">
              <CorrectionPanel
                payPeriod={payPeriod}
                returnTo={returnTo}
                onPayPeriodChange={(updated) => {
                  if (updated.id !== payRunId || updated.company_id !== payPeriod.company_id ||
                      correctionRouteGeneration !== commitRouteGenerationRef.current) return;
                  setPayPeriod(current => current?.id === updated.id ? {
                    ...current, ...updated, payroll_items: updated.payroll_items ?? current.payroll_items,
                  } : current);
                  if (updated.payroll_items) setPayrollItems(updated.payroll_items);
                  setCheckPrintRefreshToken(token => token + 1);
                  void loadPayPeriod(updated.id, true);
                }}
              />
            </div>
          </Card>
        )}
  </>);
}
