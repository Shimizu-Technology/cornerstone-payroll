import HrTaskCardSlot from '@/components/employees/HrTaskCardSlot';
import { EmployeeAppPanel } from '@/components/employee-app/EmployeeAppPanel';
import { ClientPayStubHistory } from '@/components/client-portal/ClientPayStubHistory';
import { EmployeeContactCard } from '@/components/employees/EmployeeContactCard';
import { EmployeeDocumentReadinessNotice } from '@/components/employees/EmployeeDocumentReadinessNotice';
import { EmployeeDocumentsPanel } from '@/components/employees/EmployeeDocumentsPanel';
import { PaperW4Entry } from '@/components/employees/PaperW4Entry';
import { EmployeeTimeClockCard } from '@/components/employees/EmployeeTimeClockCard';
import { clientEmployeeTimeClockApi } from '@/components/employees/employee-time-clock-api';
import { EmployeeW4SummaryPanel } from '@/components/employees/EmployeeW4SummaryPanel';
import { AssistedW4Section } from '@/components/employees/AssistedW4Section';
import { ContractorOnboardingSection } from '@/components/employees/ContractorOnboardingSection';
import { ContractorW9Section } from '@/components/employees/ContractorW9Section';
import { useCallback, useEffect, useMemo, useState, type ReactElement } from 'react';
import { Link, Navigate, useLocation, useParams, useSearchParams } from 'react-router';
import { ArrowLeft, FileText, Pencil, Receipt, UserRound } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { WorkspaceTabs } from '@/components/records/WorkspaceTabs';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { WhoToCall } from '@/components/client-portal/WhoToCall';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { useCompany } from '@/contexts/CompanyContext';
import { useFirmName } from '@/hooks/useFirmName';
import { canOpenEmployeeForm, canWriteClientEmployeeProfile } from '@/lib/company-write-access';
import { employeePaymentDelivery, paymentMethodMissing } from '@/lib/employee-payment-delivery';
import { withDocumentReadiness } from '@/lib/employee-profile';
import { lastPaidText } from '@/lib/last-paid';
import { employeeStatusBadge, employmentTypeLabels, formatCurrency, payFrequencyLabels } from '@/lib/utils';
import { differingOpenPayroll, openPayrollRateText, payrollDateRange } from '@/lib/pay-change';
import { currentAppPath, employeeDocumentsPath, employeeEditPath, employeePath, employeesPath, safeInternalReturnPath } from '@/lib/routes';
import { lastDaySentMessage } from '@/lib/people-requests';
import { parsePositiveRouteId } from '@/lib/route-params';
import { clientEmployeeChangeRequestsApi, clientEmployeesApi, type EmployeeDocumentReadinessResponse } from '@/services/api';
import { ownEmployeeReviewNotice } from '@/services/clientEmployeeLifecycle';
import type { Employee } from '@/types';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { useAuth } from '@/contexts/AuthContext';
import { ClientEmployeeStatusActions } from './ClientEmployeeStatusActions';
import { ClientPeopleRequests } from './ClientPeopleRequests';
import { EmployeeReadinessCard } from './EmployeeReadinessCard';
import { EmploymentEndedDates } from '@/components/employees/EmploymentEndedDates';
import { EmployeeReturnedItems } from './EmployeeReturnedItems';

const LAST_DAY_SEARCH_MAX_PAGES = 5;
const inlineLink = 'inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-900';

// View-only profiles omit the manager’s waiting request but can read the
// same pending leaving in Change requests. Match the ID even for namesakes.
function VisibleLastDay({ employee, firmName }: { employee: Employee; firmName: string }): ReactElement | null {
  const [date, setDate] = useState<string | null>(null);
  const { id, first_name: firstName, last_name: lastName } = employee;
  useEffect(() => {
    let current = true;
    async function loadLastDay(): Promise<void> {
      for (let page = 1; current && page <= LAST_DAY_SEARCH_MAX_PAGES; page += 1) {
        const { data, meta } = await clientEmployeeChangeRequestsApi.list({
          status: 'pending', search: `${firstName} ${lastName}`.trim(), page,
        });
        if (!current) return;
        const leaving = data.find(request =>
          request.employee_id === id && request.status === 'pending' && request.request_kind === 'termination');
        if (leaving || data.length === 0 || page >= (meta?.total_pages ?? 1)) {
          setDate(leaving?.requested_effective_on ?? null);
          return;
        }
      }
      if (current) setDate(null);
    }
    void loadLastDay().catch(() => {});
    return () => { current = false; };
  }, [firstName, id, lastName]);
  return date ? <p role="status" className="text-sm text-neutral-700">{lastDaySentMessage(date, firmName)}</p> : null;
}

