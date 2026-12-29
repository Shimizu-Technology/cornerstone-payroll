import { CLIENT_FILES_LABEL, type ClientFilesStatus } from '@/lib/client-files-status';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { PriorProviderHistoryNotice, PriorProviderHistoryRecordedNotice } from '@/components/payroll/PriorProviderHistoryNotice';
import { PaydayTimingWarning } from '@/components/payroll/PaydayTimingWarning';
import { PaydayRuleNotice } from '@/components/payroll/PaydayRuleNotice';
import { paydayNeedsConfirmation } from '@/lib/payday-rule';
import { TaxYearWarning } from '@/components/settings/TaxYearWarning';
import { PayrollCommitDialog } from '@/components/payroll/PayrollCommitDialog';
import { PayrollCalculationIssues, type PayrollCalculationFailure } from '@/components/payroll/PayrollCalculationIssues';
import { useFeedback, useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useEffect, useLayoutEffect, useState, useCallback, useMemo, useRef, type ReactElement } from 'react';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router';
import { useUrlSearchText } from '@/hooks/useUrlSearchText';
import { AlertCircle, Ellipsis, LockKeyhole, Search } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { NextPayPeriodReadiness } from '@/components/payroll/NextPayPeriodReadiness';
import { notifyPayPeriodReadinessChanged } from '@/lib/pay-period-readiness';
import { ListRowsSkeleton, LoadingRegion, UpdatingIndicator } from '@/components/ui/skeleton';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card } from '@/components/ui/card';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { HelpTip } from '@/components/ui/help-tip';
import { TrainingWorkflowGuide } from '@/components/test-workspaces/TestWorkspaceGuides';
import { formatCurrency, formatGuamDateTimeShort, payPeriodStatusConfig } from '@/lib/utils';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { canWriteCompany } from '@/lib/company-write-access';
import { FIRM_APPROVED_TEXT, staffClientApprovalStatus } from '@/lib/payrollClientCommitReason';
import { needsSourceCoverageAcknowledgement } from '@/lib/payroll-source-coverage';
import { parsePayRunYear } from '@/lib/pay-run-filters';
import { correctionRunPath, currentAppPath, importedPayRunPath, payRunPath, type PayRunWorkspaceTab } from '@/lib/routes';
import { ApiError, companiesApi, payrollHistoryApi, payPeriodsApi, payScheduleSettingsApi, type PaydayDecision, type PayrollCommitSnapshot, type PayrollGoLiveGateState, type PayrollHistoryRecord } from '@/services/api';
import type { PayPeriod, PayRunPurpose } from '@/types';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { describeNthWeekdayShort } from '@/lib/nthWeekdaySchedule';
import { allowsSingleDay, payRunDateError } from '@/lib/pay-run-dates';

const PAY_PERIODS_POLL_MS = 60_000;
/** Longest the list waits for the notices above it before showing rows. */
const BANNER_WAIT_MS = 2_500;

const RUN_PURPOSE_LABELS: Record<PayRunPurpose, string> = {
  regular: 'Regular payroll',
  off_cycle_tips: 'Off-cycle tips',
  bonus: 'Bonus',
  commission: 'Commission',
  correction: 'Correction',
  final: 'Final paycheck',
  adjustment: 'Adjustment',
};

type PayRunListRecord = PayrollHistoryRecord & { client_files_status?: ClientFilesStatus; clientApproval?: string };

function canShowClientReview(period: PayRunListRecord): boolean {
  return period.record_type === 'native' && period.status === 'approved' && period.correction_status !== 'voided';
}

function loadClientReviews(
  periods: PayRunListRecord[],
  companyId: number,
  signal: AbortSignal,
  onReview: (id: number, label: string | undefined) => void,
) {
  const approved = periods.filter(canShowClientReview);
  let next = 0;
  async function readReviews() {
    while (!signal.aborted && next < approved.length) {
      const { id } = approved[next++];
      try {
        const review = await payPeriodsApi.clientReview(id, companyId, signal);
        if (!signal.aborted) onReview(id, staffClientApprovalStatus({
          status: 'approved',
          client_payroll_approval_required: review.client_approval_required,
          payroll_review: review.payroll_review,
        }));
      } catch {
        // This supplementary read can be retried on the next refresh.
      }
    }
  }
  for (let worker = 0; worker < Math.min(approved.length, 4); worker += 1) void readReviews();
}

function payPeriodListStatus(period: PayRunListRecord) {
  if (period.correction_status === 'voided') return 'Voided';
  if (period.clientApproval) return period.clientApproval;
  return period.status === 'locked' ? 'Locked' : payPeriodStatusConfig[period.status]?.label || period.status;
}

interface PayPeriodMobileCardProps {
  period: PayRunListRecord;
  readOnly: boolean;
  commitBlocked: boolean;
  actionInFlight: string | null;
  /** The row is from before a refresh still in flight; nothing on it may act. */
  stale: boolean;
  onView: () => void;
  onEdit: () => void;
  onDelete: () => void;
  onRun: () => void;
  onApprove: () => void;
  /** Approving also sends the payroll to the client to approve. */
  approveSendsToClient?: boolean;
  onCommit: () => void;
  onEnterHours: () => void;
}

function PayPeriodMobileCard({
  period,
  readOnly,
  commitBlocked,
  actionInFlight,
  stale,
  onView,
  onEdit,
  onDelete,
  onRun,
  onApprove,
  approveSendsToClient = false,
  onCommit,
  onEnterHours,
}: PayPeriodMobileCardProps): ReactElement {


  return (
    <div role="group" aria-label={`Pay period ${formatDateRange(period.start_date, period.end_date)}`}>
      <MobileRecordCard>
      <div className="flex items-start justify-between gap-3">
        <div>
          <p className="font-semibold text-neutral-950">{formatDateRange(period.start_date, period.end_date)}</p>
          <p className="mt-1 text-sm text-neutral-500">
            Pay date {formatDate(period.pay_date, { includeWeekday: true })}
          </p>
        </div>
        <div className="flex min-w-0 flex-col items-end gap-1 text-right">
          <Badge className="whitespace-normal"
            variant={
              period.correction_status === 'voided' ? 'danger' :
                period.status === 'committed' || period.status === 'locked' ? 'success' :
                  period.status === 'approved' ? 'info' :
                    period.status === 'calculated' ? 'warning' : 'default'
            }
          >
            {payPeriodListStatus(period)}
          </Badge>
          {period.clientApproval && <span className="text-xs text-neutral-600">{FIRM_APPROVED_TEXT}</span>}
        </div>
      </div>
      <div className="mt-3 flex flex-wrap gap-2">
        <Badge variant={period.run_purpose === 'regular' ? 'default' : 'warning'}>
          {RUN_PURPOSE_LABELS[period.run_purpose] || period.run_purpose}
        </Badge>
        {!period.includes_base_salary && <Badge variant="info">No base salary</Badge>}
        <Badge variant={period.record_type === 'imported' ? 'warning' : 'default'}>
          {period.record_type === 'imported' ? <><LockKeyhole className="mr-2 h-3 w-3" />{period.source.label}</> : 'Cornerstone'}
        </Badge>
        {period.test_workspace_role === 'baseline' && <span className="inline-flex items-center"><Badge variant="warning"><LockKeyhole className="mr-2 h-3 w-3" />Locked reference history</Badge><HelpTip label="locked reference history">Copied payrolls preserve year-to-date totals and cannot be edited.</HelpTip></span>}
        {period.test_workspace_role === 'practice' && <span className="inline-flex items-center"><Badge variant="info">Practice payroll</Badge><HelpTip label="practice payroll">A real completed payroll recreated for training, with original inputs but no copied result.</HelpTip></span>}
        {!readOnly && period.parallel_run && <span className="inline-flex items-center"><Badge variant="info"><LockKeyhole className="mr-2 h-3 w-3" />Parallel · cannot commit</Badge><HelpTip label="parallel payroll">This payroll is for comparison only. It cannot trigger payment, checks, filing, or a live commit.</HelpTip></span>}
      </div>
      {period.client_files_status && <p className="mt-2 text-sm text-neutral-700">{CLIENT_FILES_LABEL[period.client_files_status]}</p>}
      <div className="mt-4 grid grid-cols-2 gap-3">
        <MobileField label="Employees" value={period.employee_count || 0} />
        <MobileField label="Gross" value={period.total_gross ? formatCurrency(period.total_gross) : '—'} />
        <MobileField label="Net" value={period.total_net ? formatCurrency(period.total_net) : '—'} />
        <MobileField
          label="Processed"
          value={period.processed_at ? formatGuamDateTimeShort(period.processed_at) : 'Not processed'}
        />
      </div>
      <MobileCardActions>
        <Button variant="outline" size="sm" onClick={onView} disabled={stale}>View</Button>
        {!readOnly && period.capabilities.edit && <Button variant="ghost" size="sm" onClick={onEdit} disabled={stale}>Edit</Button>}
        {!readOnly && period.capabilities.delete && <Button variant="ghost" size="sm" className="text-danger-700" onClick={onDelete} disabled={stale || actionInFlight !== null}>Delete</Button>}
        {!readOnly && period.capabilities.enter_hours && <Button size="sm" onClick={onEnterHours} disabled={stale}>Enter hours</Button>}
        {!readOnly && period.capabilities.run && period.status === 'calculated' && (
          <>
            <Button variant="outline" size="sm" onClick={onRun} disabled={stale || actionInFlight !== null}>Recalculate</Button>
            {period.capabilities.approve && <Button size="sm" onClick={onApprove} disabled={stale || actionInFlight !== null}>{approveSendsToClient ? 'Approve and send to client' : 'Approve'}</Button>}
          </>
        )}
        {!readOnly && !commitBlocked && period.capabilities.commit && <Button size="sm" onClick={onCommit} disabled={stale || actionInFlight !== null}>Commit</Button>}
        {readOnly && <Badge variant="default"><LockKeyhole className="mr-2 h-3 w-3" />Read only</Badge>}
      </MobileCardActions>
      </MobileRecordCard>
    </div>
  );
}

