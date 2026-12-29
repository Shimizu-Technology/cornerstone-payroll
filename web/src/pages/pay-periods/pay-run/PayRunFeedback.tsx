

import { Alert } from '@/components/ui/alert';

import { PayrollCalculationIssues } from '@/components/payroll/PayrollCalculationIssues';

import { Button } from '@/components/ui/button';

import type { PayRunSectionProps } from './usePayRunController';
import { NewHireDocumentLinks } from './NewHireDocumentsNotice';
import { payRunErrorHasDetail } from './payRunFeedbackDetail';

export function PayRunFeedback({
  calculationFailures,
  calendarRefreshError,
  companyId,
  currentPath,
  documentBlockedEmployees,
  employees,
  error,
  payPeriod,
  payrollItems,
  processing,
  reloadSavedSourceImport,
  savedImportReloadRequired,
  timeTrackingImportOpen,
  worksheetRefreshWarning
}: PayRunSectionProps<'feedback'>) {
  return (<>
{/* Every failure is a toast (usePayRunController); this names the employees to fix. */}
{error && payRunErrorHasDetail({ documentBlockedEmployees }) && <Alert tone="error">
        <p className="font-semibold">Payroll can't be approved until these new-hire documents are verified or waived.</p>
        <NewHireDocumentLinks gaps={documentBlockedEmployees} companyId={companyId} returnTo={currentPath} />
      </Alert>}
{savedImportReloadRequired && <Alert>
        <p>What you saved isn't on this page yet. Reload the payroll before you continue. Until then you see the payroll from before.</p>
        <Button className="mt-3 min-h-11" variant="outline" disabled={processing || timeTrackingImportOpen} onClick={() => void reloadSavedSourceImport()}>Reload saved payroll</Button>
      </Alert>}
{calendarRefreshError && <Alert>{calendarRefreshError}</Alert>}
{worksheetRefreshWarning && <Alert>{worksheetRefreshWarning}</Alert>}
{calculationFailures.length > 0 && <PayrollCalculationIssues failures={calculationFailures} companyId={companyId} year={Number(payPeriod.pay_date.slice(0, 4))} returnTo={currentPath} names={new Map([
        ...payrollItems.map((item): [number, string] => [item.employee_id, item.employee_name || `Employee #${item.employee_id}`]),
        ...employees.map((employee): [number, string] => [employee.id, `${employee.first_name} ${employee.last_name}`]),
      ])} />}
  </>);
}