export function ClientEmployeeOverview() {
  const { companyId: companyIdParam, id: idParam, tab } = useParams<{ companyId: string; id: string; tab: string }>();
  const location = useLocation();
  const [searchParams] = useSearchParams();
  const { activeCompanyId, activeCompany } = useCompany();
  const firmName = useFirmName();
  const messageBlocked = useMessageFirmBlock();
  const viewOnly = useClientViewOnly();
  const { user } = useAuth();
  const timeClockApi = useMemo(() => (
    user?.client_access_level === 'manager' && activeCompany?.manage_client_timekeeping
      ? clientEmployeeTimeClockApi(activeCompany)
      : null
  ), [activeCompany, user?.client_access_level]);
  const companyId = parsePositiveRouteId(companyIdParam);
  const employeeId = parsePositiveRouteId(idParam);
  const [employee, setEmployee] = useState<Employee | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [contactEditRequest, setContactEditRequest] = useState(0);
  const [appPanelVersion, setAppPanelVersion] = useState(0);
  const [lifecycleVersion, setLifecycleVersion] = useState(0);
  const [contactVersion, setContactVersion] = useState(0);
  const clientManaged = activeCompany?.id === companyId && activeCompany?.employee_lifecycle_mode === 'client_managed';
  const documentsSelected = tab === 'documents';
  const payStubsSelected = tab === 'pay-stubs';
  const handleDocumentReadinessChange = useCallback((readiness: EmployeeDocumentReadinessResponse['readiness'] | undefined) => {
    if (readiness && employeeId) setEmployee((current) => withDocumentReadiness(current, employeeId, readiness));
  }, [employeeId]);

  useEffect(() => {
    if (!companyId || !employeeId || activeCompanyId !== companyId) return;
    let current = true;
    setLoading(true);
    setEmployee(null);
    setError(null);
    void clientEmployeesApi.get(employeeId).then(
      ({ data }) => { if (current) setEmployee(data); },
      (caught) => { if (current) setError(caught instanceof Error ? caught.message : 'Could not load this employee.'); },
    ).finally(() => { if (current) setLoading(false); });
    return () => { current = false; };
  }, [activeCompanyId, companyId, employeeId]);

  useEffect(() => {
    if (!clientManaged || !contactVersion || !employeeId || activeCompanyId !== companyId) return;
    let current = true;
    void clientEmployeesApi.get(employeeId).then(
      ({ data }) => { if (current) setEmployee((previous) => previous?.id === data.id ? { ...previous, ...data } : previous); },
      () => {},
    );
    return () => { current = false; };
  }, [activeCompanyId, clientManaged, companyId, employeeId, contactVersion]);

  if (!companyId || !employeeId) return <p role="alert" className="p-6">This employee link is invalid.</p>;
  const returnTo = safeInternalReturnPath(searchParams.get('return_to'), employeesPath(companyId));
  if (tab !== 'overview' && !documentsSelected && !payStubsSelected) {
    return <Navigate to={`${employeePath(companyId, employeeId, 'overview', { returnTo })}${location.hash}`} replace />;
  }
  if (activeCompanyId !== companyId || loading) return <WorkspaceLoader label="Loading employee" />;
  if (error || !employee) return <p role="alert" className="p-6 text-danger-700">{error || 'Employee not found.'}</p>;
  if (employee.id !== employeeId || employee.company_id !== companyId) return <WorkspaceLoader label="Loading employee" />;

  const canEditContact = !viewOnly && canWriteClientEmployeeProfile(activeCompany);
  const currentPath = currentAppPath(location.pathname, location.search);
  const documentsHref = employeeDocumentsPath(companyId, employeeId, { returnTo });
  const payStubsHref = employeePath(companyId, employeeId, 'pay-stubs', { returnTo });
  const canWriteDocuments = !viewOnly && canWriteClientEmployeeProfile(activeCompany);
  // Only where Edit employee opens as a form (EmployeeForm's own check), so the link never lands on its read-only screen.
  const canEnterPaperW4 = !viewOnly && activeCompany?.w4_digital_enabled === true
    && canOpenEmployeeForm(activeCompany, { isClient: true, isClientViewer: viewOnly });
  const missingPayment = clientManaged && paymentMethodMissing(employee.readiness);
  const delivery = missingPayment
    ? { label: 'Payment method not chosen', detail: 'Choose a payment method to complete payroll setup.' }
    : employeePaymentDelivery(employee);
  const status = employeeStatusBadge(employee);
  const FirmName = firmName.charAt(0).toUpperCase() + firmName.slice(1);
  // Approval-first managers ask the firm from this page (piece 2b); without
  // that, point them to Messages.
  const peopleRequests = !clientManaged && !viewOnly ? employee.people_requests : null;
  const waiting = employee.people_requests?.waiting_request;
  const canHavePendingLastDay = !clientManaged && (employee.status === 'active' || employee.status === 'inactive');
  const lastDay = canHavePendingLastDay && waiting?.kind === 'termination'
    ? waiting.requested_effective_on : null;
  const showSomeoneLeft = !clientManaged && !viewOnly && employee.status === 'active' && !peopleRequests?.available && !lastDay;
  const dates = employee.compensation_effective_dates;
  const openPayroll = differingOpenPayroll(dates);
  const payRate = employee.employment_type === 'salary' && employee.salary_type === 'variable'
    ? 'Set each pay period'
    : `${formatCurrency(Number(dates?.current_rate ?? employee.pay_rate) || 0)}${employee.employment_type === 'hourly' || (employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly') ? ' / hour' : employee.salary_type === 'per_period' || employee.employment_type === 'contractor' ? ' / period' : ' / year'}`;

  // Engage also changes the app panel, returned items and tasks.
  const reloadAfterOnboarding = () => {
    setAppPanelVersion((version) => version + 1);
    setLifecycleVersion((version) => version + 1);
    void clientEmployeesApi.get(employeeId).then(
      // The API leaves the intake fields out once engaged, so drop the old ones.
      ({ data }) => setEmployee((previous) => previous?.id === data.id
        ? { ...previous, w9_intake_pending: false, w9_intake_closed_at: null, ...data } : previous),
      () => {},
    );
  };

  return (
    <div>
      <Header
        title={`${employee.first_name} ${employee.last_name}`}
        description={[employmentTypeLabels[employee.employment_type] || employee.employment_type, employee.department?.name || 'No department'].join(' · ')}
        actions={<div className="flex flex-wrap gap-2">
          <Link className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700" to={returnTo}><ArrowLeft className="h-4 w-4" />Back</Link>
          {employee.employment_type !== 'contractor' && <PaperW4Entry companyId={companyId} employeeId={employeeId}
            canEnter={canEnterPaperW4}
            uploadHref={canWriteDocuments ? documentsHref : undefined} returnTo={currentPath} />}
          {(clientManaged ? canEditContact : !viewOnly) && <Link className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-4 text-sm font-semibold text-white" to={employeeEditPath(companyId, employeeId, { returnTo: currentPath })}><Pencil className="h-4 w-4" />{employee.employment_type === 'contractor' ? 'Edit contractor' : 'Edit employee'}</Link>}
        </div>}
      />
      <WorkspaceTabs label="Employee profile" tabs={[
        { id: 'overview', label: 'Overview', href: employeePath(companyId, employeeId, 'overview', { returnTo }), icon: UserRound },
        { id: 'pay-stubs', label: 'Pay stubs', href: payStubsHref, icon: Receipt },
        { id: 'documents', label: 'Documents', href: documentsHref, icon: FileText },
      ]} />
      <div className="mx-auto max-w-5xl space-y-6 p-4 sm:p-6 lg:p-8">
        {payStubsSelected ? (
          <ClientPayStubHistory key={employeeId} employeeId={employeeId} />
        ) : documentsSelected ? (
          <>
            <p className="text-sm text-neutral-700">
              Looking for pay stubs? <Link to={payStubsHref} className={inlineLink}>See {employee.first_name}’s pay stubs</Link>
            </p>
            <EmployeeDocumentsPanel employeeId={employeeId} isClient canWrite={canWriteDocuments}
              onReadinessChange={handleDocumentReadinessChange} />
          </>
        ) : (
          <>
            <div className="flex flex-wrap items-center gap-2">
              <Badge variant={status.variant}>{status.label}</Badge>
              <Badge variant={employee.payment_delivery_method || (clientManaged && !missingPayment) ? 'info' : 'warning'}>{delivery.label}</Badge>
              {lastPaidText(employee) && <span className="text-sm text-neutral-700">{lastPaidText(employee)}</span>}
              <Link to={payStubsHref} className={`${inlineLink} text-sm`}>See pay stubs</Link>
            </div>
            <EmploymentEndedDates employee={employee} />
            {lastDay && (!peopleRequests?.available || peopleRequests.own_record) &&
              <p className="text-sm text-neutral-700">{lastDaySentMessage(lastDay, firmName)}</p>}
            {viewOnly && canHavePendingLastDay && !lastDay &&
              <VisibleLastDay key={`${companyId}:${employeeId}`} employee={employee} firmName={firmName} />}
            {employee.new_hire_approval_state === 'waiting' && <p className="text-sm text-neutral-700">
              {FirmName} has this new hire and will approve it. There's nothing else you need to do.
            </p>}
            {employee.new_hire_approval_state === 'not_approved' && <p className="text-sm text-neutral-700">
              {FirmName} didn't approve this new hire. <Link to="/change-requests" className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-900">See why in Change requests</Link>{viewOnly ? '.' : ', then fix it with Edit employee and save to send it again.'}
            </p>}
            {showSomeoneLeft && (messageBlocked
              ? <WhoToCall question="Need to report someone’s last day?" />
              : <p className="text-sm text-neutral-700">
                Someone left? <Link to="/messages" className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-900">Message {firmName} with their last day.</Link>
              </p>)}
            {peopleRequests && <ClientPeopleRequests
              key={`${companyId}:${employeeId}:people-requests`}
              employee={employee}
              context={peopleRequests}
              firmName={firmName}
              onSent={() => {
                void clientEmployeesApi.get(employeeId).then(
                  ({ data }) => setEmployee((previous) => previous?.id === data.id ? { ...previous, ...data } : previous),
                  () => {},
                );
              }}
            />}
            <EmployeeDocumentReadinessNotice readiness={employee.document_readiness} documentsHref={documentsHref} />
            {clientManaged && canEditContact && <ClientEmployeeStatusActions
              key={`${companyId}:${employeeId}:status`}
              employee={employee}
              context={employee.lifecycle_edit_context}
              onSaved={(updated) => {
                setEmployee(updated);
                setLifecycleVersion((version) => version + 1);
                setAppPanelVersion((version) => version + 1);
              }}
            />}
            {clientManaged && canEditContact && employee.lifecycle_edit_context?.own_record &&
              <p className="rounded-lg border border-primary-100 bg-primary-50 p-3 text-sm text-primary-900">
                {ownEmployeeReviewNotice(firmName)}
              </p>}
            {clientManaged && <EmployeeReturnedItems key={`${companyId}:${employeeId}:returned`} employeeId={employeeId} canRespond={canEditContact} refreshVersion={lifecycleVersion} />}
            {clientManaged && employee.readiness && <EmployeeReadinessCard
              readiness={employee.readiness}
              isBusinessContractor={employee.employment_type === 'contractor' && employee.contractor_type === 'business'}
              businessNameMissing={Boolean(employee.first_name?.trim() && employee.last_name?.trim() && !employee.business_name?.trim())}
              setupPath={canEditContact ? employeeEditPath(companyId, employeeId, { returnTo }) : undefined}
            />}
            <HrTaskCardSlot key={lifecycleVersion} companyId={companyId} employeeId={employeeId} audience="client" />
            <EmployeeContactCard
              key={`contact:${companyId}:${employeeId}`}
              employee={employee}
              companyId={companyId}
              audience="client"
              canEdit={canEditContact}
              viewOnly={viewOnly}
              editRequest={contactEditRequest}
              onRecordChange={(updated, { emailChanged }) => {
                setEmployee((current) => (current ? { ...current, ...updated } : current));
                if (emailChanged) setAppPanelVersion((version) => version + 1);
                if (clientManaged) {
                  setContactVersion((version) => version + 1);
                  setLifecycleVersion((version) => version + 1);
                }
              }}
            />
            <EmployeeAppPanel
              key={`${companyId}:${employeeId}:${appPanelVersion}`}
              companyId={companyId}
              companyName={activeCompany?.name || ""}
              employeeId={employeeId}
              audience="client"
              canEditContact={canEditContact}
              onEditContact={() => setContactEditRequest((request) => request + 1)}
            />
            {timeClockApi && (
              <EmployeeTimeClockCard
                key={`time-clock:${companyId}:${employeeId}`}
                employee={employee}
                audience="client"
                api={timeClockApi}
                enabled
                canEdit={canWriteDocuments}
              />
            )}
            <Card>
              <CardHeader><CardTitle>How this employee is paid</CardTitle></CardHeader>
              <CardContent>
                <p className="text-lg font-semibold text-neutral-950">{delivery.label}</p>
                <p className="mt-2 max-w-2xl text-sm leading-6 text-neutral-600">{delivery.detail}{!missingPayment && ' Each pay run can use a different method.'}</p>
              </CardContent>
            </Card>
            <Card>
              <CardHeader><CardTitle>Employee details</CardTitle></CardHeader>
              <CardContent className="grid gap-5 sm:grid-cols-2">
                <Detail label="Worker type" value={employmentTypeLabels[employee.employment_type] || employee.employment_type} />
                <Detail label="Job title" value={employee.job_title || 'Not recorded'} />
                <Detail label="Department" value={employee.department?.name || 'Not assigned'} />
                <Detail label="Pay frequency" value={payFrequencyLabels[employee.pay_frequency] || employee.pay_frequency} />
                <Detail label="Current rate" value={payRate} />
                {openPayroll && <Detail label="Open payroll rate" value={`${openPayrollRateText(openPayroll)} · ${payrollDateRange(openPayroll)} payroll`} />}
              </CardContent>
            </Card>
            {activeCompany?.w9_digital_enabled === true && employee.employment_type === 'contractor' && (
              <Card>
                <CardContent className="pt-6">
                  <ContractorW9Section
                    companyId={companyId}
                    employeeId={employeeId}
                    audience="client"
                    readOnly={viewOnly}
                    defaultEmail={employee.email}
                    onEmployeeChanged={reloadAfterOnboarding}
                  />
                </CardContent>
              </Card>
            )}
            {activeCompany?.w9_digital_enabled !== true && employee.w9_intake_pending && (
              <ContractorOnboardingSection companyId={companyId} employeeId={employeeId} audience="client" readOnly={viewOnly}
                onEmployeeChanged={reloadAfterOnboarding} />
            )}
            {activeCompany?.w4_summary_enabled === true && employee.employment_type !== 'contractor' && (
              <EmployeeW4SummaryPanel
                key={`w4-summary:${companyId}:${employeeId}`}
                companyId={companyId}
                employeeId={employeeId}
                audience="client"
                documentsHref={documentsHref}
              />
            )}
            {employee.employment_type !== 'contractor' && activeCompany?.w4_assisted_signing_enabled === true && (
              <AssistedW4Section
                key={`assisted-w4:${companyId}:${employeeId}`}
                companyId={companyId}
                employeeId={employeeId}
                employeeName={`${employee.first_name} ${employee.last_name}`.trim()}
                employeeActive={employee.status === 'active'}
                audience="client"
                w4AssistedSigningEnabled={activeCompany?.w4_assisted_signing_enabled === true}
                w4DigitalEnabled={activeCompany?.w4_digital_enabled === true}
                readOnly={viewOnly}
              />
            )}
          </>
        )}
      </div>
    </div>
  );
}

function Detail({ label, value }: { label: string; value: string }) {
  return <div><p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">{label}</p><p className="mt-1 text-sm font-medium text-neutral-950">{value}</p></div>;
}
