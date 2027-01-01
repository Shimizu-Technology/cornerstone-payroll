import { forPurpose } from '@/lib/file-purpose';
import { EmploymentEndedDates } from '@/components/employees/EmploymentEndedDates';
import HrTaskCardSlot from '@/components/employees/HrTaskCardSlot';
import { EmployeeTippedOccupations } from '@/components/employees/EmployeeTippedOccupations';
import { EmployeeAppPanel } from '@/components/employee-app/EmployeeAppPanel';
import { EmployeeContactCard } from '@/components/employees/EmployeeContactCard';
import { EmployeeTimeClockCard } from '@/components/employees/EmployeeTimeClockCard';
import { EmployeeFinalPayRehearsalPanel } from '@/components/employees/EmployeeFinalPayRehearsalPanel';
import { EmployeeDocumentReadinessNotice } from '@/components/employees/EmployeeDocumentReadinessNotice';
import { EmployeeDocumentsPanel } from '@/components/employees/EmployeeDocumentsPanel';
import { EmployeeSignedFormsCard } from '@/components/employees/EmployeeSignedFormsCard';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import {
  Activity,
  AlertTriangle,
  ArrowLeft,
  ArrowRight,
  BadgeDollarSign,
  Banknote,
  CalendarDays,
  Clock3,
  CheckCircle2,
  FileText,
  Pencil,
  ReceiptText,
  RefreshCw,
  Settings2,
  ShieldCheck,
  UserRound,
} from 'lucide-react';
import { Link, Navigate, useLocation, useParams, useSearchParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { WorkspaceTabs } from '@/components/records/WorkspaceTabs';
import { WorkspaceSkeleton } from '@/components/ui/skeleton';
import { RecordActivityTimeline } from '@/components/records/RecordActivityTimeline';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { PdfPreview, type PdfArtifact } from '@/components/documents/PdfPreview';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { withDocumentReadiness } from '@/lib/employee-profile';
import {
  employeeStatusBadge,
  employmentTypeLabels,
  filingStatusLabels,
  formatCurrency,
  formatDate,
  formatGuamDateTime,
  payFrequencyLabels,
} from '@/lib/utils';
import {
  contractorW9EntryPath,
  currentAppPath,
  employeeDocumentsPath,
  employeeEditPath,
  employeePath,
  employeesPath,
  importedPayRunPath,
  PAYMENT_METHOD_ID,
  payrollItemPath,
  payRunPath,
  safeInternalReturnPath,
  w4ReviewsPath,
  type EmployeeWorkspaceTab,
} from '@/lib/routes';
import { employeesApi, payStubsApi, reportsApi, type EmployeeDocumentReadinessResponse } from '@/services/api';
import type { Employee } from '@/types';
import { ReadinessOverrideActions } from './ReadinessOverrideActions';
import { prefetchEmployeeOverview, settleEmployeeOverviewPrefetch } from './prefetchEmployeeOverview';
import { parsePositiveRouteId } from '@/lib/route-params';
import { employeePaymentDelivery } from '@/lib/employee-payment-delivery';
import { lastPaidText } from '@/lib/last-paid';
import { SavedHours } from '@/components/employees/SavedHours';
import { EmployeeHoursPayroll } from '@/components/employees/EmployeeHoursPayroll';
import { needsBankPaymentConfirmation, paymentEvidenceLabel, payrollPaymentLabel } from '@/lib/payroll-payment-label';
import { EmployeeIntakePanel } from '@/components/employees/EmployeeIntakePanel';
import { EmployeeDeliveryConsentPanel } from '@/components/employees/EmployeeDeliveryConsentPanel';
import { EmployeeNotesLink, EmployeeNotesPanel, type EmployeeNotesCount } from '@/components/employees/EmployeeNotesPanel';
import { EmployeePaymentMethodPanel } from '@/components/employees/EmployeePaymentMethodPanel';
import { EmployeeRetirementElectionPanel } from '@/components/employees/EmployeeRetirementElectionPanel';
import { EmployeeRetirementYearPanel } from '@/components/employees/EmployeeRetirementYearPanel';
import { EmployeeW4SummaryPanel } from '@/components/employees/EmployeeW4SummaryPanel';
import { AssistedW4Section } from '@/components/employees/AssistedW4Section';
import { ContractorOnboardingSection } from '@/components/employees/ContractorOnboardingSection';
import { ContractorW9Section } from '@/components/employees/ContractorW9Section';
import { PaperW4Entry } from '@/components/employees/PaperW4Entry';
import { LOST_CHECK_LABEL, payHistoryOffersLostCheck, paycheckPath } from '@/components/checks/lostCheck';

type PayHistoryReport = Awaited<ReturnType<typeof reportsApi.employeePayHistory>>['report'];
type ConfigurationReviewItem = NonNullable<Employee['configuration_review_items']>[number];

const certificationReviewCodes = new Set([
  'certify_employee_profile',
  'certify_variable_salary_pay',
  'certify_retirement_configuration',
  'certify_multiple_wage_rates',
  'certify_tipped_pay',
  'certify_contractor_setup',
  'loan_balance_not_transferred',
]);

const tabs: Array<{ id: EmployeeWorkspaceTab; label: string; icon: typeof UserRound }> = [
  { id: 'overview', label: 'Overview', icon: UserRound },
  { id: 'pay-setup', label: 'Pay setup', icon: Settings2 },
  { id: 'documents', label: 'Documents', icon: FileText },
  { id: 'pay-history', label: 'Pay history', icon: ReceiptText },
  { id: 'hours-payroll', label: 'Hours & payroll', icon: Clock3 },
  { id: 'activity', label: 'Activity', icon: Activity },
];
const tabIds = new Set(tabs.map((tab) => tab.id));

function numericValue(record: Record<string, number>, key: string): number {
  const value = Number(record[key]);
  return Number.isFinite(value) ? value : 0;
}

export function EmployeeWorkspace(): ReactElement {
  const { companyId: companyIdParam, id: idParam, tab: tabParam } = useParams<{
    companyId: string;
    id: string;
    tab?: string;
  }>();
  const companyId = parsePositiveRouteId(companyIdParam) ?? 0;
  const employeeId = parsePositiveRouteId(idParam) ?? 0;
  const { user, isSuperAdmin, hasCapability } = useAuth();
  const [notesCount, setNotesCount] = useState<EmployeeNotesCount | null>(null);
  const canRevealHiddenNotes = Boolean(
    hasCapability?.('reveal_hidden_employee_notes') || isSuperAdmin || user?.role === 'org_admin',
  );
  const { activeCompanyId, activeCompany } = useCompany();
  const readOnly = !canWriteCompany(activeCompany);
  const canReviewDocuments = useSelectedCompanyCapability('manage_client_configuration', companyId)
    && canWriteCompany(activeCompany, 'manage_client_configuration');
  const canManageTimekeeping = useSelectedCompanyCapability('manage_client_administration', companyId)
    && canWriteCompany(activeCompany, 'manage_client_administration');
  const activeTab = (tabParam ?? 'overview') as EmployeeWorkspaceTab;
  const location = useLocation();
  const [searchParams] = useSearchParams();
  const retirementYearParam = searchParams.get('retirement_year');
  const retirementYear = retirementYearParam && /^\d{4}$/.test(retirementYearParam) && Number(retirementYearParam) >= 2000 && Number(retirementYearParam) <= 2200
    ? Number(retirementYearParam) : undefined;
  const [employee, setEmployee] = useState<Employee | null>(null);
  const [payHistory, setPayHistory] = useState<PayHistoryReport | null>(null);
  const [payHistoryError, setPayHistoryError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [resolvedRouteKey, setResolvedRouteKey] = useState<string | null>(null);
  const [reviewNotes, setReviewNotes] = useState<Record<string, string>>({});
  const [reviewSourceReferences, setReviewSourceReferences] = useState<Record<string, string>>({});
  const [reviewEffectiveDates, setReviewEffectiveDates] = useState<Record<string, string>>({});
  const [reviewBusyCode, setReviewBusyCode] = useState<string | null>(null);
  const [reviewError, setReviewError, reviewErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [reviewNotice, setReviewNotice] = useState<string | null>(null);
  const [contactEditRequest, setContactEditRequest] = useState(0);
  const [appPanelVersion, setAppPanelVersion] = useState(0);
  const handleDocumentReadinessChange = useCallback((readiness: EmployeeDocumentReadinessResponse['readiness'] | undefined) => {
    if (readiness) setEmployee((current) => withDocumentReadiness(current, employeeId, readiness));
  }, [employeeId]);
  useEffect(() => {
    if (loading || !employee) return;
    const targetId = location.hash.slice(1);
    const allowed = activeTab === 'overview' ? ['tipped-occupations'] : [PAYMENT_METHOD_ID, 'retirement-plan', 'retirement-year-evidence', 'w4-summary'];
    if (!allowed.includes(targetId)) return;
    const target = document.getElementById(targetId);
    target?.scrollIntoView?.({ block: 'start' });
    target?.focus({ preventScroll: true });
  }, [loading, employee, activeTab, location.hash]);

  const loadRequestIdRef = useRef(0);
  const identityRef = useRef<HTMLElement>(null);
  // Read by load() without making the tab or capability a reason to reload.
  const overviewPrefetchRef = useRef({ overview: activeTab === 'overview', timekeeping: canManageTimekeeping });
  useEffect(() => {
    overviewPrefetchRef.current = { overview: activeTab === 'overview', timekeeping: canManageTimekeeping };
  }, [activeTab, canManageTimekeeping]);
  const routeKey = `${companyId}:${employeeId}`;
  const hasValidRouteIds = [companyId, employeeId].every((value) => Number.isInteger(value) && value > 0);
  const employeeListFallback = companyId > 0 ? employeesPath(companyId) : '/employees';
  const returnTo = safeInternalReturnPath(searchParams.get('return_to'), employeeListFallback);
  const maskTaxIds = activeCompany?.staff_employee_lifecycle_available === true
    || returnTo.split('?')[0] === `/companies/${companyId}/verifications`;
  const getEmployeeProfile = useCallback((id: number) => maskTaxIds
    ? employeesApi.get(id, companyId, undefined, { maskTaxIds: true })
    : employeesApi.get(id), [companyId, maskTaxIds]);

  // A contact save returns only contact fields. Intake readiness (a missing
  // address, for one) is read again so its panel updates without a reload.
  const refreshIntakeReadiness = async (savedEmployeeId: number): Promise<void> => {
    try {
      const { data } = await getEmployeeProfile(savedEmployeeId);
      setEmployee((current) => (current && current.id === savedEmployeeId ? { ...current, intake_readiness: data.intake_readiness } : current));
    } catch {
      // The panel catches up on the next load; the save itself succeeded.
    }
  };

  const load = useCallback(async ({ background = false } = {}): Promise<void> => {
    const requestId = ++loadRequestIdRef.current;
    const isCurrentRequest = (): boolean => loadRequestIdRef.current === requestId;

    if (!hasValidRouteIds) {
      if (isCurrentRequest()) {
        setError('This employee workspace link is invalid.');
        setResolvedRouteKey(routeKey);
        setLoading(false);
      }
      return;
    }

    if (activeCompanyId !== companyId) return;

    if (!background) {
      setLoading(true);
      setResolvedRouteKey(null);
    }
    setError(null);
    setPayHistoryError(null);
    const prefetched = !background && overviewPrefetchRef.current.overview;
    if (prefetched) prefetchEmployeeOverview(companyId, employeeId, overviewPrefetchRef.current.timekeeping);
    try {
      const [employeeResult, historyResult] = await Promise.allSettled([
        getEmployeeProfile(employeeId),
        reportsApi.employeePayHistory(employeeId, { all_time: true }),
      ]);
      // Before the panels mount: drop what they won't read, or everything if this
      // load was replaced or the user has left the Overview tab meanwhile.
      const panelsMount = isCurrentRequest() && overviewPrefetchRef.current.overview && employeeResult.status === 'fulfilled';
      if (prefetched) settleEmployeeOverviewPrefetch(companyId, employeeId, panelsMount ? employeeResult.value.data : null);
      if (!isCurrentRequest()) return;
      if (employeeResult.status === 'rejected') throw employeeResult.reason;

      setEmployee(employeeResult.value.data);
      setResolvedRouteKey(routeKey);
      if (historyResult.status === 'fulfilled') {
        setPayHistory(historyResult.value.report);
      } else {
        setPayHistory(null);
        setPayHistoryError('Pay history is temporarily unavailable. Employee details are still available.');
      }
    } catch (loadError) {
      if (isCurrentRequest()) {
        setError(loadError instanceof Error ? loadError.message : 'Could not load this employee workspace.');
        setResolvedRouteKey(routeKey);
      }
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  }, [activeCompanyId, companyId, employeeId, getEmployeeProfile, hasValidRouteIds, routeKey]);

  useEffect(() => {
    setEmployee(null);
    setPayHistory(null);
    setPayHistoryError(null);
    setError(null);
    setReviewNotes({});
    setReviewSourceReferences({});
    setReviewEffectiveDates({});
    setReviewError(null);
    setReviewNotice(null);
    setResolvedRouteKey(null);
    setLoading(true);
    void load();
    return (): void => {
      loadRequestIdRef.current += 1;
    };
  }, [load, setReviewError]);

  if (hasValidRouteIds && tabParam && !tabIds.has(tabParam as EmployeeWorkspaceTab)) {
    return <Navigate to={`${employeePath(companyId, employeeId, 'overview', { returnTo })}${location.hash}`} replace />;
  }

  const currentPath = currentAppPath(location.pathname, location.search);

  const resolveConfigurationReview = async (item: ConfigurationReviewItem): Promise<void> => {
    const note = reviewNotes[item.code]?.trim() || '';
    if (!note) {
      setReviewError('Add a short note describing what was verified or corrected.');
      return;
    }
    const requiresCertificationEvidence = certificationReviewCodes.has(item.code);
    const sourceReference = reviewSourceReferences[item.code]?.trim() || '';
    const effectiveOn = reviewEffectiveDates[item.code] || '';
    if (requiresCertificationEvidence && (!sourceReference || !effectiveOn)) {
      setReviewError('Identify the source record and effective date used for this certification.');
      return;
    }
    try {
      setReviewBusyCode(item.code);
      setReviewError(null);
      setReviewNotice(null);
      const result = await employeesApi.resolveConfigurationReviewItem(employeeId, {
        code: item.code,
        resolution_note: note,
        source_reference: requiresCertificationEvidence ? sourceReference : undefined,
        effective_on: requiresCertificationEvidence ? effectiveOn : undefined,
        acknowledgement: 'MARK SETUP ITEM REVIEWED',
      });
      setEmployee(result.data);
      setReviewNotes((current) => ({ ...current, [item.code]: '' }));
      setReviewSourceReferences((current) => ({ ...current, [item.code]: '' }));
      setReviewEffectiveDates((current) => ({ ...current, [item.code]: '' }));
      setReviewNotice('Setup review item documented.');
    } catch (caught) {
      setReviewError(caught instanceof Error ? caught.message : 'Could not record this setup review.');
    } finally {
      setReviewBusyCode(null);
    }
  };

  if (loading || activeCompanyId !== companyId || resolvedRouteKey !== routeKey) {
    return <WorkspaceSkeleton label="Loading employee workspace" />;
  }

  if (!employee || error) {
    return (
      <div className="p-4 sm:p-6 lg:p-8">
        <Card className="mx-auto max-w-2xl border-danger-200 bg-danger-50">
          <CardContent className="p-6">
            <p className="text-xs font-bold uppercase tracking-[0.14em] text-danger-700">Employee unavailable</p>
            <h1 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-neutral-950">
              This employee workspace could not be opened
            </h1>
            <p className="mt-2 text-sm leading-6 text-neutral-700">
              {error || 'The employee may have been removed, or the link may belong to another client.'}
            </p>
            <div className="mt-4 flex flex-wrap gap-4">
              <Button onClick={() => void load()}><RefreshCw className="mr-2 h-4 w-4" />Try again</Button>
              <Link className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700" to={returnTo}>
                <ArrowLeft className="h-4 w-4" />Back to employees
              </Link>
            </div>
          </CardContent>
        </Card>
      </div>
    );
  }

  const employeeName = `${employee.first_name} ${employee.last_name}`;
  const statusBadge = employeeStatusBadge(employee);
  const history = payHistory?.history ?? [];
  const latestPay = history[0];
  const summary = payHistory?.summary ?? {};
  const showStaffNotes = activeTab === 'overview' && employee.company_id === companyId && employee.id === employeeId;
  const staffNotesTotal = notesCount?.companyId === companyId && notesCount.employeeId === employeeId ? notesCount.total : null;
  const employeeDescription = [
    employmentTypeLabels[employee.employment_type] || employee.employment_type,
    employee.department?.name || 'No department',
    employee.hire_date ? `Hired ${formatDate(employee.hire_date)}` : 'Hire date not recorded',
  ].join(' · ');

  return (
    <div>
      <Header
        title={employeeName}
        description={employeeDescription}
        actions={
          <div className="flex w-full flex-wrap gap-2 sm:w-auto sm:justify-end">
            <Link className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 transition hover:border-primary-300 hover:text-primary-800" to={returnTo}>
              <ArrowLeft className="h-4 w-4" />Back
            </Link>
            {showStaffNotes && <EmployeeNotesLink count={staffNotesTotal} />}
            {!readOnly && employee.employment_type !== 'contractor' && activeCompany?.w4_digital_enabled === true && (
              <PaperW4Entry companyId={companyId} employeeId={employeeId} canEnter returnTo={currentPath} />
            )}
            {!readOnly && <Link className="inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-4 text-sm font-semibold text-white transition hover:bg-primary-800" to={employeeEditPath(companyId, employeeId, { returnTo: currentPath })}>
              <Pencil className="h-4 w-4" />{employee.employment_type === 'contractor' ? 'Edit contractor' : 'Edit employee'}
            </Link>}
          </div>
        }
      />

      <section ref={identityRef} tabIndex={-1} className="border-b border-neutral-200 bg-neutral-50/70 px-4 py-3 sm:px-6 lg:px-8" aria-label="Employee identity">
        <div className="flex flex-wrap items-center gap-2">
          <Badge variant={statusBadge.variant}>{statusBadge.label}</Badge>
          <Badge variant="default">{employee.tax_classification?.toUpperCase() || (employee.employment_type === 'contractor' ? '1099' : 'W-2')}</Badge>
          <Badge variant={employee.payment_delivery_method ? 'info' : 'warning'}>{employeePaymentDelivery(employee).label}</Badge>
          {employee.intake_readiness?.profile_incomplete && <Badge variant="warning">Profile incomplete</Badge>}
          {employee.configuration_source === 'quickbooks_history' && <Badge variant={employee.configuration_review_status === 'needs_review' ? 'warning' : 'success'}>{employee.configuration_review_status === 'needs_review' ? 'Imported setup review' : 'Imported setup reviewed'}</Badge>}
          <span className="text-sm font-medium text-neutral-500">{employee.employment_type === 'contractor' ? 'Contractor' : 'Employee'} #{employee.id}</span>
          {lastPaidText(employee) && <span className="text-sm text-neutral-700">{lastPaidText(employee)}</span>}
        </div>
        <EmploymentEndedDates employee={employee} className="mt-2" />
        {employee.employment_type === 'contractor' && employee.w9_on_file === false && (
          <div className="mt-2 flex flex-wrap items-center gap-x-3">
            <Badge variant="warning">W-9 not on file</Badge>
            {!readOnly && <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline underline-offset-2"
              to={contractorW9EntryPath(companyId, employeeId, { returnTo: currentPath })}>Go to W-9 on file</Link>}
          </div>
        )}
      </section>

      <WorkspaceTabs
        label="Employee workspace sections"
        tabs={tabs.map((tab) => ({
          ...tab,
          href: (() => {
            const href = employeePath(companyId, employeeId, tab.id, { returnTo });
            const query = new URLSearchParams(href.split('?')[1]);
            ['hours_source', 'hours_start', 'hours_end', 'hours_cursor', 'detail_cursor', 'period', 'history_year', 'history_source', 'retirement_year'].forEach((key) => {
              const value = searchParams.get(key);
              if (value) query.set(key, value);
            });
            return `${href.split('?')[0]}?${query}`;
          })(),
          count: tab.id === 'pay-history' ? history.length : undefined,
        }))}
      />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {readOnly && <p role="status" className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-950">{companyReadOnlyMessage(activeCompany)}</p>}
        {(reviewError || reviewNotice) && <ActionFeedback retryKey={reviewErrorFeedbackAttempt} tone={reviewError ? "error" : "success"} message={reviewError || reviewNotice || ""} />}
        {payHistoryError && (
          <div className="flex flex-wrap items-center justify-between gap-4 rounded-2xl border border-amber-200 bg-amber-50 px-4 py-4 text-sm text-amber-900" role="status">
            <span>{payHistoryError}</span>
            <Button variant="outline" size="sm" onClick={() => void load()}>
              <RefreshCw className="mr-2 h-4 w-4" />Try again
            </Button>
          </div>
        )}
        <ReadinessOverrideActions companyId={companyId} employeeId={employee.id} fallbackFocusRef={identityRef}
          employeeName={employeeName} gateEnforced={employee.readiness_gate_enforced === true} onUpdated={() => void load({ background: true })} />
        {activeTab !== 'documents' && <EmployeeIntakePanel key={`${companyId}:${employee.id}`} companyId={companyId} employee={employee} onUpdated={setEmployee} />}
        {(activeTab === 'overview' || activeTab === 'pay-setup') && (
          <EmployeeDocumentReadinessNotice readiness={employee.document_readiness} documentsHref={employeeDocumentsPath(companyId, employee.id, { returnTo })} />
        )}
        {activeTab === 'overview' && (
          <>
            <EmployeeContactCard
              key={`contact:${companyId}:${employee.id}`}
              employee={employee}
              companyId={companyId}
              audience="admin"
              canEdit={!readOnly}
              editRequest={contactEditRequest}
              onRecordChange={(updated, { emailChanged, savedFields }) => {
                setEmployee((current) => (current ? { ...current, ...updated } : current));
                if (emailChanged) setAppPanelVersion((version) => version + 1);
                if (savedFields.length > 0) void refreshIntakeReadiness(updated.id);
              }}
            />
            <EmployeeAppPanel
              key={`${companyId}:${employee.id}:${appPanelVersion}`}
              companyId={companyId}
              companyName={activeCompany?.name || ""}
              employeeId={employee.id}
              audience="admin"
              canEditContact={!readOnly}
              onEditContact={() => setContactEditRequest((request) => request + 1)}
            />
            <EmployeeTimeClockCard employee={employee} enabled={canManageTimekeeping} canEdit={!readOnly && canManageTimekeeping} />
            {employee.company_id === companyId && employee.id === employeeId && (
              <EmployeeFinalPayRehearsalPanel key={`final-pay:${companyId}:${employee.id}`} employee={employee} companyId={companyId} />
            )}
            <EmployeeOverview
              companyId={companyId}
              employee={employee}
              latestPay={latestPay}
              earliestPayDate={history.at(-1)?.pay_date}
              summary={summary}
              returnTo={currentPath}
            />
            {showStaffNotes && (
              <EmployeeNotesPanel
                key={`${companyId}:${employee.id}`}
                companyId={companyId}
                employeeId={employee.id}
                readOnly={readOnly}
                canRevealHidden={canRevealHiddenNotes}
                onCountChange={setNotesCount}
              />
            )}
            {employee.company_id === companyId && employee.id === employeeId && employee.employment_type !== 'contractor' && (
              <EmployeeTippedOccupations key={`tipped-occupations:${companyId}:${employee.id}`} employeeId={employee.id} companyId={companyId} readOnly={readOnly} />
            )}
          </>
        )}
        {activeTab === 'pay-setup' && employee.company_id === companyId && employee.id === employeeId && (
          <HrTaskCardSlot companyId={companyId} employeeId={employeeId} audience="staff" />
        )}
        {activeTab === 'pay-setup' && (
          <PaySetup
            readOnly={readOnly}
            companyId={companyId}
            w4SummaryEnabled={activeCompany?.w4_summary_enabled === true}
            w4DigitalEnabled={activeCompany?.w4_digital_enabled === true}
            w4AssistedSigningEnabled={activeCompany?.w4_assisted_signing_enabled === true}
            w9DigitalEnabled={activeCompany?.w9_digital_enabled === true}
            documentsHref={employeeDocumentsPath(companyId, employee.id, { returnTo })}
            employee={employee}
            editHref={employeeEditPath(companyId, employeeId, { returnTo: currentPath })}
            reviewNotes={reviewNotes}
            reviewSourceReferences={reviewSourceReferences}
            reviewEffectiveDates={reviewEffectiveDates}
            reviewBusyCode={reviewBusyCode}
            onReviewNoteChange={(code, value) => setReviewNotes((current) => ({ ...current, [code]: value }))}
            onReviewSourceReferenceChange={(code, value) => setReviewSourceReferences((current) => ({ ...current, [code]: value }))}
            onReviewEffectiveDateChange={(code, value) => setReviewEffectiveDates((current) => ({ ...current, [code]: value }))}
            onResolveReview={(item) => void resolveConfigurationReview(item)}
            onEmployeeReload={load}
            retirementYear={retirementYear}
          />
        )}
        {activeTab === 'documents' && (
          <div className="space-y-6">
            <EmployeeSignedFormsCard companyId={companyId} employeeId={employee.id} />
            <EmployeeDocumentsPanel employeeId={employee.id} isClient={false} canWrite={!readOnly}
              canReview={canReviewDocuments} onReadinessChange={handleDocumentReadinessChange} />
          </div>
        )}
        {activeTab === 'pay-history' && (
          <PayHistory companyId={companyId} report={payHistory} returnTo={currentPath} readOnly={readOnly} />
        )}
        {activeTab === 'hours-payroll' && <EmployeeHoursPayroll employeeId={employeeId} companyId={companyId} report={payHistory} returnTo={currentPath} />}
        {activeTab === 'activity' && <EmployeeActivity companyId={companyId} employee={employee} returnTo={currentPath} />}
      </div>
    </div>
  );
}

interface EmployeeOverviewProps {
  companyId: number;
  employee: Employee;
  latestPay: PayHistoryReport['history'][number] | undefined;
  earliestPayDate: string | undefined;
  summary: Record<string, number>;
  returnTo: string;
}

function EmployeeOverview({
  companyId,
  employee,
  latestPay,
  earliestPayDate,
  summary,
  returnTo,
}: EmployeeOverviewProps): ReactElement {
  const variableSalary = employee.employment_type === 'salary' && employee.salary_type === 'variable';
  const dates = employee.compensation_history?.effective_dates;
  const openPayroll = differingOpenPayroll(dates);
  const totalsDates = latestPay && earliestPayDate
    ? earliestPayDate === latestPay.pay_date
      ? `Paid ${formatDate(earliestPayDate)}`
      : `Paid ${formatDate(earliestPayDate)} – ${formatDate(latestPay.pay_date)}`
    : 'No payroll dates on record';
  return (
    <>
      <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
        <Metric icon={BadgeDollarSign} label="Current rate" value={variableSalary ? 'Set each pay period' : formatCurrency(Number(dates?.current_rate ?? employee.pay_rate) || 0)} detail={variableSalary ? 'Variable salary' : employee.employment_type === 'hourly' || (employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly') ? 'per hour' : employee.salary_type === 'per_period' || employee.employment_type === 'contractor' ? 'per pay period' : 'annual salary'} />
        {openPayroll && <Metric icon={BadgeDollarSign} label="Open payroll rate" value={openPayrollRateText(openPayroll)} detail={`${payrollDateRange(openPayroll)} payroll`} />}
        <Metric icon={Banknote} label="Recent gross" value={latestPay ? formatCurrency(latestPay.gross_pay) : 'No payroll yet'} detail={latestPay ? `Pay date ${formatDate(latestPay.pay_date)}` : 'No committed payroll records'} />
        <Metric icon={ReceiptText} label="Recorded gross" value={formatCurrency(numericValue(summary, 'gross_pay'))} detail={totalsDates} />
        <Metric icon={CalendarDays} label="Recorded net" value={formatCurrency(numericValue(summary, 'net_pay'))} detail={totalsDates} />
      </div>

      <div className="grid gap-6 lg:grid-cols-[minmax(0,1.35fr)_minmax(280px,0.75fr)]">
        <Card>
          <CardHeader className="flex-row items-center justify-between gap-4">
            <div><CardTitle>Recent payroll</CardTitle><p className="mt-2 text-sm text-neutral-500">Open the exact result or its source pay run.</p></div>
            <Link className="text-sm font-bold text-primary-700 hover:text-primary-900" to={employeePath(companyId, employee.id, 'pay-history', { returnTo })}>View all</Link>
          </CardHeader>
          <CardContent className="p-0">
            {latestPay ? (
              <div className="grid gap-4 px-4 py-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center sm:px-6">
                <div>
                  <div className="flex flex-wrap items-center gap-2"><p className="font-display text-lg font-bold text-neutral-950">{latestPay.period_description}</p><Badge variant={latestPay.record_type === 'native' ? 'default' : 'warning'}>{latestPay.source.label}</Badge></div>
                  <p className="mt-2 text-sm text-neutral-500">Pay date {formatDate(latestPay.pay_date)} · {formatCurrency(latestPay.net_pay)} net{latestPay.record_type === 'native' && latestPay.payment_delivery_method ? ` · ${latestPay.payment_delivery_method === 'direct_deposit' ? 'Direct deposit' : 'Paper check'}` : ''}</p>
                </div>
                <div className="flex flex-wrap gap-2">
                  <Link className="inline-flex min-h-11 items-center gap-1 rounded-full border border-neutral-300 px-4 text-sm font-semibold text-neutral-700 hover:border-primary-300 hover:text-primary-800" to={payHistoryRunPath(companyId, latestPay, returnTo)}>{latestPay.record_type === 'native' ? 'Pay run' : 'Imported pay run'} <ArrowRight className="h-4 w-4" /></Link>
                  {latestPay.record_type === 'native' && latestPay.pay_period_id && latestPay.payroll_item_id && <Link className="inline-flex min-h-11 items-center gap-1 rounded-full bg-primary-700 px-4 text-sm font-semibold text-white hover:bg-primary-800" to={payrollItemPath(companyId, latestPay.pay_period_id, latestPay.payroll_item_id, { returnTo })}>Payroll item <ArrowRight className="h-4 w-4" /></Link>}
                </div>
              </div>
            ) : <p className="px-6 py-8 text-sm text-neutral-500">No committed payroll records are available for this employee.</p>}
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Employment context</CardTitle></CardHeader>
          <CardContent className="space-y-4">
            <ContextRow label="Department" value={employee.department?.name || 'Not assigned'} />
            <ContextRow label="Job title" value={employee.job_title || 'Not recorded'} />
            <ContextRow label="Pay frequency" value={payFrequencyLabels[employee.pay_frequency] || employee.pay_frequency} />
            <div className="border-t border-neutral-100 pt-3">
              <ContextRow label="Paid by" value={employeePaymentDelivery(employee).label} />
              <p className="mt-2 text-xs leading-5 text-neutral-600">{employeePaymentDelivery(employee).detail} Each pay run can use a different method.</p>
            </div>
            <TaxFilingRow companyId={companyId} employee={employee} />
          </CardContent>
        </Card>
      </div>
      <EmployeeDeliveryConsentPanel summary={employee.delivery_consents} />
    </>
  );
}

interface PaySetupProps {
  readOnly: boolean;
  companyId: number;
  w4SummaryEnabled: boolean;
  w4DigitalEnabled: boolean;
  w4AssistedSigningEnabled: boolean;
  w9DigitalEnabled: boolean;
  documentsHref: string;
  employee: Employee;
  editHref: string;
  reviewNotes: Record<string, string>;
  reviewSourceReferences: Record<string, string>;
  reviewEffectiveDates: Record<string, string>;
  reviewBusyCode: string | null;
  onReviewNoteChange: (code: string, value: string) => void;
  onReviewSourceReferenceChange: (code: string, value: string) => void;
  onReviewEffectiveDateChange: (code: string, value: string) => void;
  onResolveReview: (item: ConfigurationReviewItem) => void;
  onEmployeeReload: () => Promise<void>;
  retirementYear?: number;
}

function PaySetup({ readOnly, companyId, w4SummaryEnabled, w4DigitalEnabled, w4AssistedSigningEnabled, w9DigitalEnabled, documentsHref, employee, editHref, reviewNotes, reviewSourceReferences, reviewEffectiveDates, reviewBusyCode, onReviewNoteChange, onReviewSourceReferenceChange, onReviewEffectiveDateChange, onResolveReview, onEmployeeReload, retirementYear }: PaySetupProps): ReactElement {
  const adjustmentCount = (employee.default_payroll_adjustments || []).filter((item) => item.active !== false).length;
  const wageRateCount = (employee.wage_rates || []).filter((item) => item.active !== false).length;
  const currentW4 = employee.current_w4_election;
  const upcomingW4 = employee.upcoming_w4_election;
  const hourly = employee.employment_type === 'hourly' || (employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly');
  const payRate = `${formatCurrency(Number(employee.pay_rate) || 0)}${hourly ? ' an hour' : ''}`;
  return (
    <div className="space-y-6">
      <EmployeePaymentMethodPanel key={employee.id} employee={employee} onEmployeeReload={onEmployeeReload} />
      {employee.configuration_source === 'quickbooks_history' && (
        <Card className={employee.configuration_review_status === 'needs_review' ? 'border-warning-200 bg-warning-50/40' : 'border-success-200 bg-success-50/40'}>
          <CardHeader className="flex-row items-start justify-between gap-4">
            <div>
              <CardTitle className="flex items-center gap-2">{employee.configuration_review_status === 'needs_review' ? <AlertTriangle className="h-5 w-5 text-warning-700" /> : <CheckCircle2 className="h-5 w-5 text-success-700" />}Imported setup review</CardTitle>
              <p className="mt-2 text-sm leading-6 text-neutral-600">Correct employee fields on the standard form, then document each manual verification here. Paid QuickBooks payroll remains locked.</p>
            </div>
            <Badge variant={employee.configuration_review_status === 'needs_review' ? 'warning' : 'success'}>{employee.configuration_review_status === 'needs_review' ? `${employee.configuration_review_items?.length || 0} open` : 'Complete'}</Badge>
          </CardHeader>
          <CardContent className="space-y-4">
            {(employee.configuration_review_items || []).map((item) => {
              const requiresCertificationEvidence = item.requires_certification_evidence === true || certificationReviewCodes.has(item.code);
              const readyToRecord = Boolean(reviewNotes[item.code]?.trim()) && (
                !requiresCertificationEvidence || Boolean(reviewSourceReferences[item.code]?.trim() && reviewEffectiveDates[item.code])
              );
              return (
                <div key={item.code} className="rounded-2xl border border-warning-200 bg-white p-4">
                  <p className="font-semibold text-neutral-950">{item.message}</p>
                  {item.fields.length > 0 && <p className="mt-2 text-xs font-semibold uppercase tracking-wide text-neutral-500">Review fields: {item.fields.map((field) => field.replaceAll('_', ' ')).join(', ')}</p>}
                  {!readOnly && requiresCertificationEvidence && (
                    <div className="mt-4 rounded-xl border border-primary-100 bg-primary-50/60 p-4">
                      <p className="text-sm font-semibold text-primary-950">Certification evidence</p>
                      <p className="mt-1 text-sm leading-6 text-primary-800">Use the current signed plan, employee form, loan statement, employer confirmation, or other authoritative record—not the predecessor configuration by itself.</p>
                      <div className="mt-3 grid gap-4 sm:grid-cols-[minmax(0,1fr)_minmax(180px,0.45fr)]">
                        <Input
                          id={`review-source-${item.code}`}
                          label="Source document or record"
                          maxLength={255}
                          value={reviewSourceReferences[item.code] || ''}
                          onChange={(event) => onReviewSourceReferenceChange(item.code, event.target.value)}
                          placeholder="Example: Signed 401(k) election dated 09/01/2026"
                        />
                        <Input
                          id={`review-effective-${item.code}`}
                          label="Effective date"
                          type="date"
                          value={reviewEffectiveDates[item.code] || ''}
                          onChange={(event) => onReviewEffectiveDateChange(item.code, event.target.value)}
                        />
                      </div>
                    </div>
                  )}
                  {!readOnly && <div className="mt-4 grid gap-4 lg:grid-cols-[minmax(0,1fr)_auto] lg:items-end">
                    <label className="block space-y-2">
                      <span className="block text-sm font-medium text-neutral-700">What was verified or corrected?</span>
                      <Textarea className="min-h-24 bg-white" value={reviewNotes[item.code] || ''} onChange={(event) => onReviewNoteChange(item.code, event.target.value)} placeholder="Example: Confirmed signed W-4 effective 01/01/2026 with the employer." />
                    </label>
                    <Button disabled={!readyToRecord || reviewBusyCode !== null} onClick={() => onResolveReview(item)}>{reviewBusyCode === item.code ? 'Recording…' : requiresCertificationEvidence ? 'Record certification' : 'Mark reviewed'}</Button>
                  </div>}
                </div>
              );
            })}
            <div className="flex flex-wrap items-center justify-between gap-3">
              <p className="text-sm text-neutral-600">Need to correct a date, address, W-4, rate, or recurring payroll item first?</p>
              {!readOnly && <Link className="inline-flex min-h-12 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 hover:border-primary-300 hover:text-primary-800" to={editHref}><Pencil className="h-4 w-4" />Edit employee setup</Link>}
            </div>
            {(employee.configuration_review_resolutions || []).length > 0 && (
              <div className="border-t border-neutral-200 pt-4">
                <p className="text-xs font-bold uppercase tracking-[0.12em] text-neutral-500">Completed review record</p>
                <div className="mt-3 space-y-3">
                  {(employee.configuration_review_resolutions || []).map((resolution) => (
                    <div key={resolution.id} className="rounded-xl border border-neutral-200 bg-white px-4 py-4 text-sm">
                      <p className="font-semibold text-neutral-900">{resolution.item_message}</p>
                      <p className="mt-1 leading-6 text-neutral-600">{resolution.resolution_note}</p>
                      {(resolution.source_reference || resolution.effective_on) && <p className="mt-2 text-xs font-medium text-neutral-600">Source: {resolution.source_reference || 'Not recorded'} · Effective {resolution.effective_on ? formatDate(resolution.effective_on) : 'date not recorded'}</p>}
                      <p className="mt-2 text-xs text-neutral-500">Reviewed {formatGuamDateTime(resolution.reviewed_at)} by {resolution.reviewed_by_name}</p>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </CardContent>
        </Card>
      )}
      <div className="grid gap-6 lg:grid-cols-[minmax(0,1.35fr)_minmax(280px,0.65fr)]">
      <Card>
        <CardHeader><CardTitle>Payroll setup</CardTitle><p className="mt-2 text-sm text-neutral-500">A readable summary of the values used when this employee enters a pay run.</p></CardHeader>
        <CardContent className="grid gap-4 sm:grid-cols-2">
          <ContextRow label="Worker type" value={employmentTypeLabels[employee.employment_type] || employee.employment_type} />
          <ContextRow label="Pay rate" capitalize={false} value={employee.employment_type === 'salary' && employee.salary_type === 'variable' ? 'Set each pay period' : payRate} />
          <ContextRow label="Pay frequency" value={payFrequencyLabels[employee.pay_frequency] || employee.pay_frequency} />
          <ContextRow label="Paid by" value={employeePaymentDelivery(employee).label} />
          {employee.employment_type === 'salary' && <ContextRow label="Salary treatment" value={employee.salary_type?.replace('_', ' ') || 'Not applicable'} />}
          <ContextRow label="Active wage rates" value={String(wageRateCount || 1)} />
          <ContextRow label="Recurring adjustments" value={String(adjustmentCount)} />
          <ContextRow label="Traditional retirement" value={retirementContributionSummary(employee.current_retirement_election, 'traditional', employee.retirement_rate)} />
          <ContextRow label="Roth retirement" value={retirementContributionSummary(employee.current_retirement_election, 'roth', employee.roth_retirement_rate)} />
        </CardContent>
      </Card>
      <Card className="border-primary-100 bg-primary-50/50">
        <CardContent className="p-6">
          <span className="flex h-11 w-11 items-center justify-center rounded-2xl bg-white text-primary-700 shadow-sm"><Settings2 className="h-5 w-5" /></span>
          <h2 className="mt-4 font-display text-xl font-extrabold tracking-tight text-neutral-950">Edit source settings</h2>
          <p className="mt-2 text-sm leading-6 text-neutral-600">Wage, tax, and other employee fields use the validated employee form. Payment method and retirement settings have their own controls here.</p>
          {!readOnly && <Link className="mt-4 inline-flex min-h-11 items-center gap-2 rounded-full bg-primary-700 px-4 text-sm font-semibold text-white hover:bg-primary-800" to={editHref}><Pencil className="h-4 w-4" />Edit payroll setup</Link>}
        </CardContent>
      </Card>
      </div>

      {employee.employment_type !== 'contractor' && <nav aria-label="Retirement setup steps" className="rounded-xl border border-neutral-200 bg-white p-4 text-sm leading-6"><p className="font-semibold text-neutral-900">401(k) setup has two parts</p><p className="mt-1 text-neutral-600">Contribution settings control each paycheck. Yearly checks confirm the records used for annual limits.</p><div className="mt-3 flex flex-wrap gap-x-6 gap-y-2"><a className="font-semibold text-primary-700 underline underline-offset-2" href="#retirement-plan">1 · Contribution settings</a><a className="font-semibold text-primary-700 underline underline-offset-2" href="#retirement-year-evidence">2 · Yearly checks</a></div></nav>}
      {employee.employment_type !== 'contractor' && <EmployeeRetirementElectionPanel employee={employee} onSaved={onEmployeeReload} />}
      {employee.employment_type !== 'contractor' && <EmployeeRetirementYearPanel key={`${employee.id}:${retirementYear || 'current'}`} employee={employee} initialYear={retirementYear} />}

      {!w9DigitalEnabled && employee.w9_intake_pending && (
        <ContractorOnboardingSection companyId={companyId} employeeId={employee.id} audience="staff" readOnly={readOnly}
          onEmployeeChanged={onEmployeeReload} />
      )}
      {employee.employment_type === 'contractor' && w9DigitalEnabled && (
        <Card>
          <CardContent className="pt-6">
            <ContractorW9Section
              companyId={companyId}
              employeeId={employee.id}
              audience="staff"
              readOnly={readOnly}
              defaultEmail={employee.email}
              onEmployeeChanged={onEmployeeReload}
            />
          </CardContent>
        </Card>
      )}
      {employee.employment_type !== 'contractor' && (
        w4SummaryEnabled ? (
          <EmployeeW4SummaryPanel
            key={`w4-summary:${companyId}:${employee.id}`}
            companyId={companyId}
            employeeId={employee.id}
            audience="admin"
            documentsHref={documentsHref}
          />
        ) : (
        <Card>
          <CardHeader className="flex-row items-start justify-between gap-4">
            <div>
              <CardTitle>W-4 election history</CardTitle>
              <p className="mt-2 text-sm leading-6 text-neutral-500">Payroll selects the election effective on each pay date. Prior elections are retained and cannot be overwritten.</p>
            </div>
            <span className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-emerald-50 text-emerald-700"><ShieldCheck className="h-5 w-5" /></span>
          </CardHeader>
          <CardContent>
            {upcomingW4 && (
              <div className="mb-4 rounded-2xl border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900">
                <span className="font-semibold">Upcoming election:</span> {filingStatusLabels[upcomingW4.filing_status] || upcomingW4.filing_status}, effective {formatDate(upcomingW4.effective_on)}.
              </div>
            )}
            {currentW4 ? (
              <div className="grid gap-4 md:grid-cols-[minmax(0,0.9fr)_minmax(0,1.1fr)]">
                <div className="rounded-2xl border border-primary-100 bg-primary-50/60 p-4">
                  <p className="text-xs font-bold uppercase tracking-[0.14em] text-primary-700">Current election</p>
                  <p className="mt-2 font-display text-xl font-extrabold text-neutral-950">{filingStatusLabels[currentW4.filing_status] || currentW4.filing_status}</p>
                  <p className="mt-2 text-sm text-neutral-600">Effective {formatDate(currentW4.effective_on)} · Form {currentW4.w4_form_version}</p>
                  <p className="mt-1 text-sm text-neutral-600">{formatCurrency(Number(currentW4.additional_withholding) || 0)} extra withholding per pay period</p>
                </div>
                <div className="space-y-3">
                  {(employee.w4_elections || []).map((election) => (
                    <div key={election.id} className="rounded-2xl border border-neutral-200 px-4 py-3">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <p className="text-sm font-semibold text-neutral-900">Effective {formatDate(election.effective_on)}</p>
                        <Badge variant={election.id === currentW4.id ? 'success' : 'default'}>{election.id === currentW4.id ? 'Current' : election.source.replace('_', ' ')}</Badge>
                      </div>
                      <p className="mt-1 text-sm text-neutral-600">{filingStatusLabels[election.filing_status] || election.filing_status} · {election.reason}</p>
                      <p className="mt-1 text-xs text-neutral-500">Recorded {formatGuamDateTime(election.created_at)}{election.created_by_name ? ` by ${election.created_by_name}` : ''}</p>
                    </div>
                  ))}
                </div>
              </div>
            ) : (
              <p className="rounded-2xl border border-amber-200 bg-amber-50 px-4 py-4 text-sm text-amber-900">No dated W-4 election is recorded yet. Edit this employee before the next payroll.</p>
            )}
          </CardContent>
        </Card>
        )
      )}
      {employee.employment_type !== 'contractor' && w4AssistedSigningEnabled && (
        <AssistedW4Section
          key={`assisted-w4:${companyId}:${employee.id}`}
          companyId={companyId}
          employeeId={employee.id}
          employeeName={`${employee.first_name} ${employee.last_name}`.trim()}
          employeeActive={employee.status === 'active'}
          audience="admin"
          w4AssistedSigningEnabled={w4AssistedSigningEnabled}
          w4DigitalEnabled={w4DigitalEnabled}
          readOnly={readOnly}
        />
      )}
    </div>
  );
}

function retirementContributionSummary(election: Employee['current_retirement_election'], bucket: 'traditional' | 'roth', legacyRate: number): string {
  if (!election) return `${(Number(legacyRate || 0) * 100).toFixed(2)}% · legacy setup`;
  if (!election.eligible || !election.participating) return 'Not participating';
  const type = election[`${bucket}_contribution_type`];
  return type === 'fixed'
    ? `${formatCurrency(Number(election[`${bucket}_amount`]))} per payroll`
    : `${(Number(election[`${bucket}_rate`]) * 100).toFixed(2)}% of eligible pay`;
}

interface PayHistoryProps {
  companyId: number;
  report: PayHistoryReport | null;
  returnTo: string;
  readOnly: boolean;
}

function PayHistory({ companyId, report, returnTo, readOnly }: PayHistoryProps): ReactElement {
  const [historyParams, setHistoryParams] = useSearchParams();
  const yearFilter = historyParams.get('history_year') || 'all';
  const sourceFilter = historyParams.get('history_source') || 'all';
  const setHistoryFilter = (key: string, value: string): void => {
    const next = new URLSearchParams(historyParams);
    if (value === 'all') next.delete(key); else next.set(key, value);
    setHistoryParams(next);
  };
  const [stubLoadingId, setStubLoadingId] = useState<number | null>(null);
  const [stubError, setStubError] = useState<string | null>(null);
  const [stubArtifact, setStubArtifact] = useState<PdfArtifact | null>(null);
  const years = useMemo(() => Array.from(new Set((report?.history || []).map((item) => item.pay_date.slice(0, 4)))).sort().reverse(), [report]);
  const visibleHistory = useMemo(() => (report?.history || []).filter((item) => {
    if (yearFilter !== 'all' && !item.pay_date.startsWith(yearFilter)) return false;
    if (sourceFilter === 'cornerstone' && item.record_type !== 'native') return false;
    if (sourceFilter === 'quickbooks' && item.record_type === 'native') return false;
    return true;
  }), [report, sourceFilter, yearFilter]);

  const viewStub = async (item: PayHistoryReport['history'][number]): Promise<void> => {
    if (!item.pay_period_id || !item.payroll_item_id) return;
    const { pay_period_id: payPeriodId, payroll_item_id: payrollItemId } = item;
    setStubLoadingId(payrollItemId);
    setStubError(null);
    try {
      const result = await forPurpose('view', () => payStubsApi.batchPdf(payPeriodId, [payrollItemId]));
      setStubArtifact({
        blob: result.blob,
        filename: result.filename || `paystub_${item.pay_date}_${item.payroll_item_id}.pdf`,
        title: `Pay stub · ${formatDate(item.pay_date)}`,
      });
    } catch (error) {
      setStubError(error instanceof Error ? error.message : 'Could not load this pay stub. Please try again.');
    } finally {
      setStubLoadingId(null);
    }
  };

  return (
    <><Card>
      <CardHeader className="gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div><CardTitle>Pay history</CardTitle><p className="mt-2 text-sm text-neutral-500">Every linked QuickBooks record and committed Cornerstone paycheck appears here. Imported records are locked and cannot be edited or recalculated.</p></div>
        {report && report.history.length > 0 && (
          <div className="grid min-w-0 grid-cols-1 gap-2 sm:grid-cols-2">
            <label className="min-w-0 text-xs font-semibold text-neutral-600">Year
              <select value={yearFilter} onChange={(event) => setHistoryFilter('history_year', event.target.value)} className="mt-1 block h-11 w-full min-w-0 max-w-full rounded-xl border border-neutral-300 bg-white px-3 text-sm font-medium text-neutral-900 sm:h-10">
                <option value="all">All years</option>
                {years.map((year) => <option key={year} value={year}>{year}</option>)}
              </select>
            </label>
            <label className="min-w-0 text-xs font-semibold text-neutral-600">Source
              <select value={sourceFilter} onChange={(event) => setHistoryFilter('history_source', event.target.value)} className="mt-1 block h-11 w-full min-w-0 max-w-full rounded-xl border border-neutral-300 bg-white px-3 text-sm font-medium text-neutral-900 sm:h-10">
                <option value="all">All sources</option>
                <option value="cornerstone">Cornerstone</option>
                <option value="quickbooks">QuickBooks / adjustments</option>
              </select>
            </label>
          </div>
        )}
      </CardHeader>
      <CardContent className="@container p-0">
        {stubError && <p role="alert" className="px-6 py-3 text-sm text-danger-700">{stubError}</p>}
        {!report ? (
          <p className="px-6 py-10 text-center text-sm text-amber-800">Pay history could not be loaded. Use Try again above without leaving this employee.</p>
        ) : report.history.length === 0 ? (
          <p className="px-6 py-10 text-center text-sm text-neutral-500">No committed payroll records are available for this employee.</p>
        ) : visibleHistory.length === 0 ? (
          <p className="px-6 py-10 text-center text-sm text-neutral-500">No payroll records match these filters.</p>
        ) : (
          <>
          <div className="divide-y divide-neutral-200 @min-[50rem]:hidden">
            {visibleHistory.map((item) => (
              <div key={item.key} className="space-y-3 px-4 py-4" role="group" aria-label={`Pay history for ${formatDate(item.pay_date)}`}>
                <div className="flex items-start justify-between gap-3">
                  <div className="min-w-0">
                    <p className="font-semibold text-neutral-950">{formatDate(item.pay_date)}</p>
                    {item.stub_corrected && <Badge variant="warning">Corrected</Badge>}
                    <Link className="mt-1 block text-sm font-medium text-primary-700" to={payHistoryRunPath(companyId, item, returnTo)}>{item.period_description}</Link>
                  </div>
                  <div className="text-right"><Badge variant={item.record_type === 'native' ? 'default' : 'warning'}>{item.source.label}</Badge>{item.basis_label && <p className="mt-1 text-xs text-neutral-600">{item.basis_label}</p>}</div>
                </div>
                <div className="grid grid-cols-2 gap-3 text-sm">
                  <div><p className="text-xs text-neutral-500">Gross</p><p className="font-medium whitespace-nowrap tabular-nums">{formatCurrency(item.gross_pay)}</p></div>
                  <div><p className="text-xs text-neutral-500">Net</p><p className="font-semibold whitespace-nowrap tabular-nums text-emerald-700">{formatCurrency(item.net_pay)}</p></div>
                  <div><p className="text-xs text-neutral-500">Deductions</p><p className="whitespace-nowrap tabular-nums">{formatCurrency(item.total_deductions)}</p></div>
                  <div><p className="text-xs text-neutral-500">Payment</p><p>{payrollPaymentLabel(item)}</p>{item.check_number && <p className="text-xs text-neutral-500">Check #{item.check_number}</p>}<PayHistoryLostCheckLink companyId={companyId} item={item} readOnly={readOnly} returnTo={returnTo} /></div>
                </div>
                <SavedHours item={item} />
                {item.net_pay > 0 && <p className="text-sm text-neutral-600">{paymentEvidenceLabel(item)}<ConfirmBankPaymentLink companyId={companyId} item={item} readOnly={readOnly} returnTo={returnTo} /></p>}
                <div className="grid grid-cols-2 gap-2">
                  {item.record_type === 'native' && item.pay_period_id && item.payroll_item_id && (item.check_number || item.gross_pay > 0 || item.net_pay > 0) && (
                    <Button variant="outline" size="sm" className="min-h-11" disabled={stubLoadingId !== null} onClick={() => void viewStub(item)} aria-label={`View stub for ${formatDate(item.pay_date)}`}>
                      {stubLoadingId === item.payroll_item_id ? 'Loading…' : 'View stub'}
                    </Button>
                  )}
                  <Link aria-label={`Open ${item.record_type === 'native' ? 'payroll item' : 'imported pay run'} for ${formatDate(item.pay_date)}`} className="inline-flex min-h-11 items-center justify-center gap-1 rounded-xl border border-primary-200 px-3 text-sm font-bold text-primary-700" to={item.record_type === 'native' && item.pay_period_id && item.payroll_item_id ? payrollItemPath(companyId, item.pay_period_id, item.payroll_item_id, { returnTo }) : payHistoryRunPath(companyId, item, returnTo)}>Open record <ArrowRight className="h-4 w-4" /></Link>
                </div>
              </div>
            ))}
          </div>
          <div className="hidden @min-[50rem]:block">
          <Table className="[&_td]:align-top [&_td]:px-2 [&_th]:px-2 [&_tr>*:first-child]:pl-4 [&_tr>*:last-child]:pr-4">
            <TableHeader><TableRow><TableHead>Pay date</TableHead><TableHead>Hours</TableHead><TableHead className="text-right">Gross</TableHead><TableHead className="text-right">Deductions</TableHead><TableHead className="text-right">Net</TableHead><TableHead>Payment</TableHead><TableHead className="text-right">Record</TableHead></TableRow></TableHeader>
            <TableBody striped>
              {visibleHistory.map((item) => (
                <TableRow key={item.key}>
                  <TableCell className="font-semibold text-neutral-950">
                    <span className="block whitespace-nowrap">{formatDate(item.pay_date)}</span>
                    {item.stub_corrected && <Badge variant="warning" className="mt-1">Corrected</Badge>}
                    <Link className="mt-1 block text-xs text-primary-700 hover:text-primary-900" to={payHistoryRunPath(companyId, item, returnTo)}>{item.period_description}</Link>
                    <div className="mt-1"><Badge variant={item.record_type === 'native' ? 'default' : 'warning'} wrap>{item.source.label}</Badge></div>
                    {item.basis_label && <span className="mt-1 block text-xs font-normal text-neutral-600">{item.basis_label}</span>}
                    {item.record_type === 'native' && item.pay_period_id && item.payroll_item_id && (item.check_number || item.gross_pay > 0 || item.net_pay > 0) && (
                      <Button variant="outline" size="sm" className="mt-2 whitespace-nowrap" disabled={stubLoadingId !== null} onClick={() => void viewStub(item)} aria-label={`View stub for ${formatDate(item.pay_date)}`}>
                        {stubLoadingId === item.payroll_item_id ? 'Loading…' : 'View stub'}
                      </Button>
                    )}
                  </TableCell>
                  <TableCell><SavedHours item={item} /></TableCell>
                  <TableCell className="text-right whitespace-nowrap tabular-nums">{formatCurrency(item.gross_pay)}</TableCell>
                  <TableCell className="text-right whitespace-nowrap tabular-nums">{formatCurrency(item.total_deductions)}</TableCell>
                  <TableCell className="text-right font-semibold whitespace-nowrap tabular-nums text-emerald-700">{formatCurrency(item.net_pay)}</TableCell>
                  <TableCell>{item.net_pay > 0 && <p className="text-xs text-neutral-500">{paymentEvidenceLabel(item)}<ConfirmBankPaymentLink companyId={companyId} item={item} readOnly={readOnly} returnTo={returnTo} /></p>}{payrollPaymentLabel(item)}{item.check_number && <span className="block text-xs text-neutral-500">Check #{item.check_number}</span>}<PayHistoryLostCheckLink companyId={companyId} item={item} readOnly={readOnly} returnTo={returnTo} /></TableCell>
                  <TableCell className="text-right"><div className="flex flex-wrap items-center justify-end gap-3">
                    <Link aria-label={`Open ${item.record_type === 'native' ? 'payroll item' : 'imported pay run'} for ${formatDate(item.pay_date)}`} className="inline-flex min-h-11 items-center gap-1 font-bold text-primary-700 hover:text-primary-900" to={item.record_type === 'native' && item.pay_period_id && item.payroll_item_id ? payrollItemPath(companyId, item.pay_period_id, item.payroll_item_id, { returnTo }) : payHistoryRunPath(companyId, item, returnTo)}>Open <ArrowRight className="h-4 w-4" /></Link>
                  </div></TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
          </div>
          </>
        )}
      </CardContent>
    </Card><PdfPreview artifact={stubArtifact} onClose={() => setStubArtifact(null)} /></>
  );
}

// A lost, stolen or damaged paper paycheck opens Lost check on its payday.
function PayHistoryLostCheckLink({ companyId, item, readOnly, returnTo }: { companyId: number; item: PayHistoryReport['history'][number]; readOnly: boolean; returnTo: string }) {
  if (readOnly || !payHistoryOffersLostCheck(item) || !item.pay_period_id || !item.payroll_item_id) return null;
  return <Link className="mt-1 flex min-h-11 items-center text-sm font-semibold text-primary-700 underline underline-offset-4 sm:min-h-0" aria-label={`${LOST_CHECK_LABEL} #${item.check_number} from ${formatDate(item.pay_date)}`} to={paycheckPath(companyId, item.pay_period_id, item.payroll_item_id, { lost: true, returnTo })}>{LOST_CHECK_LABEL}</Link>;
}

// Bank payments are confirmed on the pay run's Paychecks tab.
function ConfirmBankPaymentLink({ companyId, item, readOnly, returnTo }: { companyId: number; item: PayHistoryReport['history'][number]; readOnly: boolean; returnTo: string }) {
  if (readOnly || item.record_type !== 'native' || !item.pay_period_id || !needsBankPaymentConfirmation(item)) return null;
  return <Link className="mt-1 flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4 sm:min-h-0" aria-label={`Confirm bank payment for ${formatDate(item.pay_date)}`} to={payRunPath(companyId, item.pay_period_id, 'checks', { returnTo })}>Confirm bank payment</Link>;
}

function payHistoryRunPath(companyId: number, item: PayHistoryReport['history'][number], returnTo: string): string {
  if (item.record_type !== 'native') {
    return item.historical_pay_period_id
      ? importedPayRunPath(companyId, item.historical_pay_period_id, { returnTo })
      : returnTo;
  }
  return item.pay_period_id ? payRunPath(companyId, item.pay_period_id, 'overview', { returnTo }) : returnTo;
}

interface EmployeeActivityProps {
  companyId: number;
  employee: Employee;
  returnTo: string;
}

function EmployeeActivity({ companyId, employee, returnTo }: EmployeeActivityProps): ReactElement {
  const events = employee.status_history || [];
  return (
    <div className="grid gap-6 lg:grid-cols-[minmax(0,1.35fr)_minmax(280px,0.65fr)]">
      <RecordActivityTimeline companyId={companyId} recordId={employee.id} recordType="employees" />
      <div className="space-y-6">
        <Card>
          <CardHeader><CardTitle>Employment milestones</CardTitle><p className="mt-2 text-sm leading-6 text-neutral-500">Termination and reactivation events with their effective dates.</p></CardHeader>
          <CardContent>
            {events.length ? <ol className="space-y-4">{events.map((event) => <li key={event.id} className="border-l-2 border-primary-100 pl-4"><p className="font-semibold capitalize text-neutral-950">{event.event_type.replace('_', ' ')}</p><p className="mt-2 text-sm text-neutral-600">{event.previous_status} to {event.resulting_status}{event.reason_category ? ` · ${event.reason_category.replace('_', ' ')}` : ''}</p>{event.internal_notes && <p className="mt-2 text-sm leading-6 text-neutral-500">{event.internal_notes}</p>}<div className="mt-3 text-xs leading-5 text-neutral-500"><p className="font-semibold text-neutral-700">Effective {formatDate(event.effective_date)}</p><p>{formatGuamDateTime(event.created_at)}</p>{event.actor_name && <p>by {event.actor_name}</p>}</div></li>)}</ol> : <p className="text-sm leading-6 text-neutral-500">No termination or reactivation events have been recorded.</p>}
          </CardContent>
        </Card>
        <Card>
          <CardHeader><CardTitle>Classification history</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            {employee.classification_history?.previous_employee && <ClassificationLink label="Previous worker record" companyId={companyId} employee={employee.classification_history.previous_employee} returnTo={returnTo} />}
            {employee.classification_history?.next_employee && <ClassificationLink label="Next worker record" companyId={companyId} employee={employee.classification_history.next_employee} returnTo={returnTo} />}
            {!employee.classification_history?.previous_employee && !employee.classification_history?.next_employee && <p className="text-sm leading-6 text-neutral-500">No linked worker-classification transition is recorded.</p>}
          </CardContent>
        </Card>
      </div>
    </div>
  );
}

interface ClassificationLinkProps {
  label: string;
  companyId: number;
  employee: NonNullable<Employee['classification_history']>['previous_employee'];
  returnTo: string;
}

function ClassificationLink({ label, companyId, employee, returnTo }: ClassificationLinkProps): ReactElement | null {
  if (!employee) return null;
  return <Link to={employeePath(companyId, employee.id, 'activity', { returnTo })} className="group block rounded-xl border border-neutral-200 p-4 transition hover:border-primary-300 hover:bg-primary-50/40"><p className="text-xs font-bold uppercase tracking-wide text-neutral-400">{label}</p><p className="mt-2 font-semibold text-neutral-950 group-hover:text-primary-800">{employee.name}</p><p className="mt-2 text-xs capitalize text-neutral-500">{employee.tax_classification} · {employee.status}</p></Link>;
}

interface MetricProps {
  icon: typeof Banknote;
  label: string;
  value: string;
  detail: string;
}

function Metric({ icon: Icon, label, value, detail }: MetricProps): ReactElement {
  return <Card><CardContent className="p-4"><span className="flex h-10 w-10 items-center justify-center rounded-2xl bg-primary-50 text-primary-700"><Icon className="h-5 w-5" /></span><p className="mt-4 text-xs font-bold uppercase tracking-[0.12em] text-neutral-400">{label}</p><p className="mt-2 font-display text-2xl font-extrabold tracking-tight text-neutral-950">{value}</p><p className="mt-2 text-sm text-neutral-500">{detail}</p></CardContent></Card>;
}

interface ContextRowProps {
  label: string;
  value: string;
  capitalize?: boolean;
}

/**
 * The filing status payroll uses today (the current W-4 election), with what
 * is coming: a W-4 the worker sent that isn't applied yet, or an applied one
 * that starts later. Without the hint a just-sent W-4 looks ignored.
 */
function TaxFilingRow({ companyId, employee }: { companyId: number; employee: Employee }): ReactElement {
  const current = employee.current_w4_election?.filing_status || employee.filing_status;
  const label = (status: string): string => filingStatusLabels[status as keyof typeof filingStatusLabels] || status;
  const pending = employee.pending_w4_review;
  const upcoming = employee.upcoming_w4_election;
  return (
    <div>
      <ContextRow label="Tax filing" value={label(current)} />
      {pending ? (
        <p className="mt-2 text-xs leading-5 text-amber-800" data-testid="tax-filing-pending-w4">
          W-4 received {formatDate(pending.received_on)}, not yet applied. Payroll uses this status until it is.{' '}
          <Link className="font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-900" to={w4ReviewsPath(companyId, pending.id)}>Review the W-4</Link>
        </p>
      ) : upcoming && upcoming.filing_status !== current ? (
        <p className="mt-2 text-xs leading-5 text-neutral-600" data-testid="tax-filing-upcoming-w4">
          Changes to {label(upcoming.filing_status)} on {formatDate(upcoming.effective_on)}.
        </p>
      ) : null}
    </div>
  );
}

function ContextRow({ label, value, capitalize = true }: ContextRowProps): ReactElement {
  return <div><p className="text-xs font-bold uppercase tracking-[0.12em] text-neutral-400">{label}</p><p className={`mt-2 text-sm font-semibold text-neutral-800${capitalize ? ' capitalize' : ''}`}>{value}</p></div>;
}
import { differingOpenPayroll, openPayrollRateText, payrollDateRange } from '@/lib/pay-change';
