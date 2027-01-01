import { PriorProviderHistoryNotice } from '@/components/payroll/PriorProviderHistoryNotice';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { lazy, Suspense, useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import {
  Activity,
  ArrowLeft,
  ArrowRight,
  Banknote,
  CalendarCheck2,
  CheckCircle2,
  ClipboardList,
  FileClock,
  LockKeyhole,
  Printer,
  RefreshCw,
  ReceiptText,
  UsersRound,
} from 'lucide-react';
import { Link, Navigate, useLocation, useParams, useSearchParams } from 'react-router';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { useCompany } from '@/contexts/CompanyContext';
import { useAuth } from '@/contexts/AuthContext';
import { PayRunRecordHeader } from './pay-run/PayRunRecordHeader';
import { PayrollItemReviewDialog } from '@/components/payroll/PayrollItemReviewDialog';
import { PayrollCommitReceiptCard } from '@/components/payroll/PayrollCommitReceiptCard';
import type { PdfArtifact } from '@/components/documents/PdfPreview';
import { WorkspaceTabs } from '@/components/records/WorkspaceTabs';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { WorkspaceSkeleton } from '@/components/ui/skeleton';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { HelpTip } from '@/components/ui/help-tip';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { formatCurrency, formatDate, formatGuamDateTime } from '@/lib/utils';
import {
  currentAppPath,
  employeePath,
  payRunPath,
  payRunsPath,
  safeInternalReturnPath,
  type PayRunWorkspaceTab,
} from '@/lib/routes';
import { hoursSourceLabel } from '@/lib/importSources';
import { countActivePayrollChecks, parsePayRunId } from '@/lib/pay-run-filters';
import { inCheckOrderUntilNumbered, payRunPaymentDisplay } from '@/lib/payroll-payment-label';
import { parsePositiveRouteId } from '@/lib/route-params';
import { checksApi, payPeriodsApi } from '@/services/api';
import { forgetPayRunWorksheet, prefetchPayRunStatusReads, prefetchPayRunWorksheet } from './pay-run/prefetchPayRun';
import { useLinkedCheck } from '@/components/checks/useLinkedCheck';
import { PrintHistory } from '@/components/checks/PrintHistory';
import type { PromotedPaymentPreview } from '@/services/api';
import type { NonEmployeeCheck, PayPeriod, PayrollItem } from '@/types';

const loadPayPeriodDetail = () => import('@/pages/PayPeriodDetail');
const PayPeriodDetail = lazy(() => loadPayPeriodDetail().then((module) => ({ default: module.PayPeriodDetail })));
// Checks, Reports and Activity panels load only when their tab is opened.
const PayrollPreviewCard = lazy(() => import('@/components/payroll/PayrollPreviewCard').then((module) => ({ default: module.PayrollPreviewCard })));
const ReportsDownloadPanel = lazy(() => import('@/components/reports/ReportsDownloadPanel').then((module) => ({ default: module.ReportsDownloadPanel })));
const NonEmployeeChecksPanel = lazy(() => import('@/components/checks/NonEmployeeChecksPanel').then((module) => ({ default: module.NonEmployeeChecksPanel })));
const PaymentMethodDialog = lazy(() => import('@/components/payroll/PaymentMethodDialog').then((module) => ({ default: module.PaymentMethodDialog })));
const ChecksPanel = lazy(() => import('@/components/payroll/ChecksPanel').then((module) => ({ default: module.ChecksPanel })));
const UnifiedCheckPrintDialog = lazy(() => import('@/components/checks/UnifiedCheckPrintDialog').then((module) => ({ default: module.UnifiedCheckPrintDialog })));
const PdfPreview = lazy(() => import('@/components/documents/PdfPreview').then((module) => ({ default: module.PdfPreview })));
const PayRunFulfillmentPanel = lazy(() => import('@/components/payroll/fulfillment/PayRunFulfillmentPanel').then((module) => ({ default: module.PayRunFulfillmentPanel })));
const RecordActivityTimeline = lazy(() => import('@/components/records/RecordActivityTimeline').then((module) => ({ default: module.RecordActivityTimeline })));

const tabs: Array<{ id: PayRunWorkspaceTab; label: string; mobileLabel: string; icon: typeof ClipboardList }> = [
  { id: 'work', label: 'Payroll', mobileLabel: 'Payroll', icon: Banknote },
  { id: 'checks', label: 'Paychecks', mobileLabel: 'Paychecks', icon: Printer },
  { id: 'reports', label: 'Reports', mobileLabel: 'Reports', icon: ReceiptText },
  { id: 'activity', label: 'Activity', mobileLabel: 'Activity', icon: Activity },
];
const tabIds = new Set([...tabs.map((tab) => tab.id), 'overview']);

const runPurposeLabels: Record<string, string> = {
  regular: 'Regular payroll',
  off_cycle_tips: 'Off-cycle tips',
  bonus: 'Bonus',
  commission: 'Commission',
  correction: 'Correction',
  final: 'Final paycheck',
  adjustment: 'Adjustment',
};

export function PayRunWorkspace(): ReactElement {
  const { companyId: companyIdParam, id: idParam, tab: tabParam } = useParams<{
    companyId: string;
    id: string;
    tab?: string;
  }>();
  const companyId = parsePositiveRouteId(companyIdParam) ?? 0;
  const payRunId = parsePayRunId(idParam) ?? 0;
  const activeTab = tabIds.has(tabParam as PayRunWorkspaceTab) ? tabParam as PayRunWorkspaceTab : 'work';
  const location = useLocation();
  const { activeCompany } = useCompany();
  const [searchParams] = useSearchParams();
  const [payRun, setPayRun] = useState<(PayPeriod & { payroll_items?: PayrollItem[] }) | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [resolvedRouteKey, setResolvedRouteKey] = useState<string | null>(null);
  const loadRequestIdRef = useRef(0);
  const [processingRefreshToken, setProcessingRefreshToken] = useState(0);
  const routeKey = `${companyId}:${payRunId}`;
  const hasValidRouteIds = [companyId, payRunId].every((value) => Number.isInteger(value) && value > 0);
  // Read-only workspaces never open the processing worksheet, and only test
  // workspaces hold locked baseline runs, so neither starts the worksheet's reads early.
  const opensWorksheet = !(activeCompany?.id === companyId && !canWriteCompany(activeCompany));
  const prefetchScope = { opensWorksheet, testWorkspace: activeCompany?.id === companyId && activeCompany.test_workspace === true, activeTab };
  const prefetchScopeRef = useRef(prefetchScope);
  useEffect(() => { prefetchScopeRef.current = prefetchScope; });


  const load = useCallback(async (): Promise<void> => {
    const requestId = ++loadRequestIdRef.current;
    const isCurrentRequest = (): boolean => loadRequestIdRef.current === requestId;

    if (!hasValidRouteIds) {
      setPayRun(null);
      setError('This pay-run workspace link is invalid.');
      setResolvedRouteKey(routeKey);
      setLoading(false);
      return;
    }

    setLoading(true);
    setResolvedRouteKey(null);
    setError(null);
    setPayRun(null);
    const scope = prefetchScopeRef.current;
    const prefetchedWorksheet = scope.opensWorksheet && !scope.testWorkspace;
    if (prefetchedWorksheet) {
      void loadPayPeriodDetail().catch(() => {});
      prefetchPayRunWorksheet(payRunId);
    }
    try {
      const response = await payPeriodsApi.get(payRunId, companyId);
      // A replaced load never mounts its worksheet: drop what it started.
      if (!isCurrentRequest() && prefetchedWorksheet) forgetPayRunWorksheet(payRunId);
      if (isCurrentRequest()) {
        const run = response.pay_period;
        const worksheet = scope.opensWorksheet && run.test_workspace_role !== 'baseline' && run.status !== 'retired_history';
        // A retired or baseline run never opens the worksheet: drop what was started for it.
        if (!worksheet && prefetchedWorksheet) forgetPayRunWorksheet(payRunId);
        // Writers keep the Payroll section mounted (hidden) on every tab; read-only views show the receipt only there.
        prefetchPayRunStatusReads(run, companyId, { worksheet, receipt: worksheet || scope.activeTab === 'work' });
        setPayRun(response.pay_period);
        setResolvedRouteKey(routeKey);
      }
    } catch (loadError) {
      // A run that failed to open shows no worksheet.
      if (prefetchedWorksheet) forgetPayRunWorksheet(payRunId);
      if (isCurrentRequest()) {
        setError(loadError instanceof Error ? loadError.message : 'Could not load this pay-run workspace.');
        setResolvedRouteKey(routeKey);
      }
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  }, [companyId, hasValidRouteIds, payRunId, routeKey]);

  useEffect((): (() => void) => {
    void load();

    return (): void => {
      loadRequestIdRef.current += 1;
    };
  }, [load]);



  const handlePayRunChange = useCallback((updated: PayPeriod): void => {
    setPayRun((current) => current?.id === updated.id
      ? { ...current, ...updated, payroll_items: updated.payroll_items ?? current.payroll_items }
      : current);
  }, []);

  const handleChecksChange = useCallback((updated: PayPeriod): void => {
    handlePayRunChange(updated);
    setProcessingRefreshToken((token) => token + 1);
  }, [handlePayRunChange]);

  const payRunListFallback = Number.isInteger(companyId) && companyId > 0 ? payRunsPath(companyId) : '/pay-periods';
  const returnTo = safeInternalReturnPath(searchParams.get('return_to'), payRunListFallback);

  if (hasValidRouteIds && tabParam && (!tabIds.has(tabParam as PayRunWorkspaceTab) || tabParam === 'overview')) {
    return <Navigate to={`${payRunPath(companyId, payRunId, 'work')}${location.search}${location.hash}`} replace />;
  }

  const currentPath = currentAppPath(location.pathname, location.search);

  if (loading || resolvedRouteKey !== routeKey) {
    return <WorkspaceSkeleton label="Loading pay-run workspace" />;
  }

  if (!payRun || error) {
    return (
      <div className="p-4 sm:p-6 lg:p-8">
        <Card className="mx-auto max-w-2xl border-danger-200 bg-danger-50">
          <CardContent className="p-6">
            <p className="text-xs font-bold text-danger-700">Pay run unavailable</p>
            <h1 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-neutral-950">This pay-run workspace could not be opened</h1>
            <p className="mt-2 text-sm leading-6 text-neutral-700">{error || 'The pay run may have been removed, or the link may belong to another client.'}</p>
            <div className="mt-4 flex flex-wrap gap-4"><Button onClick={() => void load()}><RefreshCw className="mr-2 h-4 w-4" />Try again</Button><Link className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700" to={returnTo}><ArrowLeft className="h-4 w-4" />Back to pay runs</Link></div>
          </CardContent>
        </Card>
      </div>
    );
  }

  if (payRun.status === 'retired_history') return <div className="p-4 sm:p-6 lg:p-8">
    <Card><CardContent className="space-y-4 p-6">
      <h1 className="text-xl font-semibold">Paid by the previous provider</h1>
      <p className="text-sm leading-6">The previous provider already paid this payroll, so it is kept for reference and recorded in this client’s payroll history instead. It can’t be calculated, approved, committed or printed again here.</p>
      <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline" to={`/companies/${companyId}/prior-provider-history`}>Review prior-provider history</Link>
    </CardContent></Card>
  </div>;

  const isTrainingBaseline = payRun.test_workspace_role === 'baseline';
  const readOnlyWorkspace = activeCompany?.id === companyId && !canWriteCompany(activeCompany);
  const readOnlyMode: 'training_baseline' | 'backup_snapshot' | 'workspace_access' | null = isTrainingBaseline
    ? 'training_baseline'
    : readOnlyWorkspace
      ? activeCompany?.test_workspace_purpose === 'backup_snapshot' ? 'backup_snapshot' : 'workspace_access'
      : null;
  if (readOnlyMode && activeTab === 'checks' && readOnlyMode !== 'workspace_access') {
    return <Navigate to={payRunPath(companyId, payRunId, 'work', { returnTo })} replace />;
  }

  const items = [...(payRun.payroll_items || [])].sort((a, b) => (a.employee_name || '').localeCompare(b.employee_name || '') || a.id - b.id);
  const reportableItems = items.filter((item) => item.payroll_included !== false);
  const paycheckItems = inCheckOrderUntilNumbered(items);
  const navigation = <WorkspaceTabs label="Pay-run workspace sections" tabs={tabs.filter(tab => !(readOnlyMode && readOnlyMode !== 'workspace_access' && tab.id === 'checks')).map(tab => ({ ...tab, href: payRunPath(companyId, payRunId, tab.id, { returnTo }), count: tab.id === 'checks' ? items.filter(item => item.payroll_included !== false && (item.earnings_statement_eligible ?? (Number(item.gross_pay || 0) !== 0 || Number(item.net_pay || 0) !== 0 || Boolean(item.check_number)))).length : undefined }))} />;
  const activity = <PayRunActivity companyId={companyId} payRun={payRun} workspaceReturnTo={returnTo} />;
  const isPracticeRehearsal = activeCompany?.id === companyId && !activeCompany.demo && (activeCompany.test_workspace ?? activeCompany.payroll_environment === 'migration_rehearsal');
  const checks = <PayRunChecks readOnly={readOnlyMode === 'workspace_access'} companyId={companyId} payRun={payRun} items={paycheckItems} returnTo={currentPath} workspaceReturnTo={returnTo} onChanged={handleChecksChange} isRehearsal={isPracticeRehearsal} />;

  if (readOnlyMode) return <div>
    <PayRunRecordHeader payRun={payRun} client={activeCompany?.name} returnTo={returnTo} totals={<PayRunReadOnlyTotals items={reportableItems} />} attention={<span className="inline-flex items-center gap-2"><LockKeyhole className="h-4 w-4" aria-hidden="true" />{readOnlyMode === 'training_baseline' ? 'Locked reference history' : readOnlyMode === 'backup_snapshot' ? 'Read-only snapshot' : 'Read-only workspace'}<HelpTip label="read-only workspace">{isTrainingBaseline ? 'This copied payroll is view-only and preserves the year-to-date starting point for safe testing.' : companyReadOnlyMessage(activeCompany)}</HelpTip></span>} />
    {navigation}
    <h2 className="sr-only">{activeTab === 'reports' ? 'Reports' : activeTab === 'activity' ? 'Activity' : activeTab === 'checks' ? 'Paychecks' : 'Payroll'}</h2>
    <div className="min-h-[24rem] space-y-6 p-4 sm:p-6 lg:p-8">
      {activeTab === 'work' && <PayRunOverview companyId={companyId} payRun={payRun} items={reportableItems} returnTo={currentPath} workspaceReturnTo={returnTo} readOnlyMode={readOnlyMode} />}
      <Suspense fallback={<WorkspaceLoader label="Loading this section" minHeightClassName="min-h-[12rem]" />}>
        {activeTab === 'checks' && checks}
        {activeTab === 'activity' && activity}
        {activeTab === 'reports' && (payRun.status !== 'draft' && reportableItems.length ? <ReportsDownloadPanel readOnly payPeriodId={payRun.id} payPeriodStatus={payRun.status} payDate={payRun.pay_date} /> : <p className="text-sm text-neutral-600">Reports are available after payroll is calculated.</p>)}
      </Suspense>
    </div>
  </div>;

  return <Suspense fallback={<WorkspaceSkeleton label="Loading payroll processing tools" />}>
    {payRun.prior_provider_history_available && <div className="px-4 pt-4 sm:px-6 lg:px-8"><PriorProviderHistoryNotice companyId={companyId} /></div>}
    <PayPeriodDetail key={`${companyId}:${payRunId}`} activeTab={activeTab} initialPayPeriod={payRun} onPayPeriodChange={handlePayRunChange} refreshToken={processingRefreshToken} navigation={navigation} checksContent={({ searchTerm, onChecksLoaded, refreshToken }) => <PayRunChecks readOnly={false} companyId={companyId} payRun={payRun} items={paycheckItems} returnTo={currentPath} workspaceReturnTo={returnTo} onChanged={handleChecksChange} isRehearsal={isPracticeRehearsal} searchTerm={searchTerm} onChecksLoaded={onChecksLoaded} externalRefreshToken={refreshToken} showDraftPaymentControls={false} />} activityContent={activity} />
  </Suspense>;
}

interface PayRunOverviewProps {
  companyId: number;
  payRun: PayPeriod;
  items: PayrollItem[];
  returnTo: string;
  workspaceReturnTo: string;
  readOnlyMode: 'training_baseline' | 'backup_snapshot' | 'workspace_access' | null;
}

function PayRunOverview({ companyId, payRun, items, returnTo, workspaceReturnTo, readOnlyMode }: PayRunOverviewProps): ReactElement {
  const [reviewingItem, setReviewingItem] = useState<PayrollItem | null>(null);
  const readOnly = readOnlyMode !== null;
  const recordsTitle = readOnlyMode === 'training_baseline'
    ? 'Locked reference records'
    : readOnlyMode === 'backup_snapshot' || readOnlyMode === 'workspace_access'
      ? 'Read-only payroll records'
      : 'Payroll records';
  const recordsDescription = readOnlyMode === 'training_baseline'
    ? 'These verified results provide year-to-date context and cannot be edited.'
    : readOnlyMode === 'backup_snapshot'
      ? 'This sealed backup is preserved for review and recovery. It cannot be changed.'
      : readOnlyMode === 'workspace_access' ? 'You can review payroll records and reports. Processing changes are unavailable with your current workspace access.'
      : 'Open an employee or the exact calculated result.';
  return (
    <>
      <PayrollItemReviewDialog companyId={companyId} payRunId={payRun.id} item={reviewingItem} returnTo={returnTo} onClose={() => setReviewingItem(null)} />
      {payRun.status === 'committed' && (
        <PayrollCommitReceiptCard
          audience="staff"
          companyId={companyId}
          payPeriodId={payRun.id}
          status={payRun.status}
          correctionStatus={payRun.correction_status}
          voidedAt={payRun.voided_at}
        />
      )}


      <div className="grid gap-6 lg:grid-cols-[minmax(0,1.4fr)_minmax(280px,0.7fr)]">
        <Card>
          <CardHeader className="flex-row items-center justify-between gap-4"><div><CardTitle>{recordsTitle}</CardTitle><p className="mt-2 text-sm text-neutral-500">{recordsDescription}</p></div>{!readOnly && <Link className="text-sm font-bold text-primary-700 hover:text-primary-900" to={payRunPath(companyId, payRun.id, 'work', { returnTo })}>Process payroll</Link>}</CardHeader>
          <CardContent className="p-0">
            {items.length ? <div className="divide-y divide-neutral-100">{items.slice(0, 10).map((item) => <div key={item.id} className="grid gap-4 px-4 py-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center sm:px-6"><div><Link className="font-semibold text-neutral-950 hover:text-primary-800" to={employeePath(companyId, item.employee_id, 'overview', { returnTo })}>{item.employee_name}</Link><p className="mt-2 text-xs text-neutral-600"><span className="capitalize">{item.employment_type}</span> · {hoursSourceLabel(item.import_source || item.timekeeping_source)}</p></div><div className="flex items-center gap-4"><div className="text-right"><p className="font-semibold text-neutral-950">{formatCurrency(Number(item.net_pay || 0))}</p><p className="text-xs text-neutral-600">{formatCurrency(Number(item.gross_pay || 0))} gross</p></div>{(!readOnly || readOnlyMode === 'workspace_access') && <button type="button" aria-label={`Open payroll item for ${item.employee_name}`} className="inline-flex min-h-11 items-center gap-1 rounded-full border border-neutral-300 px-4 text-sm font-bold text-primary-700 hover:border-primary-300 hover:bg-primary-50" onClick={() => setReviewingItem(item)}>Open <ArrowRight className="h-4 w-4" /></button>}</div></div>)}</div> : readOnly ? <div className="px-6 py-10 text-center text-sm text-neutral-500">No payroll records were preserved for this period.</div> : <WorkspaceEmptyState icon={UsersRound} message="No payroll records have been added to this run yet." actionLabel="Process payroll" actionHref={payRunPath(companyId, payRun.id, 'work', { returnTo: workspaceReturnTo })} />}
          </CardContent>
        </Card>
        <div className="space-y-6">
          <Card><CardHeader><CardTitle>Run context</CardTitle></CardHeader><CardContent className="space-y-4"><ContextRow label="Pay date" value={formatDate(payRun.pay_date)} /><ContextRow label="Run purpose" value={runPurposeLabels[payRun.run_purpose] || payRun.run_purpose} /><ContextRow label="Base salary" value={payRun.includes_base_salary ? 'Included' : 'Excluded'} /><ContextRow label="Recurring employee setup" value={payRun.includes_recurring_items ? 'Included' : 'Excluded'} /><ContextRow label="Cycle" value={payRun.cycle || 'regular'} /></CardContent></Card>
          {payRun.notes && <Card className="border-blue-100 bg-blue-50/60"><CardContent className="p-4"><p className="text-xs font-bold text-blue-700">Pay-run notes</p><p className="mt-2 whitespace-pre-wrap text-sm leading-6 text-blue-950">{payRun.notes}</p></CardContent></Card>}
        </div>
      </div>
    </>
  );
}

function PayRunReadOnlyTotals({ items }: { items: PayrollItem[] }): ReactElement {
  const totalGross = items.reduce((sum, item) => sum + Number(item.gross_pay || 0), 0);
  const totalNet = items.reduce((sum, item) => sum + Number(item.net_pay || 0), 0);
  const hasCorrectionPayBasisHold = items.some(item => item.correction_pay_basis_hold);
  const sourceCount = new Set(items.map((item) => item.import_source || item.timekeeping_source || 'manual')).size;
  return (
      <div className="grid grid-cols-2 divide-neutral-200 border-t border-neutral-200 py-3 sm:grid-cols-4 sm:divide-x">
        <Metric icon={UsersRound} label="Payroll records" value={String(items.length)} detail="Employees and contractors" />
        <Metric icon={Banknote} label={hasCorrectionPayBasisHold ? "Saved gross payroll" : "Gross payroll"} value={formatCurrency(totalGross)} detail={hasCorrectionPayBasisHold ? "Retained amounts · correction pay setup review required" : "Before taxes and deductions"} />
        <Metric icon={ReceiptText} label={hasCorrectionPayBasisHold ? "Saved net payroll" : "Net payroll"} value={formatCurrency(totalNet)} detail={hasCorrectionPayBasisHold ? "Saved amounts, not a new-pay forecast" : "Employee and contractor payments"} />
        <Metric icon={FileClock} label="Input sources" value={String(sourceCount)} detail="Import, timekeeping, or manual" />
      </div>
  );
}

interface PayRunChecksProps {
  externalRefreshToken?: number;
  showDraftPaymentControls?: boolean;
  searchTerm?: string;
  onChecksLoaded?: (checks: NonEmployeeCheck[]) => void;
  readOnly: boolean;
  companyId: number;
  payRun: PayPeriod;
  items: PayrollItem[];
  returnTo: string;
  workspaceReturnTo: string;
  onChanged: (payRun: PayPeriod) => void;
  isRehearsal: boolean;
}

function PayRunChecks({ externalRefreshToken = 0, showDraftPaymentControls = true, searchTerm, onChecksLoaded, readOnly, companyId, payRun, items, returnTo, workspaceReturnTo, onChanged, isRehearsal }: PayRunChecksProps): ReactElement {
  const { isAdmin } = useAuth();
  const linkedCheck = useLinkedCheck();
  const paymentListRef = useRef<HTMLDivElement>(null);
  const linkedPaymentId = readOnly ? linkedCheck.linkedCheckId : null;
  const linkedPaymentExists = linkedPaymentId !== null && items.some(item => item.id === linkedPaymentId);
  useEffect(() => {
    if (!linkedPaymentExists) return;
    const rows = paymentListRef.current?.querySelectorAll<HTMLElement>('[data-linked-payment]');
    const visible = Array.from(rows ?? []).find(row => row.getClientRects().length > 0);
    visible?.scrollIntoView?.({ block: 'center' });
  }, [linkedPaymentExists, linkedPaymentId, payRun.id]);
  const [checkPrintOpen, setCheckPrintOpen] = useState(false);
  const [mockPreviewBusy, setMockPreviewBusy] = useState(false);
  const [mockPreviewError, setMockPreviewError, mockPreviewErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [mockPreview, setMockPreview] = useState<PdfArtifact | null>(null);
  const [checkPrintRefreshToken, setCheckPrintRefreshToken] = useState(0);
  const effectiveCheckRefreshToken = checkPrintRefreshToken + externalRefreshToken;
  const [hasNonEmployeeChecks, setHasNonEmployeeChecks] = useState<boolean | null>(null);
  const [printRefreshError, setPrintRefreshError, printRefreshErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const refreshRequestIdRef = useRef(0);
  const [reviewingItem, setReviewingItem] = useState<PayrollItem | null>(null);
  const [switchItem, setSwitchItem] = useState<PayrollItem | null>(null);
  const [paymentPreview, setPaymentPreview] = useState<PromotedPaymentPreview | null>(null);
  const [paymentPreviewBusy, setPaymentPreviewBusy] = useState(false);
  const [paymentPreviewError, setPaymentPreviewError, paymentPreviewErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [paymentDialogOpen, setPaymentDialogOpen] = useState(false);
  const [paymentStartingNumber, setPaymentStartingNumber] = useState('');
  const [paymentCheckDate, setPaymentCheckDate] = useState('');
  const [paymentConfirmed, setPaymentConfirmed] = useState(false);
  const [paymentBusy, setPaymentBusy] = useState(false);
  const [paymentError, setPaymentError, paymentErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [paymentNotice, setPaymentNotice] = useState<string | null>(null);
  const mockPreviewEligible = items.filter((item) => !item.voided && item.effective_payment_delivery_method !== 'direct_deposit' && Number(item.net_pay || 0) > 0).length;
  const canPreviewMockChecks = isRehearsal && (payRun.status === 'calculated' || payRun.status === 'approved');
  const recordOnlyPromoted = !isRehearsal && payRun.status === 'committed' &&
    Boolean(payRun.promotion_source_pay_period_id) && payRun.promotion_payment_disposition === 'record_only' &&
    countActivePayrollChecks(items) === 0;

  useEffect(() => {
    setPaymentPreview(null);
    setPaymentPreviewError(null);
    if (!recordOnlyPromoted || !isAdmin) return;

    let active = true;
    setPaymentPreviewBusy(true);
    void payPeriodsApi.promotedPaymentPreview(payRun.id).then((response) => {
      if (!active) return;
      setPaymentPreview(response.promoted_payment);
      setPaymentStartingNumber(response.promoted_payment.suggested_first_check_number || String(response.promoted_payment.current_next_check_number));
    }).catch((error) => {
      if (active) setPaymentPreviewError(error instanceof Error ? error.message : 'Could not verify this promoted payroll.');
    }).finally(() => {
      if (active) setPaymentPreviewBusy(false);
    });

    return () => { active = false; };
  }, [isAdmin, payRun.id, recordOnlyPromoted, setPaymentPreviewError]);

  const previewMockChecks = async () => {
    if (!canPreviewMockChecks || mockPreviewEligible === 0 || mockPreviewBusy) return;
    setMockPreviewBusy(true);
    setMockPreviewError(null);
    try {
      const result = await checksApi.rehearsalPreviewPdf(payRun.id);
      setMockPreview({
        blob: result.blob,
        filename: result.filename || 'void_rehearsal_checks.pdf',
        title: 'Preview rehearsal checks',
        note: 'Every check is marked VOID. This rehearsal copy cannot be used for payment. Review here, then print on plain paper or download a copy.',
      });
    } catch (error) {
      setMockPreviewError(error instanceof Error ? error.message : 'Could not prepare the rehearsal checks.');
    } finally {
      setMockPreviewBusy(false);
    }
  };

  useEffect(() => {
    setHasNonEmployeeChecks(null);
    if (payRun.status !== 'committed') return;
    let active = true;
    void checksApi.printQueue(payRun.id).then((queue) => {
      if (active) setHasNonEmployeeChecks(queue.items.some((item) => item.kind === 'non_employee' && item.status !== 'voided'));
    }).catch(() => {
      if (active) setHasNonEmployeeChecks(null);
    });
    return () => { active = false; };
  }, [payRun.id, payRun.status, effectiveCheckRefreshToken]);

  const getCurrentPayRunSummary = async (): Promise<PayPeriod | null> => {
    const requestId = ++refreshRequestIdRef.current;
    try {
      const updated = await payPeriodsApi.get(payRun.id, companyId);
      return refreshRequestIdRef.current === requestId ? updated.pay_period : null;
    } catch (error) {
      if (refreshRequestIdRef.current !== requestId) return null;
      throw error;
    }
  };

  const refreshPayRunSummary = async (): Promise<void> => {
    try {
      const updated = await getCurrentPayRunSummary();
      if (!updated) return;
      onChanged(updated);
      setPrintRefreshError(null);
    } catch {
      setPrintRefreshError('The check action succeeded, but the pay-run summary could not refresh. Reopen this run to see the latest status.');
    }
  };

  const handlePrintConfirmed = () => {
    setCheckPrintRefreshToken((value) => value + 1);
    void refreshPayRunSummary();
  };

  const resetPaymentDialog = () => {
    setPaymentDialogOpen(false);
    setPaymentCheckDate('');
    setPaymentConfirmed(false);
    setPaymentError(null);
  };

  const preparePromotedPayment = async () => {
    if (readOnly || !paymentPreview?.eligible || !paymentCheckDate || !paymentStartingNumber || !paymentConfirmed) return;
    setPaymentBusy(true);
    setPaymentError(null);
    try {
      const response = await payPeriodsApi.preparePromotedPayment(payRun.id, {
        acknowledgement: 'PREPARE PROMOTED PAYROLL FOR PAYMENT',
        starting_check_number: paymentStartingNumber,
        check_date: paymentCheckDate,
      });
      refreshRequestIdRef.current += 1;
      onChanged(response.pay_period);
      setPaymentPreview(response.promoted_payment);
      setPaymentNotice(response.promoted_payment.paper_check_count === 1
        ? '1 check is numbered and ready to review and print.'
        : `${response.promoted_payment.paper_check_count} checks are numbered and ready to review and print.`);
      setCheckPrintRefreshToken((value) => value + 1);
      resetPaymentDialog();
      setCheckPrintOpen(true);
    } catch (error) {
      setPaymentError(error instanceof Error ? error.message : 'Could not prepare this promoted payroll for payment.');
    } finally {
      setPaymentBusy(false);
    }
  };

  const paymentRecords = <div ref={paymentListRef}>
    {items.length ? (
            <>
            <div className="divide-y divide-neutral-200 sm:hidden">
              {items.map((item) => {
                const display = payRunPaymentDisplay(item, { committed: payRun.status === 'committed', rehearsal: isRehearsal, canPreview: canPreviewMockChecks });
                return (
                  <div key={item.id} data-linked-payment={linkedPaymentId === item.id ? '' : undefined}
                    className={`space-y-3 px-4 py-4 ${linkedPaymentId === item.id ? 'bg-primary-50 ring-2 ring-inset ring-primary-300' : ''}`} role="group" aria-label={`Payment record for ${item.employee_name}`}>
                    <div className="flex items-start justify-between gap-3">
                      <div className="min-w-0">
                        <Link className="font-semibold text-primary-700 hover:text-primary-900" to={employeePath(companyId, item.employee_id, 'overview', { returnTo })}>{item.employee_name}</Link>
                        <p className="mt-1 text-xs text-neutral-600">{display.description}</p>
                      </div>
                      <Badge variant={display.tone}>{display.status}</Badge>
                    </div>
                    <div className="grid grid-cols-2 gap-3 text-sm">
                      <div><p className="text-xs text-neutral-600">Gross</p><p className="font-medium tabular-nums text-neutral-900">{formatCurrency(Number(item.gross_pay || 0))}</p></div>
                      <div><p className="text-xs text-neutral-600">Net</p><p className="font-semibold tabular-nums text-neutral-900">{formatCurrency(Number(item.net_pay || 0))}</p></div>
                    </div>
                    <div className="grid grid-cols-2 gap-2">
                      {!readOnly && (payRun.status === 'committed' || showDraftPaymentControls) && display.canChange && <Button size="sm" variant="outline" aria-label={`Change payment method for ${item.employee_name}`} onClick={() => setSwitchItem(item)}>Change payment method</Button>}
                      <button type="button" className="inline-flex min-h-11 items-center justify-center gap-1 rounded-xl border border-primary-200 px-3 text-sm font-bold text-primary-700" onClick={() => setReviewingItem(item)}>Open record <ArrowRight className="h-4 w-4" /></button>
                    </div>
                  </div>
                );
              })}
            </div>
            <div className="hidden sm:block">
            <Table>
              <TableHeader><TableRow><TableHead>Employee</TableHead><TableHead>Payment method</TableHead><TableHead>Check / stub</TableHead><TableHead>Status</TableHead><TableHead>Gross</TableHead><TableHead>Net</TableHead><TableHead className="text-right">Actions</TableHead></TableRow></TableHeader>
              <TableBody striped>
                {items.map((item) => {
                  const display = payRunPaymentDisplay(item, { committed: payRun.status === 'committed', rehearsal: isRehearsal, canPreview: canPreviewMockChecks });
                  return (
                    <TableRow key={item.id} data-linked-payment={linkedPaymentId === item.id ? '' : undefined}
                      className={linkedPaymentId === item.id ? '!bg-primary-50 ring-2 ring-inset ring-primary-300' : undefined}>
                      <TableCell><Link className="font-semibold text-primary-700 hover:text-primary-900" to={employeePath(companyId, item.employee_id, 'overview', { returnTo })}>{item.employee_name}</Link></TableCell>
                      <TableCell>{display.method}</TableCell>
                      <TableCell>{display.check}</TableCell>
                      <TableCell><Badge variant={display.tone}>{display.status}</Badge></TableCell>
                      <TableCell>{formatCurrency(Number(item.gross_pay || 0))}</TableCell>
                      <TableCell>{formatCurrency(Number(item.net_pay || 0))}</TableCell>
                      <TableCell className="text-right">
                        <div className="flex flex-wrap justify-end gap-2">
                          {!readOnly && (payRun.status === 'committed' || showDraftPaymentControls) && display.canChange && (
                            <Button size="sm" variant="outline" aria-label={`Change payment method for ${item.employee_name}`} onClick={() => setSwitchItem(item)}>Change payment method</Button>
                          )}
                          <button type="button" className="inline-flex min-h-11 items-center gap-1 font-bold text-primary-700 hover:text-primary-900" onClick={() => setReviewingItem(item)}>Open <ArrowRight className="h-4 w-4" /></button>
                        </div>
                      </TableCell>
                    </TableRow>
                  );
                })}
              </TableBody>
            </Table>
            </div>
            </>
          ) : <WorkspaceEmptyState icon={Printer} message="No checks or payment records are available for this run." actionLabel="Back to overview" actionHref={payRunPath(companyId, payRun.id, 'overview', { returnTo: workspaceReturnTo })} />}
  </div>;

  return (
    <>
      {/* Not only committed runs: a run reopened unpaid keeps its cancelled
          steps and proof history. The panel hides itself when there is none. */}
      {!isRehearsal && (
        <Suspense fallback={null}><PayRunFulfillmentPanel key={`${companyId}:${payRun.id}:${payRun.status}`} companyId={companyId} payPeriodId={payRun.id} /></Suspense>
      )}
      <PayrollPreviewCard key={payRun.id} payPeriod={payRun} onDownloaded={refreshPayRunSummary} />
      <PayrollItemReviewDialog companyId={companyId} payRunId={payRun.id} item={reviewingItem} returnTo={returnTo} onClose={() => setReviewingItem(null)} />
      {mockPreview && <PdfPreview artifact={mockPreview} onClose={() => setMockPreview(null)} />}
      {paymentNotice && (
        <ActionFeedback tone="success" message={paymentNotice}><strong>Ready to print.</strong> {paymentNotice}</ActionFeedback>
      )}
      {recordOnlyPromoted && (
        <Card className="border-amber-200 bg-amber-50/70">
          <CardContent className="flex flex-col gap-4 p-5 sm:flex-row sm:items-center sm:justify-between">
            <div className="max-w-3xl">
              <p className="text-xs font-bold text-amber-800">Promoted payroll is recorded but unpaid</p>
              <h2 className="mt-2 text-lg font-semibold text-neutral-950">Prepare the original checks before printing</h2>
              <p className="mt-2 text-sm leading-6 text-neutral-700">
                This payroll was copied as a historical record, so check numbers were intentionally left blank. Preparing it assigns paper-check numbers once without recalculating pay or adding YTD, loan, or liability amounts again.
              </p>
              {!isAdmin && <p className="mt-2 text-sm font-medium text-amber-900">Ask an organization administrator to prepare this payroll. Accountants and managers can use the normal check workflow after that.</p>}
              {paymentPreviewBusy && <p role="status" className="mt-2 text-sm text-neutral-600">Verifying that this payroll has no prior payment activity…</p>}
              {paymentPreviewError && <ActionFeedback retryKey={paymentPreviewErrorFeedbackAttempt} tone="error" message={paymentPreviewError} />}
              {paymentPreview && !paymentPreview.eligible && <ul className="mt-2 list-disc space-y-1 pl-5 text-sm text-danger-700">{paymentPreview.blockers.map(blocker => <li key={blocker}>{blocker}</li>)}</ul>}
            </div>
            {!readOnly && isAdmin && (
              <Button
                className="shrink-0"
                onClick={() => setPaymentDialogOpen(true)}
                disabled={paymentPreviewBusy || !paymentPreview?.eligible}
              >
                Prepare checks for payment
              </Button>
            )}
          </CardContent>
        </Card>
      )}
      <Card>
        <CardHeader className="flex-row items-start justify-between gap-4">
          <div>
            <CardTitle>Checks and direct deposit</CardTitle>
            <p className="mt-2 text-sm text-neutral-500">{isRehearsal ? 'Preview VOID-marked rehearsal checks, then print on plain paper or download the PDF. These documents are not payments.' : 'Paper checks and direct-deposit stubs are separate. Printing a stub does not initiate a bank transfer.'}</p>
            {printRefreshError && <ActionFeedback retryKey={printRefreshErrorFeedbackAttempt} tone="error" message={printRefreshError} />}
            {mockPreviewError && <ActionFeedback retryKey={mockPreviewErrorFeedbackAttempt} tone="error" message={mockPreviewError} />}
          </div>
          {canPreviewMockChecks && (
            <Button onClick={() => void previewMockChecks()} disabled={mockPreviewBusy || mockPreviewEligible === 0}>
              <Printer className="mr-2 h-4 w-4" />{mockPreviewBusy ? 'Preparing…' : 'Preview rehearsal checks'}
            </Button>
          )}
          {!readOnly && !isRehearsal && payRun.status === 'committed' && (
            <Button onClick={() => setCheckPrintOpen(true)} disabled={countActivePayrollChecks(items) === 0 && hasNonEmployeeChecks !== true}>
              <Printer className="mr-2 h-4 w-4" />Print checks
            </Button>
          )}
        </CardHeader>
        {isRehearsal && (
          <div role="note" className="mx-4 mb-4 rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-950 sm:mx-6">
            <strong>Rehearsal only.</strong> {canPreviewMockChecks ? `The PDF marks every check VOID. ${mockPreviewEligible} positive-net paper check${mockPreviewEligible === 1 ? '' : 's'} available; direct-deposit records are excluded.` : 'Calculate this pay run before previewing rehearsal checks.'} Previewing, downloading, and printing do not assign check numbers or mark checks printed.
          </div>
        )}
        {payRun.status === 'committed' && !isRehearsal && (
          <div className="px-4 pt-4 sm:px-6"><PrintHistory payPeriodId={payRun.id} companyId={companyId} refreshToken={effectiveCheckRefreshToken} /></div>
        )}
        <CardContent className="p-0">
          {payRun.status === 'committed' && !isRehearsal ? <details className="border-t border-neutral-100" open={(readOnly && linkedCheck.linkedCheckId !== null) || undefined}>
            <summary className="cursor-pointer px-4 py-3 text-sm font-semibold text-primary-700 sm:px-6">Review payment methods and amounts</summary>
            {paymentRecords}
          </details> : paymentRecords}
        </CardContent>
      </Card>
      {!readOnly && !isRehearsal && payRun.status === 'committed' && (
        <>
          <ChecksPanel {...linkedCheck} onPrintChecks={() => setCheckPrintOpen(true)} searchTerm={searchTerm} timeTrackingReviewHref={`${payRunPath(companyId, payRun.id, 'work', { returnTo: workspaceReturnTo })}#time-tracking-sync`} payPeriod={payRun} refreshToken={effectiveCheckRefreshToken} onChecksChanged={refreshPayRunSummary} onChangePaymentMethod={id => setSwitchItem(items.find(item => item.id === id) || null)} />
          <NonEmployeeChecksPanel
            payPeriodId={payRun.id} companyId={companyId} payPeriodStatus={payRun.status}
            payPeriodVoided={payRun.correction_status === 'voided'} payDate={payRun.pay_date}
            refreshToken={effectiveCheckRefreshToken}
            onChecksLoaded={checks => { setHasNonEmployeeChecks(checks.some(check => !check.voided)); onChecksLoaded?.(checks); }}
            onChecksChanged={() => { setCheckPrintRefreshToken(value => value + 1); void refreshPayRunSummary(); }}
          />
          <UnifiedCheckPrintDialog
            open={checkPrintOpen}
            payPeriodId={payRun.id}
            onOpenChange={setCheckPrintOpen}
            onPackageGenerated={handlePrintConfirmed}
          />
        </>
      )}
      <PaymentMethodDialog readOnly={readOnly} payPeriod={payRun} item={switchItem} onClose={() => setSwitchItem(null)} onSaved={async () => {
        const updated = await getCurrentPayRunSummary();
        if (updated) onChanged(updated);
        setCheckPrintRefreshToken(value => value + 1);
      }} />
      <Dialog open={paymentDialogOpen} onOpenChange={(open) => { if (!open && !paymentBusy) resetPaymentDialog(); }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Prepare promoted payroll for payment</DialogTitle>
            <DialogDescription>
              Assign check numbers to the unpaid paper checks. Payroll amounts and financial totals will not be recalculated or posted again.
            </DialogDescription>
          </DialogHeader>
          {paymentPreview && (
            <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-700">
              <p><strong>{paymentPreview.paper_check_count}</strong> paper check{paymentPreview.paper_check_count === 1 ? '' : 's'} totaling <strong>{formatCurrency(Number(paymentPreview.paper_check_total))}</strong></p>
              <p className="mt-1">Suggested range: {paymentPreview.suggested_first_check_number}–{paymentPreview.suggested_last_check_number}</p>
            </div>
          )}
          <div className="grid gap-4 sm:grid-cols-2">
            <Input
              label="First physical check number"
              inputMode="numeric"
              value={paymentStartingNumber}
              onChange={(event) => setPaymentStartingNumber(event.target.value.replace(/\D/g, '').slice(0, 7))}
            />
            <Input
              label="Date to print on checks"
              type="date"
              min={payRun.end_date}
              value={paymentCheckDate}
              onChange={(event) => setPaymentCheckDate(event.target.value)}
            />
          </div>
          <p className="text-sm leading-6 text-neutral-600">Use the actual date Cornerstone will issue these checks. Do not assume or backdate it to the original pay date.</p>
          <label className="flex items-start gap-2 rounded-xl border border-neutral-200 p-4 text-xs text-neutral-600">
            <input type="checkbox" className="mt-1" checked={paymentConfirmed} onChange={(event) => setPaymentConfirmed(event.target.checked)} />
            I confirm this payroll has not been paid by paper check or bank transfer, and these are the original employee payments—not replacements.
          </label>
          {paymentError && <ActionFeedback retryKey={paymentErrorFeedbackAttempt} tone="error" message={paymentError} />}
          <DialogFooter>
            <Button variant="outline" onClick={resetPaymentDialog} disabled={paymentBusy}>Cancel</Button>
            <Button onClick={() => void preparePromotedPayment()} disabled={readOnly || paymentBusy || !paymentStartingNumber || !paymentCheckDate || !paymentConfirmed}>
              {paymentBusy ? 'Preparing checks…' : 'Assign check numbers'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}

interface PayRunActivityProps {
  companyId: number;
  payRun: PayPeriod;
  workspaceReturnTo: string;
}

function PayRunActivity({ companyId, payRun, workspaceReturnTo }: PayRunActivityProps): ReactElement {
  const lifecycle = payRun.lifecycle || {};
  const events = [
    { label: 'Created', event: lifecycle.created, icon: ClipboardList },
    { label: 'Calculated', event: lifecycle.calculated, icon: Banknote },
    { label: 'Approved', event: lifecycle.approved, icon: CheckCircle2 },
    { label: 'Approval rolled back', event: lifecycle.unapproved, icon: RefreshCw },
    { label: 'Committed', event: lifecycle.committed, icon: CalendarCheck2 },
  ]
    .filter((item) => item.event?.timestamp)
    // In the order they last happened, so a rollback before a re-approval
    // reads in sequence.
    .sort((a, b) => new Date(a.event?.timestamp ?? 0).getTime() - new Date(b.event?.timestamp ?? 0).getTime());
  return (
    <div className="grid gap-6 lg:grid-cols-[minmax(0,1.35fr)_minmax(280px,0.65fr)]">
      <RecordActivityTimeline companyId={companyId} recordId={payRun.id} recordType="pay_periods" />
      <Card>
        <CardHeader><CardTitle>Payroll milestones</CardTitle><p className="mt-2 text-sm leading-6 text-neutral-500">The run's key processing states, preserved alongside the complete change history.</p></CardHeader>
        <CardContent>
          {events.length ? <ol className="space-y-4">{events.map(({ label, event, icon: Icon }) => <li key={`${label}-${event?.timestamp}`} className="border-l-2 border-primary-100 pl-4"><span className="flex h-9 w-9 items-center justify-center rounded-xl bg-primary-50 text-primary-700"><Icon className="h-4 w-4" /></span><p className="mt-3 font-semibold text-neutral-950">{label}{(event?.count ?? 0) > 1 && <span className="ml-2 text-sm font-medium text-neutral-500">{event?.count} times · latest shown</span>}</p><p className="mt-2 text-sm text-neutral-500">{event?.actor_name ? `by ${event.actor_name}` : 'Actor not recorded'}</p><p className="mt-2 text-xs font-medium text-neutral-600">{formatGuamDateTime(event?.timestamp)}</p></li>)}</ol> : <WorkspaceEmptyState icon={Activity} message="No lifecycle activity has been recorded for this run yet." actionLabel="Back to overview" actionHref={payRunPath(companyId, payRun.id, 'overview', { returnTo: workspaceReturnTo })} />}
        </CardContent>
      </Card>
    </div>
  );
}

interface WorkspaceEmptyStateProps {
  icon: typeof ClipboardList;
  message: string;
  actionLabel: string;
  actionHref: string;
}

function WorkspaceEmptyState({ icon: Icon, message, actionLabel, actionHref }: WorkspaceEmptyStateProps): ReactElement {
  return (
    <div className="flex flex-col items-center px-6 py-10 text-center">
      <span className="flex h-12 w-12 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
        <Icon className="h-5 w-5" />
      </span>
      <p className="mt-4 max-w-md text-sm leading-6 text-neutral-500">{message}</p>
      <Link className="mt-4 inline-flex min-h-11 items-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-bold text-primary-700 transition hover:border-primary-300 hover:bg-primary-50" to={actionHref} preventScrollReset>
        {actionLabel}
      </Link>
    </div>
  );
}

interface MetricProps {
  icon: typeof Banknote;
  label: string;
  value: string;
  detail: string;
}

function Metric({ icon: Icon, label, value, detail }: MetricProps): ReactElement {
  return <div className={`min-w-0 py-2 sm:px-3 sm:first:pl-0 ${label.toLowerCase().includes('net') ? 'order-last col-span-2 sm:order-none sm:col-span-1' : ''}`}><p className="flex items-center gap-1 text-xs font-medium text-neutral-600"><Icon className="h-3.5 w-3.5" aria-hidden="true" />{label}</p><p className="mt-1 break-words text-xl font-semibold tabular-nums text-neutral-950">{value}</p><p className="mt-1 text-xs text-neutral-600">{detail}</p></div>;
}

interface ContextRowProps {
  label: string;
  value: string;
}

function ContextRow({ label, value }: ContextRowProps): ReactElement {
  return <div><p className="text-xs font-bold text-neutral-600">{label}</p><p className="mt-2 text-sm font-semibold capitalize text-neutral-800">{value}</p></div>;
}
