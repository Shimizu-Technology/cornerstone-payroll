import { Link } from 'react-router';
import { anyCorrectablePaycheck } from '@/lib/correctablePaycheck';

import { Card } from '@/components/ui/card';
import { REOPEN_UNPAID_LABEL, voidRunLabel } from '@/components/payroll/correctionLabels';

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
  const fixesOnePerson = isCommitted && !isVoided && regularRun && !!companyId && anyCorrectablePaycheck(payPeriod, employeeItems);
  const replacesCheck = employeeItems.some(item => !!item.check_number && !item.voided);
  const redoes = isCommitted && !isVoided && regularRun;
  // One plain line for each button shown here (can_void shows Reopen and
  // Void) or on Results (Correct). Which is possible is the preflight's to
  // say, so nothing here promises or rules one out.
  const buttonLines = redoes ? [
    ...(payPeriod.can_void ? [`${REOPEN_UNPAID_LABEL}: change this payroll before it’s paid.`, `${voidRunLabel(payPeriod.correction_status === 'correction')}: cancel this whole payroll.`] : []),
    ...(fixesOnePerson ? ['Correct, on Results: fix just one person’s pay.'] : []),
  ] : [];
  const redoText = !redoes ? null
    : [
      payPeriod.can_void ? null : 'To redo the whole payroll, ask an admin to void it and start a correction run.',
      buttonLines.length ? 'The app checks what’s been paid first and tells you if one isn’t possible.' : null,
    ].filter(Boolean).join(' ');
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
                    when it isn’t. The preview shows what changes and how it’s paid.
                  </p>
                  {replacesCheck && <p className="mt-1">For an uncashed paper check with the wrong amount, choose <strong>Replace check</strong> the same way. A lost, stolen or damaged check with the right amount goes to <Link className="font-semibold text-primary-800 underline" to={payRunPath(companyId, payRunId, 'checks', { returnTo })}>Lost check on the Paychecks tab</Link>.</p>}
                  <Link className="mt-2 inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={resultsPath}>Go to Results</Link>
                </div>
              )}
              {buttonLines.length > 0 && <ul className="space-y-1 text-sm text-neutral-700" aria-label="What each button is for">
                {buttonLines.map(line => <li key={line}>{line}</li>)}
              </ul>}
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
