import { formatDateRange } from '@/lib/display-date';
import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, useParams } from 'react-router';
import { useCompany } from '@/contexts/CompanyContext';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import { Header } from '@/components/layout/Header';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { clientPeriodState } from '@/lib/clientPeriodState';
import { canChangePayrollFileFormats, CLIENT_CAN_DO_ID, CLIENT_PORTAL_MODULE, clientFileSending, payrollFileFormatsNote } from '@/lib/clientFileSending';
import { useSupportSession } from '@/lib/support-session';
import { companyOperatingProfilePath } from '@/lib/routes';
import { formatDate, formatGuam, statusVariant, stillNeededText } from '@/lib/payrollSubmissionFormat';
import { FirmScheduleDatesList } from '@/components/payroll/FirmSchedule';
import { FilesReminderNote } from '@/components/client-portal/FilesReminderNote';
import { NoSendByDaysNote } from '@/components/client-portal/NoSendByDaysNote';
import { adminPayrollSubmissionsApi, clientPayrollSubmissionsApi, type FilesDueEmail, type PeriodSummary } from '@/services/payrollSubmissions';

export function PayrollPeriodsList({ audience }: { audience: 'client' | 'staff' }): ReactElement {
  const { companyId } = useParams();
  const { activeCompany, companies } = useCompany();
  const company = companyId ? (companies ?? []).find(entry => entry.id === Number(companyId)) ?? (activeCompany?.id === Number(companyId) ? activeCompany : undefined) : activeCompany;
  const auth = useOptionalAuth();
  const { permitsCompanyModule } = useOptionalEntitlements();
  const planAllowsPortal = permitsCompanyModule(CLIENT_PORTAL_MODULE, company?.id);
  const files = clientFileSending(company, planAllowsPortal);
  const supportSession = useSupportSession();
  const canEditFormats = canChangePayrollFileFormats(company, supportSession, Boolean(auth?.isAdmin || auth?.hasCapability('manage_client_configuration')));
  const viewOnly = useClientViewOnly();
  const canSend = files.on && !(audience === 'client' && viewOnly);
  const clientFirm = useFirmName();
  const firm = audience === 'client' ? clientFirm : 'Cornerstone';
  const api = audience === 'client' ? clientPayrollSubmissionsApi : adminPayrollSubmissionsApi;
  const base = audience === 'client' ? '/payroll-files' : companyId ? `/companies/${companyId}/payroll-submissions` : '/settings/payroll-submissions';
  const [rows, setRows] = useState<PeriodSummary[] | null>(null);
  const [derived, setDerived] = useState(false);
  const [filesDueEmail, setFilesDueEmail] = useState<FilesDueEmail>();
  const [error, setError] = useState<string | null>(null);
  const load = useCallback(async () => {
    try {
      setError(null);
      const response = await api.list();
      setRows(response.data);
      setDerived(response.meta.derives_from_schedule);
      setFilesDueEmail(response.meta.files_due_email);
    } catch (err) { setError(err instanceof Error ? err.message : 'Could not load pay periods'); }
  }, [api]);
  useEffect(() => { void load(); }, [load]);

  return (
    <div>
      <Header title="Pay period files"
        description={audience === 'client' ? (canSend && !viewOnly ? 'Send timesheets and payroll changes for each pay period.' : viewOnly ? 'See the files and payroll previews for each pay period.' : 'Review files and payroll previews for each pay period.') : 'What each client sent for a pay period, and where review stands.'} />
      <div className="mx-auto max-w-5xl space-y-4 p-4 sm:p-6 lg:p-8">
        <p className="text-sm text-neutral-600">{derived ? 'Periods follow the pay schedule.' : `Periods are the pay periods ${firm} has set up.`} {audience === 'client' ? (canSend ? 'A period opens for files on its last day.' : 'Open a period to review its files or jump to its conversation in Messages.') : 'Change the schedule in Pay Schedule settings.'}</p>
        {/* Firm tools off: the firm's send-by and approve-by days aren't in the app. Say so, and how to ask. */}
        {audience === 'client' && rows && rows.length > 0 && !rows.some(row => row.firm_schedule) && <NoSendByDaysNote />}
        {audience === 'client' && rows && rows.length > 0 && <FilesReminderNote email={filesDueEmail} hasDueDate={rows.some(row => Boolean(row.firm_schedule?.files_due_on))} />}
        {audience === 'staff' && company && !files.on && <div role="status" className="rounded-lg border border-warning-200 bg-warning-50 p-4 text-sm text-warning-950">
          <p className="font-semibold">This client can’t send payroll files here yet</p>
          <ul className="mt-1 list-disc space-y-1 pl-5">{files.missing.map(step => <li key={step}>{step}</li>)}</ul>
          {company.client_portal_enabled !== false && planAllowsPortal && (canEditFormats
            ? <Link className="mt-2 inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4" to={`${companyOperatingProfilePath(company.id)}#${CLIENT_CAN_DO_ID}`}>Turn on “Send payroll files here”</Link>
            : <p className="mt-2 empty:hidden">{payrollFileFormatsNote(company, supportSession)}</p>)}
        </div>}
        {error && <div role="alert" className="rounded-lg border border-danger-200 p-4"><p>{error}</p><Button variant="outline" className="mt-2" onClick={() => void load()}>Try again</Button></div>}
        {!rows && !error && <p role="status">Loading pay periods…</p>}
        {rows && !rows.length && <p className="rounded-lg border border-neutral-200 bg-white p-6 text-neutral-700">{audience === 'client' ? `No pay periods are open yet. ${sentenceStart(firm)} will set up the next one.` : 'No pay periods yet. Set the pay schedule or create the pay period first.'}</p>}
        {rows && rows.length > 0 && <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200 bg-white">
          {rows.map(row => <li key={row.ref}>
            <Link to={`${base}/${row.ref}`} className="flex min-h-11 flex-col gap-2 p-4 hover:bg-primary-50 focus-visible:outline-2 focus-visible:outline-offset-2 sm:flex-row sm:items-center sm:justify-between">
              <span className="min-w-0">
                <span className="block font-semibold text-neutral-950">Payroll {formatDateRange(row.start_date, row.end_date) || row.label}</span>
                <span className="mt-1 block text-sm text-neutral-600">
                  {row.pay_date ? `${clientPeriodState(row, firm).payDateLabel} ${formatDate(row.pay_date)}` : `Pay date set by ${firm}`}
                  {row.current_revision ? ` · Sent ${formatGuam(row.last_submitted_at)}` : ''}
                  {(row.accepts_files ?? canSend) && !row.open_for_files && row.status === 'waiting_for_files' ? ` · Opens ${formatDate(row.opens_on)}` : ''}
                </span>
                {stillNeededText(row) && <span className="mt-1 block break-words text-sm font-semibold text-warning-800">{stillNeededText(row)}</span>}
                {row.firm_schedule && <span className="mt-1 block"><FirmScheduleDatesList dates={row.firm_schedule} payDateExpected={row.pay_date_expected} compact /></span>}
                {audience === 'client' && row.status === 'in_review' && row.client_payroll_status === 'committed' && (
                  <span className="mt-1 block text-sm text-neutral-700">{row.status_label}</span>
                )}
              </span>
              <span className="flex shrink-0 items-center gap-2">
                {row.unread && <Badge variant="warning">New</Badge>}
                <Badge variant={statusVariant(row.status)}>{audience === 'client' ? clientPeriodState(row, firm).badge : row.status_label}</Badge>
              </span>
            </Link>
          </li>)}
        </ul>}
      </div>
    </div>
  );
}