export function PayPeriods() {
  const canManageCheckSettings = useSelectedCompanyCapability('manage_client_check_settings');
  const location = useLocation();
  const { isAdmin } = useAuth();
  const [actionPeriodKey, setActionPeriodKey] = useState<string | null>(null);
  const navigate = useNavigate();
  const [searchParams, setSearchParams] = useSearchParams();
  const { activeCompanyId, activeCompany } = useCompany();
  const trainingReplayWorkspace = activeCompany?.test_workspace_purpose === 'training_replay';
  // When the client must approve, staff approval also sends the payroll to them.
  const approveSendsToClient = activeCompany?.client_payroll_approval_required === true;
  const readOnlyWorkspace = !canWriteCompany(activeCompany);
  const canChangeCheckNumber = canManageCheckSettings && !readOnlyWorkspace;
  const returnTo = currentAppPath(location.pathname, location.search);
  const payRunDestination = (payRunId: number, tab: PayRunWorkspaceTab): string => (
    activeCompanyId
      ? payRunPath(activeCompanyId, payRunId, tab, { returnTo })
      : correctionRunPath(undefined, payRunId, { returnTo })
  );
  const [payPeriods, setPayPeriods] = useState<PayRunListRecord[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { dismiss: dismissFeedback, notify } = useFeedback();
  const [deleteSuccess, setDeleteSuccess] = useState<string | null>(null);
  const [deletingPeriod, setDeletingPeriod] = useState<PayPeriod | null>(null);
  const [commitReview, setCommitReview] = useState<PayPeriod | null>(null);
  const [deleteAcknowledged, setDeleteAcknowledged] = useState(false);
  const [calculationResult, setCalculationResult] = useState<{ id: number; summary: string; failed: boolean; failures: PayrollCalculationFailure[]; year: number; names: Map<number, string> } | null>(null);
  const [switchNotice, setSwitchNotice] = useState<string | null>(() => {
    const state = location.state as { companySwitchNotice?: string } | null;
    return state?.companySwitchNotice ?? null;
  });
  const statusParam = searchParams.get('status') || '';
  const statusFilter = ['draft', 'calculated', 'approved', 'committed', 'locked'].includes(statusParam) ? statusParam : undefined;
  const [statusCounts, setStatusCounts] = useState<Record<string, number>>({});
  const [payPeriodCompanyId, setPayPeriodCompanyId] = useState<number | null>(null);
  const searchTerm = searchParams.get('search') || '';
  const sourceParam = searchParams.get('source') || 'all';
  const sourceFilter = (['all', 'cornerstone', 'quickbooks', 'prior_provider'].includes(sourceParam) ? sourceParam : 'all') as 'all' | 'cornerstone' | 'quickbooks' | 'prior_provider';
  const page = Math.max(1, Number.parseInt(searchParams.get('page') || '1', 10) || 1);
  const [totalPages, setTotalPages] = useState(0);
  const [years, setYears] = useState<number[]>([]);
  const [historyAvailable, setHistoryAvailable] = useState(false);
  const [recordedHistoryCount, setRecordedHistoryCount] = useState<number | null>(null);
  const [unconfirmedChanges, setUnconfirmedChanges] = useState<number | null>(null);
  // Notices above the list load on their own; see holdRows. Each visit to a
  // client waits again, so coming back to a client holds the rows as well.
  const [bannerVisit, setBannerVisit] = useState(() => ({ company: activeCompanyId, settled: new Set<string>() as ReadonlySet<string> }));
  if (bannerVisit.company !== activeCompanyId) setBannerVisit({ company: activeCompanyId, settled: new Set() });
  const markBannerSettled = useCallback((company: number | null, part: string) => {
    setBannerVisit(visit => (visit.company !== company || visit.settled.has(part)
      ? visit : { company, settled: new Set(visit.settled).add(part) }));
  }, []);
  useEffect(() => {
    // A slow notice never holds the list for long.
    const company = activeCompanyId;
    const timer = window.setTimeout(() => {
      markBannerSettled(company, 'tax');
      markBannerSettled(company, 'readiness');
    }, BANNER_WAIT_MS);
    return () => window.clearTimeout(timer);
  }, [activeCompanyId, markBannerSettled]);
  const confirmationPath = `/companies/${activeCompanyId}/contact-changes-to-confirm`;
  const [goLiveGate, setGoLiveGate] = useState<PayrollGoLiveGateState | null>(null);
  const requestedSort = searchParams.get('sort');
  const sortBy = (['pay_period', 'pay_date', 'processed', 'employees', 'gross', 'net', 'status', 'source'].includes(requestedSort || '') ? requestedSort : 'pay_period') as
    'pay_period' | 'pay_date' | 'processed' | 'employees' | 'gross' | 'net' | 'status' | 'source';
  const requestedDirection = searchParams.get('direction');
  const sortDirection = requestedDirection === 'asc' || requestedDirection === 'desc'
    ? requestedDirection
    : trainingReplayWorkspace
      ? 'asc'
      : 'desc';
  const yearFilter = searchParams.get('year') || '';
  const payPeriodViewKey = `${statusFilter ?? ''}\u0000${yearFilter}\u0000${searchTerm}\u0000${sortBy}\u0000${sortDirection}\u0000${sourceFilter}\u0000${page}`;
  const updateViewParam = (key: string, value?: string, replace = false): void => {
    const next = new URLSearchParams(searchParams);
    if (value) next.set(key, value);
    else next.delete(key);
    if (key !== 'page') next.delete('page');
    setSearchParams(next, { replace });
  };
  const [searchText, setSearchText] = useUrlSearchText('search');
  const loadRequestIdRef = useRef(0);
  const clientReviewsRef = useRef<AbortController | null>(null);
  const activeCompanyIdRef = useRef(activeCompanyId);
  const payPeriodViewKeyRef = useRef(payPeriodViewKey);
  const payPeriodCompanyIdRef = useRef<number | null>(null);
  const defaultDatesRequestIdRef = useRef(0);
  const createDatesEditedRef = useRef(false);
  const checkSettingsRequestIdRef = useRef(0);
  const mutationGenerationRef = useRef(0);
  const loadPayPeriodsRef = useRef<(silent?: boolean, options?: { background?: boolean; signal?: AbortSignal }) => Promise<void>>(async (): Promise<void> => undefined);

  const [createError, setCreateError, createErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [editError, setEditError, editErrorFeedbackAttempt] = useFeedbackState<string | null>(null);

  useLayoutEffect(() => () => {
    loadRequestIdRef.current += 1;
    clientReviewsRef.current?.abort();
  }, [activeCompanyId, payPeriodViewKey]);

  // A filter, sort or page change keeps this client's rows on screen, marked as
  // updating, until the new page arrives. A client switch still clears them.
  useLayoutEffect((): void => {
    payPeriodViewKeyRef.current = payPeriodViewKey;
    loadRequestIdRef.current += 1;
    setLoading(true);
    setActionPeriodKey(null);
  }, [payPeriodViewKey]);

  useLayoutEffect((): void => {
    activeCompanyIdRef.current = activeCompanyId;
    defaultDatesRequestIdRef.current += 1;
    checkSettingsRequestIdRef.current += 1;
    mutationGenerationRef.current += 1;
    setIsCreateOpen(false);
    setIsEditOpen(false);
    setDeletingPeriod(null);
    setCommitReview(null);
    setDeleteAcknowledged(false);
    setDeleteSuccess(null);
    setIsSubmitting(false);
    setIsEditSubmitting(false);
    setActionInFlight(null);
    setEditingPayPeriod(null);
    setError(null);
    setCreateError(null);
    setEditError(null);
    setCurrentNextCheckNumber(null);
    setCheckSettingsError(null);
    setLoadingCheckSettings(false);
  }, [activeCompanyId, setCreateError, setEditError, setError]);
  
  // Modal state
  const [isCreateOpen, setIsCreateOpen] = useState(false);
  const [isEditOpen, setIsEditOpen] = useState(false);
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [isEditSubmitting, setIsEditSubmitting] = useState(false);
  const [currentNextCheckNumber, setCurrentNextCheckNumber] = useState<number | null>(null);
  const [loadingCheckSettings, setLoadingCheckSettings] = useState(false);
  const [checkSettingsError, setCheckSettingsError] = useState<string | null>(null);
  const [scheduleContext, setScheduleContext] = useState<string>('Loading this client’s pay-schedule rules…');
  const [actionInFlight, setActionInFlight] = useState<string | null>(null);
  // Rows on screen during a refresh are from before it; no money action may start from them.
  const refreshingRef = useRef(false);
  const [editingPayPeriod, setEditingPayPeriod] = useState<PayrollHistoryRecord | null>(null);
  const [createPaydayDecision, setCreatePaydayDecision] = useState<PaydayDecision | null>(null);
  const [createPayDateConfirmed, setCreatePayDateConfirmed] = useState(false);
  const [editPaydayDecision, setEditPaydayDecision] = useState<PaydayDecision | null>(null);
  const [editPayDateConfirmed, setEditPayDateConfirmed] = useState(false);
  const [formData, setFormData] = useState({
    start_date: '',
    end_date: '',
    pay_date: '',
    starting_check_number: '',
    notes: '',
    run_purpose: 'regular' as PayRunPurpose,
    includes_base_salary: true,
    includes_recurring_items: true,
  });
  const [editFormData, setEditFormData] = useState({
    start_date: '',
    end_date: '',
    pay_date: '',
    notes: '',
    run_purpose: 'regular' as PayRunPurpose,
    includes_base_salary: true,
    includes_recurring_items: true,
  });

  const currentMutationGuard = (): (() => boolean) => {
    const requestedCompanyId = activeCompanyId;
    const requestedGeneration = mutationGenerationRef.current;
    return (): boolean => (
      requestedCompanyId === activeCompanyIdRef.current
      && requestedGeneration === mutationGenerationRef.current
    );
  };

  // Load pay periods
  const loadPayPeriods = useCallback(async (
    silent = false,
    options?: { background?: boolean; signal?: AbortSignal },
  ): Promise<void> => {
    const background = Boolean(options?.background);
    const requestedCompanyId = activeCompanyId;
    const requestedViewKey = payPeriodViewKey;
    if (
      requestedCompanyId !== activeCompanyIdRef.current
      || requestedViewKey !== payPeriodViewKeyRef.current
    ) return;
    clientReviewsRef.current?.abort();
    const requestId = ++loadRequestIdRef.current;
    const isCurrentRequest = (): boolean => (
      requestId === loadRequestIdRef.current
      && requestedCompanyId === activeCompanyIdRef.current
      && requestedViewKey === payPeriodViewKeyRef.current
    );

    if (payPeriodCompanyIdRef.current !== requestedCompanyId) {
      payPeriodCompanyIdRef.current = null;
      setPayPeriodCompanyId(null);
      setPayPeriods([]);
      setStatusCounts({});
      setTotalPages(0);
      setYears([]);
    }

    try {
      if (!silent && !background) setLoading(true);
      if (!background) setError(null);
      if (!requestedCompanyId) throw new Error('Select a company to view payroll.');
      const response = await payrollHistoryApi.list({
        page,
        per_page: 50,
        status: statusFilter,
        year: parsePayRunYear(yearFilter),
        search: searchTerm.trim() || undefined,
        sort: sortBy,
        direction: sortDirection,
        source: sourceFilter,
      }, requestedCompanyId);
      if (options?.signal?.aborted || !isCurrentRequest()) return;
      setPayPeriods(current => {
        const existingLabels = new Map(current.filter(period =>
          period.company_id === requestedCompanyId && canShowClientReview(period),
        ).map(period => [period.id, period.clientApproval]));
        return response.data.map(period => canShowClientReview(period)
          ? { ...period, clientApproval: existingLabels.get(period.id) } : period);
      });
      setStatusCounts(response.meta.statuses);
      setTotalPages(response.meta.total_pages);
      setYears(response.meta.years);
      setGoLiveGate(response.meta.payroll_go_live ?? null);
      setUnconfirmedChanges(response.meta.unconfirmed_contact_changes ?? null);
      setHistoryAvailable(response.meta.prior_provider_history_available ?? false);
      setRecordedHistoryCount(response.meta.prior_provider_history_recorded?.period_count ?? null);
      payPeriodCompanyIdRef.current = requestedCompanyId;
      setPayPeriodCompanyId(requestedCompanyId);

      // Review badges arrive independently of the list and its actions.
      const reviews = new AbortController();
      clientReviewsRef.current = reviews;
      loadClientReviews(response.data, requestedCompanyId, reviews.signal, (id, label) => {
        if (reviews.signal.aborted || !isCurrentRequest()) return;
        setPayPeriods(current => reviews.signal.aborted || !isCurrentRequest() ? current
          : current.map(period => period.id === id && period.company_id === requestedCompanyId && canShowClientReview(period)
            ? { ...period, clientApproval: label } : period));
      });
    } catch (err) {
      if (options?.signal?.aborted || !isCurrentRequest()) return;
      if (background) {
        throw err;
      }
      if (!silent) {
        setPayPeriods([]);
        setStatusCounts({});
        setTotalPages(0);
        setYears([]);
        setGoLiveGate(null);
        setHistoryAvailable(false);
        setRecordedHistoryCount(null);
      }
      setError(err instanceof ApiError ? err.message : err instanceof Error ? err.message : 'Failed to load pay periods');
    } finally {
      if (isCurrentRequest() && !silent && !background) {
        setLoading(false);
      }
    }
  }, [activeCompanyId, page, payPeriodViewKey, searchTerm, setError, sortBy, sortDirection, sourceFilter, statusFilter, yearFilter]);
  useEffect((): void => {
    loadPayPeriodsRef.current = loadPayPeriods;
  }, [loadPayPeriods]);

  useEffect(() => {
    loadPayPeriods();
  }, [loadPayPeriods]);

  useLiveRefresh({
    intervalMs: PAY_PERIODS_POLL_MS,
    enabled: Boolean(activeCompanyId) && payPeriodCompanyId === activeCompanyId,
    paused:
      loading
      || isCreateOpen
      || isEditOpen
      || deletingPeriod !== null
      || commitReview !== null
      || actionPeriodKey !== null
      || isSubmitting
      || isEditSubmitting
      || actionInFlight !== null,
    resetKey: `${activeCompanyId ?? 'none'}:${payPeriodViewKey}`,
    onRefresh: (signal) => loadPayPeriodsRef.current(true, { background: true, signal }),
  });

  useEffect(() => {
    const state = location.state as { companySwitchNotice?: string } | null;
    if (!state?.companySwitchNotice) return;

    setSwitchNotice(state.companySwitchNotice);
    navigate({ pathname: location.pathname, search: location.search }, { replace: true, state: null });
  }, [location.pathname, location.search, location.state, navigate]);

  useEffect(() => {
    if (!switchNotice) return;

    const timer = window.setTimeout(() => {
      setSwitchNotice(null);
    }, 6000);

    return () => window.clearTimeout(timer);
  }, [switchNotice]);

  const handleCreate = async (e: React.FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    if (readOnlyWorkspace) return;
    const startingCheckNumber = formData.starting_check_number.trim();

    const startDate = formData.run_purpose === 'bonus' ? formData.pay_date : formData.start_date;
    const endDate = formData.run_purpose === 'bonus' ? formData.pay_date : formData.end_date;
    const createDateError = payRunDateError(formData.run_purpose, startDate, endDate);
    if (createDateError) {
      setCreateError(createDateError);
      return;
    }
    if (formData.pay_date < endDate) {
      setCreateError('Pay date must be on or after end date');
      return;
    }
    if (startingCheckNumber && !/^\d+$/.test(startingCheckNumber)) {
      setCreateError('Starting check number must be numeric.');
      return;
    }
    if (formData.run_purpose === 'regular' && paydayNeedsConfirmation(createPaydayDecision, formData.pay_date) && !createPayDateConfirmed) {
      setCreateError('Confirm the pay date under Pay Date before creating this pay period.');
      return;
    }

    const isCurrentMutation = currentMutationGuard();
    try {
      setIsSubmitting(true);
      setCreateError(null);
      setError(null);
      const created = await payPeriodsApi.create({
        ...formData,
        start_date: startDate,
        end_date: endDate,
        starting_check_number: startingCheckNumber,
      }, createPayDateConfirmed);
      if (!isCurrentMutation()) return;
      setIsCreateOpen(false);
      if (created?.unconfirmed_contact_changes != null) setUnconfirmedChanges(created.unconfirmed_contact_changes);
      setCurrentNextCheckNumber(null);
      setFormData({ start_date: '', end_date: '', pay_date: '', starting_check_number: '', notes: '', run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true });
      setCreatePayDateConfirmed(false);
      notify({ tone: 'success', message: formData.run_purpose === 'bonus' ? `Bonus payroll created for ${formatDate(formData.pay_date)}.` : `Pay period created for ${formatDateRange(startDate, endDate)}.` });
      // Only a regular run makes the period ready; a bonus or off-cycle run for the same dates doesn't.
      if (activeCompanyId && formData.run_purpose === 'regular') {
        notifyPayPeriodReadinessChanged({ companyId: activeCompanyId, startDate: formData.start_date, endDate: formData.end_date });
      } else {
        notifyPayPeriodReadinessChanged();
      }
      void loadPayPeriodsRef.current(true);
    } catch (err) {
      if (!isCurrentMutation()) return;
      setCreateError(err instanceof Error ? err.message : 'Failed to create pay period');
    } finally {
      if (isCurrentMutation()) setIsSubmitting(false);
    }
  };

  const handleRunPayroll = async (id: number) => {
    if (readOnlyWorkspace || refreshingRef.current) return;
    const isCurrentMutation = currentMutationGuard();
    try {
      setActionInFlight(`run-${id}`);
      setError(null);
      setCalculationResult(null);
      const current = await payPeriodsApi.get(id);
      if (!isCurrentMutation()) return;
      if (needsSourceCoverageAcknowledgement(current.pay_period)) {
        navigate(payRunDestination(id, 'work'));
        return;
      }
      const response = await payPeriodsApi.runPayroll(id);
      if (!isCurrentMutation()) return;
      const failed = response.results.errors.length;
      setCalculationResult({ id, failed: failed > 0, failures: response.results.errors, year: Number(response.pay_period.pay_date.slice(0, 4)), names: new Map((response.pay_period.payroll_items || []).map((item) => [item.employee_id, item.employee_name || `Employee #${item.employee_id}`])), summary: failed
        ? `Calculated ${response.results.success.length} employees. ${failed} ${failed === 1 ? 'employee needs' : 'employees need'} attention before approval.`
        : `Payroll calculated for ${response.results.success.length} ${response.results.success.length === 1 ? 'employee' : 'employees'}${response.results.skipped.length ? `; ${response.results.skipped.length} skipped` : ''}. Review the results before approval.` });
      void loadPayPeriodsRef.current(true);
    } catch (err) {
      if (!isCurrentMutation()) return;
      setError(err instanceof Error ? err.message : 'Failed to run payroll');
    } finally {
      if (isCurrentMutation()) setActionInFlight(null);
    }
  };

  const openEditModal = (period: PayrollHistoryRecord) => {
    if (readOnlyWorkspace || refreshingRef.current) return;
    setEditingPayPeriod(period);
    setEditError(null);
    setError(null);
    setEditFormData({
      start_date: period.start_date,
      end_date: period.end_date,
      pay_date: period.pay_date,
      notes: period.notes || '',
      run_purpose: period.run_purpose,
      includes_base_salary: period.includes_base_salary,
      includes_recurring_items: period.includes_recurring_items,
    });
    setEditPayDateConfirmed(false);
    setIsEditOpen(true);
  };

  const handleEdit = async (e: React.FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    if (readOnlyWorkspace) return;
    if (!editingPayPeriod) return;

    // A corrective paycheck or correction run follows the run it corrects; the server checks those.
    const editDateError = payRunDateError(editFormData.run_purpose, editFormData.start_date, editFormData.end_date,
      editingPayPeriod.cycle === 'supplemental' || editingPayPeriod.correction_status === 'correction');
    if (editDateError) {
      setEditError(editDateError);
      return;
    }
    if (editFormData.pay_date < editFormData.end_date) {
      setEditError('Pay date must be on or after end date');
      return;
    }
    // A draft that becomes a regular run is re-checked like a date change (PayPeriodGuard).
    const editDatesChanged = editFormData.start_date !== editingPayPeriod.start_date ||
      editFormData.end_date !== editingPayPeriod.end_date || editFormData.pay_date !== editingPayPeriod.pay_date ||
      editFormData.run_purpose !== editingPayPeriod.run_purpose;
    if (editDatesChanged && paydayNeedsConfirmation(editPaydayDecision, editFormData.pay_date) && !editPayDateConfirmed) {
      setEditError('Confirm the pay date under Pay Date before saving.');
      return;
    }

    if (
      editingPayPeriod.status !== 'draft' &&
      (editFormData.start_date !== editingPayPeriod.start_date ||
        editFormData.end_date !== editingPayPeriod.end_date ||
        editFormData.pay_date !== editingPayPeriod.pay_date) &&
      !window.confirm('Changing payroll dates affects tax year, YTD, checks, and reports. This pay period will be moved back to draft and must be recalculated before approval/commit. Continue?')
    ) {
      return;
    }

    const isCurrentMutation = currentMutationGuard();
    try {
      setIsEditSubmitting(true);
      setEditError(null);
      setError(null);
      await payPeriodsApi.update(
        editingPayPeriod.id,
        editingPayPeriod.status === 'draft'
          ? editFormData
          : {
              start_date: editFormData.start_date,
              end_date: editFormData.end_date,
              pay_date: editFormData.pay_date,
              notes: editFormData.notes,
            },
        editPayDateConfirmed
      );
      if (!isCurrentMutation()) return;
      setIsEditOpen(false);
      setEditingPayPeriod(null);
      notify({ tone: 'success', message: 'Pay period updated.' });
      void loadPayPeriodsRef.current(true);
    } catch (err) {
      if (!isCurrentMutation()) return;
      setEditError(err instanceof Error ? err.message : 'Failed to update pay period');
    } finally {
      if (isCurrentMutation()) setIsEditSubmitting(false);
    }
  };

  const handleApprove = async (id: number) => {
    if (readOnlyWorkspace || refreshingRef.current) return;
    const isCurrentMutation = currentMutationGuard();
    try {
      setActionInFlight(`approve-${id}`);
      setError(null);
      const approved = await payPeriodsApi.approve(id);
      if (!isCurrentMutation()) return;
      notify({ tone: 'success', message: approved?.pay_period?.client_payroll_approval_required && approved.pay_period.payroll_review?.published_at
        ? 'Payroll approved. Sent to the client for approval.'
        : 'Payroll approved.' });
      void loadPayPeriodsRef.current(true);
    } catch (err) {
      if (!isCurrentMutation()) return;
      setError(err instanceof Error ? err.message : 'Failed to approve pay period');
    } finally {
      if (isCurrentMutation()) setActionInFlight(null);
    }
  };

  // Load the run fresh so the commit review shows current check numbering
  // and warnings, the same dialog the pay run itself uses.
  const handleCommit = async (id: number) => {
    if (readOnlyWorkspace || refreshingRef.current || actionInFlight !== null) return;
    const isCurrentMutation = currentMutationGuard();
    try {
      setActionInFlight(`commit-details-${id}`);
      setError(null);
      const { pay_period } = await payPeriodsApi.get(id, activeCompanyId ?? undefined);
      if (!isCurrentMutation()) return;
      setCommitReview(pay_period);
    } catch (err) {
      if (!isCurrentMutation()) return;
      setError(err instanceof Error ? err.message : 'Failed to load the pay period for commit');
    } finally {
      if (isCurrentMutation()) setActionInFlight(null);
    }
  };

  const confirmCommit = async (id: number, snapshot: PayrollCommitSnapshot) => {
    if (readOnlyWorkspace) return;
    const isCurrentMutation = currentMutationGuard();
    try {
      setActionInFlight(`commit-${id}`);
      setError(null);
      await payPeriodsApi.commit(id, snapshot);
      if (!isCurrentMutation()) return;
      setCommitReview(null);
      notify({ tone: 'success', message: 'Payroll committed. This pay run is now final.' });
      void loadPayPeriodsRef.current(true);
    } catch (err) {
      if (!isCurrentMutation()) return;
      throw err;
    } finally {
      if (isCurrentMutation()) setActionInFlight(null);
    }
  };

  const openDeleteDialog = async (id: number) => {
    if (readOnlyWorkspace || refreshingRef.current || actionInFlight !== null) return;
    const isCurrentMutation = currentMutationGuard();
    try {
      setActionInFlight(`delete-details-${id}`);
      setError(null);
      if (deleteSuccess) dismissFeedback({ tone: 'success', message: deleteSuccess });
      setDeleteSuccess(null);
      const { pay_period } = await payPeriodsApi.get(id, activeCompanyId ?? undefined);
      if (!isCurrentMutation()) return;
      setDeleteAcknowledged(false);
      setDeletingPeriod(pay_period);
    } catch (err) {
      if (isCurrentMutation()) setError(err instanceof Error ? err.message : 'Could not load the pay run. Try again.');
    } finally {
      if (isCurrentMutation()) setActionInFlight(null);
    }
  };

  // Missing item details must never bypass the entered-hours acknowledgement.
  const deleteNeedsAcknowledgement = deletingPeriod !== null && (
    (deletingPeriod.employee_count ?? 0) >= 10
    || !Array.isArray(deletingPeriod.payroll_items)
    || deletingPeriod.payroll_items.some((item) =>
      [item.total_hours, item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours]
        .some((hours) => Number(hours) !== 0 && Number.isFinite(Number(hours)))
      || item.wage_rate_hours?.some((rate) =>
        [rate.regular_hours, rate.overtime_hours, rate.holiday_hours, rate.pto_hours]
          .some((hours) => Number(hours) !== 0 && Number.isFinite(Number(hours))))
    )
  );
  const deletedRunName = deletingPeriod
    ? `${activeCompany?.name ?? 'Client'} — ${formatDateRange(deletingPeriod.start_date, deletingPeriod.end_date)} (pay date ${formatDate(deletingPeriod.pay_date)})`
    : '';

  const handleDelete = async () => {
    if (readOnlyWorkspace || !deletingPeriod || actionInFlight !== null
      || (deleteNeedsAcknowledgement && !deleteAcknowledged)) return;
    const { id } = deletingPeriod;
    const isCurrentMutation = currentMutationGuard();
    try {
      setActionInFlight(`delete-${id}`);
      setError(null);
      await payPeriodsApi.delete(id);
      if (!isCurrentMutation()) return;
      notifyPayPeriodReadinessChanged();
      setPayPeriods((prev) => prev.filter((period) => period.key !== `native:${id}`));
      // Raised through the same hook that clears it when the next delete opens.
      const deletedMessage = `Deleted ${deletedRunName}.`;
      setDeleteSuccess(deletedMessage);
      notify({ tone: 'success', message: deletedMessage });
      setDeletingPeriod(null);
      setDeleteAcknowledged(false);
      void loadPayPeriodsRef.current(true);
    } catch (err) {
      if (!isCurrentMutation()) return;
      setError(err instanceof Error ? err.message : 'Failed to delete pay run');
    } finally {
      if (isCurrentMutation()) setActionInFlight(null);
    }
  };

  const toDateInput = (date: Date) => `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
  const isComparisonOnlyPayDate = (payDate: string): boolean => Boolean(
    goLiveGate?.comparison_only
    && (!payDate || !goLiveGate.effective_on || payDate >= goLiveGate.effective_on)
  );
  const comparisonOnlyForSelectedPayDate = isComparisonOnlyPayDate(formData.pay_date);
  const creatingBonus = formData.run_purpose === 'bonus';

  // Suggest dates only when the client has an explicit boundary rule. Manual
  // schedules intentionally start blank so a legacy assumption is never
  // presented as a confirmed payroll calendar.
  const setDefaultDates = async (): Promise<void> => {
    const requestId = ++defaultDatesRequestIdRef.current;
    const requestedCompanyId = activeCompanyId;
    const isCurrentRequest = (): boolean => (
      requestId === defaultDatesRequestIdRef.current
      && requestedCompanyId === activeCompanyIdRef.current
    );
    setScheduleContext('Loading this client’s pay-schedule rules…');
    try {
      const response = await payScheduleSettingsApi.get();
      if (!isCurrentRequest()) return;
      const schedule = response.pay_schedule_settings.pay_schedule;
      const confirmation = schedule.confirmation_status === 'confirmed' ? 'Confirmed' : 'Needs confirmation';

      if (schedule.period_rule === 'manual') {
        if (!createDatesEditedRef.current) {
          setFormData((current) => ({ ...current, start_date: '', end_date: '', pay_date: '' }));
        }
        setScheduleContext(`${confirmation}: period and pay dates are manual for this client.`);
        return;
      }
      if (schedule.period_rule === 'biweekly' && !schedule.period_anchor_date) {
        if (!createDatesEditedRef.current) {
          setFormData((current) => ({ ...current, start_date: '', end_date: '', pay_date: '' }));
        }
        setScheduleContext(`${confirmation}: this biweekly schedule has no anchor date. Enter and verify all dates manually, then confirm the schedule in Settings.`);
        return;
      }

      if (schedule.period_rule === 'semimonthly_nth_weekdays') {
        const suggested = response.pay_schedule_settings.suggested_period;
        const startIso = suggested?.start_date ?? '';
        const endIso = suggested?.end_date ?? '';
        let selectedPayDate = suggested?.pay_date ?? '';

        if (!startIso || !endIso) {
          if (!createDatesEditedRef.current) {
            setFormData((current) => ({ ...current, start_date: '', end_date: '', pay_date: '' }));
            setScheduleContext(`${confirmation}: no scheduled pay period is available for this date. Enter and verify the pay period dates manually.`);
          } else {
            setScheduleContext(`${confirmation}: your entered dates were kept.`);
          }
          return;
        }

        let ruleMoved = false;
        try {
          const proposal = await payScheduleSettingsApi.paydayProposal(startIso, endIso);
          if (!isCurrentRequest()) return;
          if (proposal.payday_decision) {
            ruleMoved = proposal.payday_decision.pay_on !== proposal.payday_decision.scheduled_on;
            selectedPayDate = proposal.payday_decision.pay_on;
          }
        } catch {
          if (!isCurrentRequest()) return;
        }

        if (!createDatesEditedRef.current) {
          setFormData((current) => ({
            ...current,
            start_date: startIso,
            end_date: endIso,
            pay_date: selectedPayDate,
          }));
          if (!isComparisonOnlyPayDate(selectedPayDate)) void loadCurrentNextCheckNumber();
          const shortPair = describeNthWeekdayShort(
            schedule.semimonthly_first_ordinal,
            schedule.semimonthly_second_ordinal,
            schedule.semimonthly_weekday,
          );
          setScheduleContext(
            ruleMoved
              ? `${confirmation}: dates filled from your schedule. Pay date moved for a bank holiday — check Pay Date below.`
              : shortPair
                ? `${confirmation}: dates filled from your schedule (${shortPair}).`
                : `${confirmation}: dates filled from your schedule.`,
          );
        } else {
          setScheduleContext(`${confirmation}: your entered dates were kept.`);
        }
        return;
      }

      const today = new Date(`${guamBusinessDate()}T12:00:00`);
      let startDate: Date;
      let endDate: Date;
      if (schedule.period_rule === 'semimonthly') {
        const firstHalf = today.getDate() <= 15;
        startDate = new Date(today.getFullYear(), today.getMonth(), firstHalf ? 1 : 16);
        endDate = firstHalf
          ? new Date(today.getFullYear(), today.getMonth(), 15)
          : new Date(today.getFullYear(), today.getMonth() + 1, 0);
      } else if (schedule.period_rule === 'biweekly') {
        const anchorDate = new Date(`${schedule.period_anchor_date}T12:00:00`);
        const elapsedDays = Math.floor((today.getTime() - anchorDate.getTime()) / 86_400_000);
        const cycleOffset = Math.floor(elapsedDays / 14) * 14;
        startDate = new Date(anchorDate);
        startDate.setDate(anchorDate.getDate() + cycleOffset);
        endDate = new Date(startDate);
        endDate.setDate(startDate.getDate() + 13);
      } else {
        startDate = new Date(today);
        const startWeekday = schedule.period_start_weekday ?? 0;
        const daysSinceStart = (today.getDay() - startWeekday + 7) % 7;
        startDate.setDate(today.getDate() - daysSinceStart);
        endDate = new Date(startDate);
        endDate.setDate(startDate.getDate() + 6);
      }

      const payDate = schedule.pay_date_rule === 'days_after_period_end'
        ? new Date(endDate)
        : schedule.pay_date_rule === 'semimonthly_15th_and_month_end'
          ? endDate.getDate() === 15
            ? new Date(endDate.getFullYear(), endDate.getMonth() + 1, 0)
            : new Date(endDate.getFullYear(), endDate.getMonth() + 1, 15)
        : null;
      if (payDate && schedule.pay_date_rule === 'days_after_period_end') payDate.setDate(endDate.getDate() + (schedule.pay_date_offset_days ?? 0));

      let selectedPayDate = payDate ? toDateInput(payDate) : '';
      let ruleMoved = false;
      if (selectedPayDate) {
        // The company's weekend and holiday rule decides the offered date; the
        // payday notice under Pay Date says why and asks for any confirmation.
        try {
          const proposal = await payScheduleSettingsApi.paydayProposal(toDateInput(startDate), toDateInput(endDate));
          if (!isCurrentRequest()) return;
          if (proposal.payday_decision) {
            ruleMoved = proposal.payday_decision.pay_on !== selectedPayDate;
            selectedPayDate = proposal.payday_decision.pay_on;
          }
        } catch {
          if (!isCurrentRequest()) return;
        }
      }
      if (!createDatesEditedRef.current) {
        setFormData((current) => ({
          ...current,
          start_date: toDateInput(startDate),
          end_date: toDateInput(endDate),
          pay_date: selectedPayDate,
        }));
        if (!isComparisonOnlyPayDate(selectedPayDate)) void loadCurrentNextCheckNumber();
      }
      setScheduleContext(`${confirmation}: ${schedule.frequency} boundary rule applied${schedule.pay_date_rule === 'semimonthly_15th_and_month_end' ? '; scheduled paydays are the 15th and month end' : payDate ? ' with the configured pay-date offset' : '; enter the pay date manually'}${ruleMoved ? '; the payday rule moved the pay date (see Pay Date)' : ''}.`);
    } catch {
      if (!isCurrentRequest()) return;
      if (!createDatesEditedRef.current) {
        setFormData((current) => ({ ...current, start_date: '', end_date: '', pay_date: '' }));
      }
      setScheduleContext('Schedule settings could not be loaded. Enter and verify all dates manually.');
    }
  };

  const loadCurrentNextCheckNumber = async (): Promise<void> => {
    const requestId = ++checkSettingsRequestIdRef.current;
    const requestedCompanyId = activeCompanyId;
    const isCurrentRequest = (): boolean => (
      requestId === checkSettingsRequestIdRef.current
      && requestedCompanyId === activeCompanyIdRef.current
    );

    if (!requestedCompanyId) {
      setCurrentNextCheckNumber(null);
      setCheckSettingsError(null);
      setLoadingCheckSettings(false);
      return;
    }

    try {
      setLoadingCheckSettings(true);
      setCheckSettingsError(null);
      const response = await companiesApi.get(requestedCompanyId);
      if (!isCurrentRequest()) return;
      setCurrentNextCheckNumber(response.company.next_check_number ?? null);
    } catch (err) {
      if (!isCurrentRequest()) return;
      setCurrentNextCheckNumber(null);
      const message = err instanceof Error ? err.message : 'Unable to load current check settings.';
      setCheckSettingsError(message);
    } finally {
      if (isCurrentRequest()) setLoadingCheckSettings(false);
    }
  };

  const openCreateModal = () => {
    if (readOnlyWorkspace) return;
    createDatesEditedRef.current = false;
    setFormData({ start_date: '', end_date: '', pay_date: '', starting_check_number: '', notes: '', run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true });
    void setDefaultDates();
    setCreateError(null);
    setError(null);
    setCurrentNextCheckNumber(null);
    setCheckSettingsError(null);
    setIsCreateOpen(true);
    if (!comparisonOnlyForSelectedPayDate) void loadCurrentNextCheckNumber();
  };

  // Keep the period end and payday explicit after a historical boundary.
  useEffect(() => {
    if (readOnlyWorkspace || trainingReplayWorkspace) return;
    if (searchParams.get('new_final') === '1') {
      ++defaultDatesRequestIdRef.current;
      createDatesEditedRef.current = true;
      setFormData({ start_date: '', end_date: '', pay_date: '', starting_check_number: '', notes: '', run_purpose: 'final', includes_base_salary: false, includes_recurring_items: false });
      setScheduleContext('');
      setIsCreateOpen(true);
      const next = new URLSearchParams(searchParams);
      next.delete('new_final');
      next.delete('new_after');
      setSearchParams(next, { replace: true });
      return;
    }
    // From a "Next pay period not ready" warning: the schedule's regular period.
    const regular = searchParams.get('new_regular')?.match(/^(\d{4}-\d{2}-\d{2})_(\d{4}-\d{2}-\d{2})(?:_(\d{4}-\d{2}-\d{2}))?$/);
    if (regular) {
      ++defaultDatesRequestIdRef.current;
      createDatesEditedRef.current = true;
      setFormData({ start_date: regular[1], end_date: regular[2], pay_date: regular[3] ?? '', starting_check_number: '', notes: '', run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true });
      setScheduleContext('Dates from this client’s confirmed pay schedule. Check them, then create the pay run.');
      setIsCreateOpen(true);
      const next = new URLSearchParams(searchParams);
      next.delete('new_regular');
      setSearchParams(next, { replace: true });
      return;
    }
    const after = searchParams.get('new_after');
    if (!after || !/^\d{4}-\d{2}-\d{2}$/.test(after)) return;
    const date = new Date(`${after}T12:00:00Z`);
    if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 10) !== after) return;
    date.setUTCDate(date.getUTCDate() + 1);
    ++defaultDatesRequestIdRef.current;
    createDatesEditedRef.current = true;
    setFormData({ start_date: date.toISOString().slice(0, 10), end_date: '', pay_date: '', starting_check_number: '', notes: '', run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true });
    setScheduleContext('First live payroll after the recorded history. Confirm the period end and first unpaid pay date with the client.');
    setIsCreateOpen(true);
    const next = new URLSearchParams(searchParams);
    next.delete('new_after');
    setSearchParams(next, { replace: true });
  }, [searchParams, setSearchParams, readOnlyWorkspace, trainingReplayWorkspace, activeCompanyId]);

  const handleCreateOpenChange = (open: boolean) => {
    setIsCreateOpen(open);
    if (!open) {
      setCreateError(null);
      setCurrentNextCheckNumber(null);
      setCheckSettingsError(null);
      setLoadingCheckSettings(false);
    }
  };

  const handleEditOpenChange = (open: boolean) => {
    setIsEditOpen(open);
    if (!open) {
      setEditError(null);
      setEditingPayPeriod(null);
    }
  };

  const companyPayPeriods = useMemo(
    () => payPeriodCompanyId === activeCompanyId ? payPeriods : [],
    [activeCompanyId, payPeriodCompanyId, payPeriods],
  );
  const companyStatusCounts = payPeriodCompanyId === activeCompanyId ? statusCounts : {};
  const visiblePayPeriods = companyPayPeriods;
  const refreshing = loading && visiblePayPeriods.length > 0;
  refreshingRef.current = refreshing;
  // Rows wait for the notices above them, or they'd shift under a click.
  const readinessShown = !readOnlyWorkspace && !trainingReplayWorkspace && Boolean(activeCompanyId);
  const settledBanners = bannerVisit.company === activeCompanyId ? bannerVisit.settled : new Set<string>();
  const bannersSettled = settledBanners.has('tax') && (!readinessShown || settledBanners.has('readiness'));
  const holdRows = (loading && !refreshing) || !bannersSettled;
  const recordDestination = (period: PayrollHistoryRecord, tab: PayRunWorkspaceTab): string => {
    if (period.record_type === 'imported' && activeCompanyId) {
      return importedPayRunPath(activeCompanyId, period.id, { returnTo });
    }
    return payRunDestination(period.id, tab);
  };

  return (
    <div>
      <Header
        title="Pay periods"
        description="Choose a pay period to review its employees, totals and next step. Imported prior-provider history is read-only."
        actions={
          readOnlyWorkspace || trainingReplayWorkspace || recordedHistoryCount !== null ? undefined : (
            <Button onClick={openCreateModal}>
              {goLiveGate?.comparison_only ? 'New Comparison Run' : 'New Pay Period'}
            </Button>
          )
        }
      />

      <div className="p-4 sm:p-6 lg:p-8">
        <TaxYearWarning companyId={activeCompanyId} showSettingsLink={isAdmin} onSettled={() => markBannerSettled(activeCompanyId, 'tax')} />
        {readinessShown && (
          <NextPayPeriodReadiness
            className="mb-4"
            companyId={activeCompanyId}
            onNavigate={(_alert, path) => navigate(path)}
            onSettled={() => markBannerSettled(activeCompanyId, 'readiness')}
          />
        )}
        {historyAvailable && recordedHistoryCount === null && activeCompanyId && !readOnlyWorkspace && <PriorProviderHistoryNotice companyId={activeCompanyId} />}
        {recordedHistoryCount !== null && activeCompanyId && !readOnlyWorkspace && <PriorProviderHistoryRecordedNotice companyId={activeCompanyId} periodCount={recordedHistoryCount} />}
        {trainingReplayWorkspace && (
          <div className="mb-4">
            <h2 className="sr-only">Complete the practice payrolls from oldest to newest</h2>
            <TrainingWorkflowGuide />
          </div>
        )}
        {unconfirmedChanges !== null && activeCompanyId && (
          <div className="mb-4 rounded-lg border border-neutral-200 bg-white p-3 text-sm text-neutral-700">
            {unconfirmedChanges > 0 && <span className="mr-2">{contactChangeWarning(unconfirmedChanges)}</span>}
            <Link className="font-medium text-primary-700 underline" to={confirmationPath}>Changes to confirm</Link>
          </div>
        )}
        {goLiveGate?.comparison_only && (
          <div className="mb-4 rounded-xl border border-amber-200 bg-amber-50 p-4 text-amber-950">
            <div className="flex items-start gap-3">
              <LockKeyhole className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" aria-hidden="true" />
              <div>
                <p className="font-semibold">Live payroll stays locked during cutover review</p>
                <p className="mt-1 text-sm leading-6 text-amber-900">
                  Payrolls dated {goLiveGate.effective_on ? formatDate(goLiveGate.effective_on) : 'after the cutover'} or later are created as comparison runs and cannot be committed until technical and operations approval is complete.
                </p>
              </div>
            </div>
          </div>
        )}
        {/* Error display */}
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {calculationResult && <ActionFeedback tone={calculationResult.failed ? 'error' : 'success'} message={calculationResult.summary}>
          <p>{calculationResult.summary}</p>
          {calculationResult.failed && activeCompanyId && <div className="mt-3"><PayrollCalculationIssues failures={calculationResult.failures} names={calculationResult.names} companyId={activeCompanyId} year={calculationResult.year} returnTo={payRunDestination(calculationResult.id, 'work')} /></div>}
          <button type="button" className="mt-3 min-h-11 rounded-full border border-primary-200 px-4 py-2 font-semibold text-primary-800" onClick={() => navigate(payRunDestination(calculationResult.id, 'work'))}>Open payroll results</button>
        </ActionFeedback>}
        {switchNotice && (
          <div
            role="status"
            className="mb-4 flex items-start justify-between gap-3 rounded-lg border border-primary-200 bg-primary-50 p-4 text-primary-800"
          >
            <span>{switchNotice}</span>
            <button
              type="button"
              onClick={() => setSwitchNotice(null)}
              className="shrink-0 rounded-md px-2 py-1 text-sm font-medium text-primary-700 transition-colors hover:bg-primary-100 hover:text-primary-900"
              aria-label="Dismiss company switch notice"
            >
              Dismiss
            </button>
          </div>
        )}

        {/* Status filter tabs: one row that scrolls sideways when it doesn't fit */}
        <div className="mb-4">
          <div role="group" aria-label="Filter pay periods by status" data-scroll-row className="-m-2 flex flex-nowrap gap-2 overflow-x-auto p-2">
            <Button
              variant={statusFilter === undefined ? 'primary' : 'outline'}
              size="sm"
              className="shrink-0"
              aria-pressed={statusFilter === undefined}
              onClick={() => updateViewParam('status')}
            >
              All ({Object.values(companyStatusCounts).reduce((a, b) => a + b, 0)})
            </Button>
            {(['draft', 'calculated', 'approved', 'committed', 'locked'] as const).map((status) => (
              <Button
                key={status}
                variant={statusFilter === status ? 'primary' : 'outline'}
                size="sm"
                className="shrink-0"
                aria-pressed={statusFilter === status}
                onClick={() => updateViewParam('status', status)}
              >
                {status === 'locked' ? 'Imported & locked' : payPeriodStatusConfig[status]?.label || status} ({companyStatusCounts[status] || 0})
              </Button>
            ))}
          </div>
        </div>

        <div className="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <div className="relative w-full max-w-md">
            <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-600" />
            <Input
              aria-label="Search pay periods"
              placeholder="Search pay periods..."
              value={searchText}
              onChange={(e) => setSearchText(e.target.value)}
              className="pl-10"
            />
          </div>
          <div className="grid grid-cols-1 gap-3 sm:flex sm:flex-wrap">
            <Label htmlFor="pay-period-source-filter" className="sr-only">Filter pay periods by source</Label>
            <Select
              id="pay-period-source-filter"
              value={sourceFilter}
              onChange={(e) => updateViewParam('source', e.target.value)}
              className="w-full sm:w-44"
            >
              <option value="all">All sources</option>
              <option value="cornerstone">Cornerstone</option>
              <option value="quickbooks">QuickBooks imports</option>
              <option value="prior_provider">Prior-provider history</option>
            </Select>
            <Select
              aria-label="Sort pay periods by"
              value={sortBy}
              onChange={(e) => updateViewParam('sort', e.target.value)}
              className="w-full sm:w-44"
            >
              <option value="pay_period">Sort: Pay Period</option>
              <option value="pay_date">Sort: Pay Date</option>
              <option value="processed">Sort: Processed</option>
              <option value="employees">Sort: Employees</option>
              <option value="gross">Sort: Gross Pay</option>
              <option value="net">Sort: Net Pay</option>
              <option value="status">Sort: Status</option>
              <option value="source">Sort: Source</option>
            </Select>
            <Label htmlFor="pay-period-year-filter" className="sr-only">Filter pay periods by year</Label>
            <Select
              id="pay-period-year-filter"
              value={yearFilter}
              onChange={(e) => updateViewParam('year', e.target.value)}
              className="w-full sm:w-32"
            >
              <option value="">All years</option>
              {years.map((year) => <option key={year} value={year}>{year}</option>)}
            </Select>
            <Select
              aria-label="Sort direction"
              value={sortDirection}
              onChange={(e) => updateViewParam('direction', e.target.value)}
              className="w-full sm:w-32"
            >
              <option value="desc">Descending</option>
              <option value="asc">Ascending</option>
            </Select>
          </div>
        </div>

        {/* Pay Period Table */}
        <div className="mb-2 flex min-h-6 justify-end"><UpdatingIndicator active={refreshing} /></div>
        <Card>
          {holdRows ? (
            <LoadingRegion label="Loading pay periods" className="px-4 py-1 sm:px-6">
              <ListRowsSkeleton rows={5} />
            </LoadingRegion>
          ) : visiblePayPeriods.length === 0 ? (
            <div className="p-8 text-center text-neutral-600">
              {searchTerm
                ? 'No pay periods match the current filters.'
                : readOnlyWorkspace
                  ? 'This workspace has no pay periods to review.'
                  : recordedHistoryCount !== null
                    ? (yearFilter || statusFilter || sourceFilter !== 'all'
                      ? 'No pay periods match the current filters.'
                      : 'Recorded previous-provider pay runs appear here after year-to-date is turned on.')
                    : 'No pay periods found. Create your first pay period to get started.'}
            </div>
          ) : (
            <div aria-busy={refreshing || undefined}>
              <div inert={refreshing} className={`transition-opacity duration-150 motion-reduce:transition-none ${refreshing ? 'opacity-60' : ''}`}>
              <div className="space-y-3 p-3 sm:hidden">
                {visiblePayPeriods.map((period) => (
                  <PayPeriodMobileCard
                    key={period.key}
                    period={period}
                    readOnly={readOnlyWorkspace || period.test_workspace_role === 'baseline'}
                    commitBlocked={trainingReplayWorkspace || Boolean(period.parallel_run)}
                    actionInFlight={actionInFlight}
                    stale={refreshing}
                    onView={() => navigate(recordDestination(period, 'overview'))}
                    onEnterHours={() => navigate(recordDestination(period, 'work'))}
                    onEdit={() => openEditModal(period)}
                    onDelete={() => openDeleteDialog(period.id)}
                    onRun={() => handleRunPayroll(period.id)}
                    onApprove={() => handleApprove(period.id)}
                    approveSendsToClient={approveSendsToClient}
                    onCommit={() => handleCommit(period.id)}
                  />
                ))}
              </div>
              <div className="hidden sm:block">
                <Table stickyHeader containerClassName="max-h-[32rem]" className="[&_td]:px-3 [&_th]:px-3">
                  <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="min-w-[165px] bg-neutral-50">Pay Period</TableHead>
                  <TableHead>Pay Date</TableHead>
                  <TableHead>Employees</TableHead>
                  <TableHead>Gross Pay</TableHead>
                  <TableHead>Net Pay</TableHead>
                  <TableHead>Status</TableHead>
                  <TableHead>Processed</TableHead>
                  <TableHead className="sticky right-0 z-20 w-[140px] min-w-[140px] border-l border-neutral-200 bg-neutral-50 text-right">Actions</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {visiblePayPeriods.map((period, index) => {
                  const rowTone = index % 2 === 0 ? 'bg-white' : 'bg-neutral-100';
                  const periodReadOnly = readOnlyWorkspace || period.test_workspace_role === 'baseline';
                  const commitBlocked = trainingReplayWorkspace || Boolean(period.parallel_run);
                  return (
                    <TableRow key={period.key} className={rowTone}>
                      <TableCell stickyLeft className={`min-w-[165px] ${rowTone}`}>
                        <span className="font-medium text-neutral-900">
                          {formatDateRange(period.start_date, period.end_date)}
                        </span>
                        <div className="flex flex-col items-start gap-1">
                          <Badge variant={period.run_purpose === 'regular' ? 'default' : 'warning'}>
                            {RUN_PURPOSE_LABELS[period.run_purpose] || period.run_purpose}
                          </Badge>
                          {!period.includes_base_salary && <span className="text-xs font-medium text-primary-700">No base salary</span>}
                          <Badge variant={period.record_type === 'imported' ? 'warning' : 'default'}>
                            {period.record_type === 'imported' ? period.source.label : 'Cornerstone'}
                          </Badge>
                          {period.test_workspace_role === 'baseline' && <span className="inline-flex items-center"><Badge variant="warning">Locked reference history</Badge><HelpTip label="locked reference history">Copied payrolls preserve year-to-date totals and cannot be edited.</HelpTip></span>}
                          {period.test_workspace_role === 'practice' && <span className="inline-flex items-center"><Badge variant="info">Practice payroll</Badge><HelpTip label="practice payroll">A real completed payroll recreated for training, with original inputs but no copied result.</HelpTip></span>}
                        </div>
                        {period.client_files_status && <p className="mt-1 text-xs text-neutral-700">{CLIENT_FILES_LABEL[period.client_files_status]}</p>}
                      </TableCell>
                      <TableCell className={rowTone}>
                        <span className="text-sm text-neutral-700">
                          {formatDate(period.pay_date, { includeWeekday: true })}
                        </span>
                      </TableCell>
                      <TableCell className={rowTone}>
                        <span className="text-sm text-neutral-700">
                          {period.employee_count || 0}
                        </span>
                      </TableCell>
                      <TableCell className={rowTone}>
                        <span className="font-medium text-neutral-900">
                          {period.total_gross ? formatCurrency(period.total_gross) : '—'}
                        </span>
                      </TableCell>
                      <TableCell className={rowTone}>
                        <span className="font-medium text-neutral-900">
                          {period.total_net ? formatCurrency(period.total_net) : '—'}
                        </span>
                      </TableCell>
                      <TableCell className={rowTone}>
                        <div className="flex flex-col gap-1 items-start">
                          <Badge
                            variant={
                              period.correction_status === 'voided' ? 'danger' :
                              period.status === 'committed' || period.status === 'locked' ? 'success' :
                              period.status === 'approved' ? 'info' :
                              period.status === 'calculated' ? 'warning' :
                              'default'
                            }
                          >
                            {payPeriodListStatus(period)}
                          </Badge>
                          {period.clientApproval && <span className="text-xs text-neutral-600">{FIRM_APPROVED_TEXT}</span>}
                          {period.correction_status === 'correction' && (
                            <Badge variant="warning">Correction</Badge>
                          )}
                        </div>
                      </TableCell>
                      <TableCell className={rowTone}>
                        {period.processed_at ? (
                          <div className="text-sm">
                            <p className="font-medium text-neutral-900">
                              {formatGuamDateTimeShort(period.processed_at)}
                            </p>
                            <p className="text-xs text-neutral-600">
                              {period.processed_by_name ? `by ${period.processed_by_name}` : 'Operator not recorded'}
                            </p>
                          </div>
                        ) : (
                          <span className="text-sm text-neutral-600">Not processed</span>
                        )}
                      </TableCell>
                      <TableCell className={`sticky right-0 z-10 w-[140px] min-w-[140px] border-l border-neutral-200 text-right shadow-[-12px_0_18px_-14px_rgba(15,23,42,0.45)] ${rowTone}`}>
                        <div className="flex items-center justify-end gap-1">
                          <Button variant="outline" size="sm" disabled={refreshing} onClick={() => navigate(recordDestination(period, 'overview'))}>View</Button>
                          {!periodReadOnly && (period.capabilities.edit || period.capabilities.delete
                            || period.capabilities.enter_hours || (period.capabilities.run && period.status === 'calculated')
                            || (!commitBlocked && period.capabilities.commit)) && (
                            <Button variant="ghost" size="sm" aria-label={`More actions for ${formatDateRange(period.start_date, period.end_date)}`}
                              disabled={refreshing} onClick={() => setActionPeriodKey(period.key)}>
                              <Ellipsis className="h-4 w-4" aria-hidden="true" />
                            </Button>
                          )}
                        </div>
                        {period.parallel_run && <Badge variant="info">Cannot commit</Badge>}
                        {periodReadOnly && <Badge variant="default">Read only</Badge>}
                        {actionPeriodKey === period.key && !periodReadOnly && !refreshing && (
                          <Dialog open onOpenChange={(open) => { if (!open) setActionPeriodKey(null); }}>
                            <DialogContent>
                              <DialogTitle>Pay period actions</DialogTitle>
                              <DialogDescription>{formatDateRange(period.start_date, period.end_date)}</DialogDescription>
                              <div className="mt-4 flex flex-wrap gap-2 text-left">
                                {period.capabilities.enter_hours && <Button variant="outline" onClick={() => {
                                  setActionPeriodKey(null);
                                  navigate(recordDestination(period, 'work'));
                                }}>Enter Hours</Button>}
                                {period.capabilities.edit && <Button variant="outline" onClick={() => {
                                  setActionPeriodKey(null);
                                  openEditModal(period);
                                }}>Edit</Button>}
                                {period.capabilities.run && period.status === 'calculated' && <>
                                  <Button variant="outline" disabled={actionInFlight !== null} onClick={() => {
                                    setActionPeriodKey(null);
                                    void handleRunPayroll(period.id);
                                  }}>Recalculate</Button>
                                  {period.capabilities.approve && <Button disabled={actionInFlight !== null} onClick={() => {
                                    setActionPeriodKey(null);
                                    void handleApprove(period.id);
                                  }}>{approveSendsToClient ? 'Approve and send to client' : 'Approve'}</Button>}
                                </>}
                                {!commitBlocked && period.capabilities.commit && <Button disabled={actionInFlight !== null} onClick={() => {
                                  setActionPeriodKey(null);
                                  void handleCommit(period.id);
                                }}>Commit</Button>}
                                {period.capabilities.delete && <Button variant="danger" disabled={actionInFlight !== null} onClick={() => {
                                  setActionPeriodKey(null);
                                  openDeleteDialog(period.id);
                                }}>Delete</Button>}
                              </div>
                            </DialogContent>
                          </Dialog>
                        )}
                      </TableCell>
                    </TableRow>
                  );
                })}
                  </TableBody>
                </Table>
              </div>
              </div>
            </div>
          )}
        </Card>

        {totalPages > 1 && (
          <div className="mt-4 flex items-center justify-between">
            <p className="text-sm text-neutral-500">Page {page} of {totalPages}</p>
            <div className="flex gap-2">
              <Button variant="outline" size="sm" disabled={page <= 1 || loading} onClick={() => updateViewParam('page', String(page - 1))}>Previous</Button>
              <Button variant="outline" size="sm" disabled={page >= totalPages || loading} onClick={() => updateViewParam('page', String(page + 1))}>Next</Button>
            </div>
          </div>
        )}

        {/* Workflow explanation */}
        {!readOnlyWorkspace && !trainingReplayWorkspace && <Card className="mt-6">
          <details className="p-4">
            <summary className="cursor-pointer py-1 font-semibold text-primary-800">How payroll moves from draft to payment</summary>
            <h3 className="sr-only">Payroll Workflow</h3>
            <div className="grid gap-4 sm:flex sm:items-center sm:justify-between">
              <div className="flex items-center gap-2">
                <div className="w-8 h-8 bg-neutral-100 rounded-full flex items-center justify-center">
                  <span className="text-sm font-medium text-neutral-600">1</span>
                </div>
                <div>
                  <p className="font-medium text-neutral-900">Draft</p>
                  <p className="text-sm text-neutral-600">Create pay period</p>
                </div>
              </div>
              <div className="hidden flex-1 h-px bg-neutral-300 mx-4 sm:block" />
              <div className="flex items-center gap-2">
                <div className="w-8 h-8 bg-yellow-100 rounded-full flex items-center justify-center">
                  <span className="text-sm font-medium text-warning-800">2</span>
                </div>
                <div>
                  <p className="font-medium text-neutral-900">Calculated</p>
                  <p className="text-sm text-neutral-600">Review totals</p>
                </div>
              </div>
              <div className="hidden flex-1 h-px bg-neutral-300 mx-4 sm:block" />
              <div className="flex items-center gap-2">
                <div className="w-8 h-8 bg-blue-100 rounded-full flex items-center justify-center">
                  <span className="text-sm font-medium text-blue-600">3</span>
                </div>
                <div>
                  <p className="font-medium text-neutral-900">Approved</p>
                  <p className="text-sm text-neutral-600">Ready to commit</p>
                </div>
              </div>
              <div className="hidden flex-1 h-px bg-neutral-300 mx-4 sm:block" />
              <div className="flex items-center gap-2">
                <div className="w-8 h-8 bg-green-100 rounded-full flex items-center justify-center">
                  <span className="text-sm font-medium text-success-800">4</span>
                </div>
                <div>
                  <p className="font-medium text-neutral-900">Committed</p>
                  <p className="text-sm text-neutral-600">Locked & finalized</p>
                </div>
              </div>
            </div>
            <p className="mt-4 text-sm text-neutral-600">Committed payroll is saved. Prepare checks and record issuance or bank confirmation separately in Checks & direct deposit.</p>
          </details>
        </Card>}
      </div>

      {/* Create Pay Period Modal */}
      {commitReview && <PayrollCommitDialog open payPeriod={commitReview}
        companyName={activeCompany?.name ?? `Company #${commitReview.company_id ?? ''}`}
        processing={actionInFlight === `commit-${commitReview.id}`}
        onCancel={() => setCommitReview(null)} onConfirm={confirmCommit} />}
      <Dialog open={deletingPeriod !== null} onOpenChange={(open) => {
        if (!open && actionInFlight === null) {
          setDeletingPeriod(null);
          setDeleteAcknowledged(false);
        }
      }}>
        <DialogContent className="w-full max-w-lg" aria-describedby="delete-pay-run-description">
          <DialogHeader>
            <DialogTitle>Delete unfinished pay run?</DialogTitle>
            <DialogDescription id="delete-pay-run-description">
              This permanently deletes this unfinished run and its entered hours. This cannot be undone.
            </DialogDescription>
          </DialogHeader>
          {deletingPeriod && <dl className="my-4 grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-2 text-sm [&>dd]:break-words">
            <dt className="font-medium">Client</dt><dd>{activeCompany?.name ?? 'Client'}</dd>
            <dt className="font-medium">Period</dt><dd>{formatDateRange(deletingPeriod.start_date, deletingPeriod.end_date)}</dd>
            <dt className="font-medium">Pay date</dt><dd>{formatDate(deletingPeriod.pay_date)}</dd>
            <dt className="font-medium">Status</dt><dd>{payPeriodStatusConfig[deletingPeriod.status]?.label ?? deletingPeriod.status}</dd>
            <dt className="font-medium">Employees</dt><dd>{deletingPeriod.employee_count ?? deletingPeriod.payroll_items?.length ?? 'Unavailable'}</dd>
            <dt className="font-medium">Gross pay</dt><dd>{formatCurrency(deletingPeriod.total_gross ?? 0)}</dd>
          </dl>}
          {deleteNeedsAcknowledgement && <label className="mb-4 flex min-h-11 cursor-pointer items-start gap-3 rounded-lg border border-neutral-200 p-3 text-sm">
            <input type="checkbox" className="mt-0.5 h-5 w-5 shrink-0" checked={deleteAcknowledged}
              disabled={actionInFlight !== null} onChange={(event) => setDeleteAcknowledged(event.target.checked)} />
            I understand this deletes the entered hours
          </label>}
          <DialogFooter>
            <Button variant="outline" onClick={() => { setDeletingPeriod(null); setDeleteAcknowledged(false); }} disabled={actionInFlight !== null}>Cancel</Button>
            <Button variant="danger" onClick={() => void handleDelete()} disabled={actionInFlight !== null || (deleteNeedsAcknowledgement && !deleteAcknowledged)}>
              {actionInFlight?.startsWith('delete-') ? 'Deleting…' : 'Delete pay run'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={isCreateOpen && !readOnlyWorkspace} onOpenChange={handleCreateOpenChange}>
        <DialogContent>
          <form onSubmit={handleCreate}>
            <DialogHeader>
              <DialogTitle>{comparisonOnlyForSelectedPayDate ? 'New Comparison Run' : 'New Pay Period'}</DialogTitle>
              <DialogDescription>
                {comparisonOnlyForSelectedPayDate
                  ? 'Build and reconcile payroll safely. This run cannot be committed while cutover approval is open.'
                  : 'Create a payroll run with an explicit purpose and verified dates.'}
              </DialogDescription>
            </DialogHeader>
            {unconfirmedChanges != null && unconfirmedChanges > 0 && (
              <p role="status" className="mt-3 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950">
                {contactChangeWarning(unconfirmedChanges)} You can still create this run.
              </p>
            )}
            {createError && <ActionFeedback retryKey={createErrorFeedbackAttempt} tone="error" message={createError} />}
            <div className="grid gap-4 py-4">
              {!creatingBonus && <div className="rounded-lg border border-primary-100 bg-primary-50 px-3 py-2 text-xs font-medium leading-5 text-primary-800">{scheduleContext}</div>}
              <div className="rounded-xl border border-neutral-200 bg-neutral-50/80 p-4">
                <div className="grid gap-4 sm:grid-cols-2">
                  <div className="space-y-2">
                    <Label htmlFor="run_purpose">Run purpose</Label>
                    <Select
                      id="run_purpose"
                      value={formData.run_purpose}
                      onChange={(event) => {
                        const runPurpose = event.target.value as PayRunPurpose;
                        const changingBonus = creatingBonus || runPurpose === 'bonus';
                        if (changingBonus) {
                          createDatesEditedRef.current = runPurpose === 'bonus';
                          setCreatePayDateConfirmed(false);
                        }
                        setFormData({
                          ...formData,
                          ...(changingBonus ? { start_date: '', end_date: '', pay_date: '' } : {}),
                          run_purpose: runPurpose, includes_base_salary: runPurpose === 'regular', includes_recurring_items: runPurpose === 'regular',
                        });
                        if (creatingBonus) void setDefaultDates();
                      }}
                    >
                      {Object.entries(RUN_PURPOSE_LABELS).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
                    </Select>
                  </div>
                  <label className="flex items-start gap-3 rounded-xl border border-neutral-200 bg-white p-3">
                    <input
                      type="checkbox"
                      className="mt-1 h-4 w-4 rounded border-neutral-300 text-primary-600"
                      checked={formData.includes_base_salary}
                      disabled={formData.run_purpose === 'off_cycle_tips'}
                      onChange={(event) => setFormData({ ...formData, includes_base_salary: event.target.checked })}
                    />
                    <span><span className="block text-sm font-semibold text-neutral-900">Include ordinary base salary</span><span className="mt-1 block text-xs leading-5 text-neutral-500">Regular payroll includes it by default. Non-regular runs do not.</span></span>
                  </label>
                  <label className="flex items-start gap-3 rounded-xl border border-neutral-200 bg-white p-3 sm:col-span-2">
                    <input
                      type="checkbox"
                      className="mt-1 h-4 w-4 rounded border-neutral-300 text-primary-600"
                      checked={formData.includes_recurring_items}
                      onChange={(event) => setFormData({ ...formData, includes_recurring_items: event.target.checked })}
                    />
                    <span><span className="block text-sm font-semibold text-neutral-900">Include recurring employee setup</span><span className="mt-1 block text-xs leading-5 text-neutral-500">Adds each employee’s recurring earnings, deductions, loans, retirement, employer contributions, and extra withholding. Special runs leave these out unless you choose this.</span></span>
                  </label>
                </div>
                {formData.run_purpose === 'off_cycle_tips' && <p className="mt-3 text-xs font-medium text-primary-800">Tips-only runs exclude ordinary salary and automatic flat-fee contractor pay.</p>}
                {formData.run_purpose !== 'regular' && formData.run_purpose !== 'off_cycle_tips' && formData.includes_base_salary && <p className="mt-3 text-xs font-medium text-warning-800">You deliberately enabled base salary for a non-regular run. Verify this is intended before calculating payroll.</p>}
                {formData.run_purpose !== 'regular' && formData.includes_recurring_items && <p className="mt-3 text-xs font-medium text-warning-800">You deliberately enabled recurring employee setup for a special run. Review every recurring item before calculating payroll.</p>}
                {formData.run_purpose === 'regular' && !formData.includes_recurring_items && <p className="mt-3 text-xs font-medium text-warning-800">Recurring employee setup is excluded from this regular payroll. Confirm that every recurring deduction and contribution should be skipped.</p>}
              </div>
              {!creatingBonus && <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                <div className="space-y-2">
                  <Label htmlFor="start_date">Start Date</Label>
                  <Input
                    id="start_date"
                    type="date"
                    value={formData.start_date}
                    onChange={(e) => {
                      createDatesEditedRef.current = true;
                      setFormData({ ...formData, start_date: e.target.value });
                    }}
                    required
                  />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="end_date">End Date</Label>
                  <Input
                    id="end_date"
                    type="date"
                    value={formData.end_date}
                    onChange={(e) => {
                      createDatesEditedRef.current = true;
                      setFormData({ ...formData, end_date: e.target.value });
                    }}
                    required
                  />
                </div>
                {allowsSingleDay(formData.run_purpose) && <p className="text-xs leading-5 text-neutral-600 sm:col-span-2">Paying it on one day? Use the same start and end date.</p>}
              </div>}
              <div className="space-y-2">
                {(!creatingBonus || formData.pay_date) && <TaxYearWarning companyId={activeCompanyId} payDate={formData.pay_date} />}
                <Label htmlFor="pay_date">{creatingBonus ? 'Bonus payday' : 'Pay Date'}</Label>
                <Input
                  id="pay_date"
                  type="date"
                  value={formData.pay_date}
                  onChange={(e) => {
                    createDatesEditedRef.current = true;
                    const payDate = e.target.value;
                    const comparisonOnly = isComparisonOnlyPayDate(payDate);
                    setFormData({
                      ...formData,
                      pay_date: payDate,
                      starting_check_number: comparisonOnly ? '' : formData.starting_check_number,
                    });
                    setCreatePayDateConfirmed(false);
                    if (!comparisonOnly && currentNextCheckNumber == null && !loadingCheckSettings) {
                      void loadCurrentNextCheckNumber();
                    }
                  }}
                  required
                />
              </div>
              {creatingBonus && formData.pay_date && <p className="text-sm text-neutral-700">Pay period: {formatDate(formData.pay_date)} (one day).</p>}
              {!creatingBonus && <PaydayTimingWarning endDate={formData.end_date} payDate={formData.pay_date} regular={formData.run_purpose === 'regular'} />}
              {!creatingBonus && <PaydayRuleNotice startDate={formData.start_date} endDate={formData.end_date} payDate={formData.pay_date}
                regular={formData.run_purpose === 'regular'} confirmed={createPayDateConfirmed}
                onConfirmedChange={setCreatePayDateConfirmed} onDecision={setCreatePaydayDecision}
                onUseDate={(date) => { createDatesEditedRef.current = true; setFormData((current) => ({ ...current, pay_date: date })); setCreatePayDateConfirmed(false); }} />}
              {!comparisonOnlyForSelectedPayDate && <div className="space-y-2">
                <Label htmlFor="starting_check_number">Starting Check Number (optional)</Label>
                <Input
                  id="starting_check_number"
                  disabled={!canChangeCheckNumber}
                  inputMode="numeric"
                  value={formData.starting_check_number}
                  onChange={(e) => setFormData({ ...formData, starting_check_number: e.target.value })}
                  placeholder="Use current check settings"
                />
                <p className="text-xs text-neutral-600">
                  {!canChangeCheckNumber ? 'A manager or admin can change the starting check number in check settings.' : loadingCheckSettings
                    ? 'Checking current company check settings...'
                    : checkSettingsError
                      ? 'Could not load the current next check number. You can still enter an unused check number; the server will reject duplicates.'
                      : currentNextCheckNumber != null
                        ? `Current next check number is ${currentNextCheckNumber}. Leave blank to use that setting, or enter any unused check number if the physical stock is out of sequence.`
                        : 'Sets the company’s next payroll check number before checks are assigned. Leave blank to use the current check settings.'}
                </p>
                {checkSettingsError && !loadingCheckSettings && (
                  <div role="status" className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-xs text-amber-800">
                    <div className="flex items-start gap-2">
                      <AlertCircle className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
                      <div className="space-y-1">
                        <p>Current check-number settings did not load: {checkSettingsError}</p>
                        <button
                          type="button"
                          className="font-medium underline decoration-amber-400 underline-offset-2 hover:text-amber-900"
                          onClick={() => void loadCurrentNextCheckNumber()}
                        >
                          Try loading settings again
                        </button>
                      </div>
                    </div>
                  </div>
                )}
                {formData.starting_check_number.trim() &&
                  currentNextCheckNumber != null &&
                  /^\d+$/.test(formData.starting_check_number.trim()) &&
                  Number(formData.starting_check_number.trim()) < currentNextCheckNumber && (
                    <p className="text-xs font-medium text-amber-700">
                      This will move the sequence to a lower check number. That is allowed, but the number must not already be used.
                    </p>
                  )}
              </div>}
              <div className="space-y-2">
                <Label htmlFor="notes">Notes (optional)</Label>
                <Textarea
                  id="notes"
                  value={formData.notes}
                  onChange={(e) => setFormData({ ...formData, notes: e.target.value })}
                  placeholder="Any notes about this pay period..."
                />
              </div>
            </div>
            <DialogFooter className="sticky bottom-0 -mx-4 !flex-row gap-2 border-t border-neutral-200 bg-white px-4 pb-1 sm:-mx-6 sm:px-6">
              <Button className="flex-1 sm:flex-none" type="button" variant="outline" onClick={() => handleCreateOpenChange(false)}>
                Cancel
              </Button>
              <Button className="flex-1 sm:flex-none" type="submit" disabled={isSubmitting}>
                {isSubmitting ? 'Creating...' : comparisonOnlyForSelectedPayDate ? 'Create Comparison Run' : 'Create Pay Period'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* Edit Pay Period Modal */}
      <Dialog open={isEditOpen && !readOnlyWorkspace} onOpenChange={handleEditOpenChange}>
        <DialogContent>
          <form onSubmit={handleEdit}>
            <DialogHeader>
              <DialogTitle>Edit Pay Period</DialogTitle>
              <DialogDescription>
                Update pay period dates and notes before commit.
              </DialogDescription>
            </DialogHeader>
            {editError && <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />}
            <div className="grid gap-4 py-4">
              {editingPayPeriod?.status === 'draft' && (
                <div className="rounded-xl border border-neutral-200 bg-neutral-50/80 p-4">
                  <div className="grid gap-4 sm:grid-cols-2">
                    <div className="space-y-2"><Label htmlFor="edit_run_purpose">Run purpose</Label><Select id="edit_run_purpose" value={editFormData.run_purpose} onChange={(event) => { const runPurpose = event.target.value as PayRunPurpose; setEditFormData({ ...editFormData, run_purpose: runPurpose, includes_base_salary: runPurpose === 'regular', includes_recurring_items: runPurpose === 'regular' }); }}>{Object.entries(RUN_PURPOSE_LABELS).map(([value, label]) => <option key={value} value={value}>{label}</option>)}</Select></div>
                    <label className="flex items-start gap-3 rounded-xl border border-neutral-200 bg-white p-3"><input type="checkbox" className="mt-1 h-4 w-4 rounded border-neutral-300 text-primary-600" checked={editFormData.includes_base_salary} disabled={editFormData.run_purpose === 'off_cycle_tips'} onChange={(event) => setEditFormData({ ...editFormData, includes_base_salary: event.target.checked })} /><span><span className="block text-sm font-semibold text-neutral-900">Include ordinary base salary</span><span className="mt-1 block text-xs leading-5 text-neutral-500">Locked after payroll is calculated.</span></span></label>
                    <label className="flex items-start gap-3 rounded-xl border border-neutral-200 bg-white p-3 sm:col-span-2"><input type="checkbox" className="mt-1 h-4 w-4 rounded border-neutral-300 text-primary-600" checked={editFormData.includes_recurring_items} onChange={(event) => setEditFormData({ ...editFormData, includes_recurring_items: event.target.checked })} /><span><span className="block text-sm font-semibold text-neutral-900">Include recurring employee setup</span><span className="mt-1 block text-xs leading-5 text-neutral-500">Includes recurring earnings, deductions, loans, retirement, employer contributions, and extra withholding. Locked after payroll is calculated.</span></span></label>
                  </div>
                  {editFormData.run_purpose === 'off_cycle_tips' && <p className="mt-3 text-xs font-medium text-primary-800">Tips-only runs exclude ordinary salary and automatic flat-fee contractor pay.</p>}
                </div>
              )}
              <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                <div className="space-y-2">
                  <Label htmlFor="edit_start_date">Start Date</Label>
                  <Input
                    id="edit_start_date"
                    type="date"
                    value={editFormData.start_date}
                    onChange={(e) => setEditFormData({ ...editFormData, start_date: e.target.value })}
                    required
                  />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="edit_end_date">End Date</Label>
                  <Input
                    id="edit_end_date"
                    type="date"
                    value={editFormData.end_date}
                    onChange={(e) => setEditFormData({ ...editFormData, end_date: e.target.value })}
                    required
                  />
                </div>
                {allowsSingleDay(editFormData.run_purpose) && <p className="text-xs leading-5 text-neutral-600 sm:col-span-2">Paying it on one day? Use the same start and end date.</p>}
              </div>
              <div className="space-y-2">
                <TaxYearWarning companyId={activeCompanyId} payDate={editFormData.pay_date} />
                <Label htmlFor="edit_pay_date">Pay Date</Label>
                <Input
                  id="edit_pay_date"
                  type="date"
                  value={editFormData.pay_date}
                  onChange={(e) => { setEditFormData({ ...editFormData, pay_date: e.target.value }); setEditPayDateConfirmed(false); }}
                  required
                />
                <PaydayTimingWarning endDate={editFormData.end_date} payDate={editFormData.pay_date}
                  regular={editFormData.run_purpose === 'regular' && editingPayPeriod?.cycle !== 'supplemental' && editingPayPeriod?.correction_status !== 'correction'} />
                <PaydayRuleNotice startDate={editFormData.start_date} endDate={editFormData.end_date} payDate={editFormData.pay_date}
                  regular={editFormData.run_purpose === 'regular' && editingPayPeriod?.cycle !== 'supplemental' && editingPayPeriod?.correction_status !== 'correction'}
                  confirmed={editPayDateConfirmed} onConfirmedChange={setEditPayDateConfirmed} onDecision={setEditPaydayDecision}
                  onUseDate={(date) => { setEditFormData((current) => ({ ...current, pay_date: date })); setEditPayDateConfirmed(false); }} />
                {editingPayPeriod?.status !== 'draft' && (
                  editFormData.start_date !== editingPayPeriod?.start_date ||
                  editFormData.end_date !== editingPayPeriod?.end_date ||
                  editFormData.pay_date !== editingPayPeriod?.pay_date
                ) && (
                  <p className="text-xs text-amber-700">
                    Changing payroll dates will move this period back to draft so payroll can be recalculated with the new dates.
                  </p>
                )}
              </div>
              <div className="space-y-2">
                <Label htmlFor="edit_notes">Notes (optional)</Label>
                <Textarea
                  id="edit_notes"
                  value={editFormData.notes}
                  onChange={(e) => setEditFormData({ ...editFormData, notes: e.target.value })}
                  placeholder="Any notes about this pay period..."
                />
              </div>
            </div>
            <DialogFooter className="sticky bottom-0 -mx-4 !flex-row gap-2 border-t border-neutral-200 bg-white px-4 pb-1 sm:-mx-6 sm:px-6">
              <Button className="flex-1 sm:flex-none" type="button" variant="outline" onClick={() => handleEditOpenChange(false)}>
                Cancel
              </Button>
              <Button className="flex-1 sm:flex-none" type="submit" disabled={isEditSubmitting}>
                {isEditSubmitting ? 'Saving...' : 'Save Changes'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}

function contactChangeWarning(count: number) {
  return `${count} employee contact ${count === 1 ? 'change needs' : 'changes need'} confirmation on payroll.`;
}
