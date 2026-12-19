import { useCallback, useEffect, useId, useMemo, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { AlertTriangle, CalendarClock, CheckCircle2, ClipboardCheck, Scale, ShieldAlert } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { formatDate, formatGuamDateTime } from '@/lib/utils';
import { ApiError, payPeriodsApi } from '@/services/api';
import {
  canAccessFinalPayRehearsal,
  dollarsToCents,
  finalPayRehearsalsApi,
  formatIntegerCents,
  guamDateTimeWithOffset,
  integerCentsToDecimalInput,
  parsePositiveSafeIntegerId,
  type FinalPayDeliveryMethod,
  type FinalPayNoticeRecipient,
  type FinalPayRehearsal,
  type FinalPayRehearsalEvent,
  type FinalPayRehearsalStatus,
  type FinalPayResolutionKind,
  type SeparationKind,
  type SeparationPreview,
} from '@/services/final-pay-rehearsals';
import { supportToken } from '@/support/grant';
import type { Employee, PayPeriod } from '@/types';

const ELIGIBLE_FINAL_RUN_STATUSES = new Set(['calculated', 'approved', 'committed']);

interface Props {
  employee: Employee;
  companyId: number;
}

type GateState = 'checking' | 'ready' | 'error' | 'hidden';
type CalculatedActionTab = 'delivery' | 'dispute';
type RehearsalFormKey =
  | 'preview'
  | 'create'
  | 'select'
  | 'delivery'
  | 'dispute'
  | 'notice'
  | 'conceded_payment'
  | 'resolution';

const REHEARSAL_SCOPED_FORM_KEYS: readonly RehearsalFormKey[] = [
  'select',
  'delivery',
  'dispute',
  'notice',
  'conceded_payment',
  'resolution',
];

const SEPARATION_KIND_OPTIONS = [
  { value: 'discharge', label: 'Discharge (involuntary)' },
  { value: 'resignation', label: 'Resignation (voluntary)' },
];

const DELIVERY_METHOD_OPTIONS: Array<{ value: FinalPayDeliveryMethod; label: string }> = [
  { value: 'paper_check', label: 'Paper check' },
  { value: 'direct_deposit', label: 'Direct deposit' },
  { value: 'hand_delivered_check', label: 'Hand-delivered check' },
];

const RESOLUTION_KIND_OPTIONS: Array<{ value: FinalPayResolutionKind; label: string }> = [
  { value: 'paid_in_full', label: 'Paid in full' },
  { value: 'determined_not_owed', label: 'Determined not owed' },
  { value: 'director_of_labor_ruling', label: 'Director of Labor ruling' },
];

const DELIVERY_METHOD_LABELS: Record<FinalPayDeliveryMethod, string> = {
  paper_check: 'Paper check',
  direct_deposit: 'Direct deposit',
  hand_delivered_check: 'Hand-delivered check',
};

const RESOLUTION_KIND_LABELS: Record<FinalPayResolutionKind, string> = {
  paid_in_full: 'Paid in full',
  determined_not_owed: 'Determined not owed',
  director_of_labor_ruling: 'Director of Labor ruling',
};

const REHEARSAL_STATUS_BADGE: Record<FinalPayRehearsalStatus, { label: string; variant: 'info' | 'success' | 'warning' | 'default' }> = {
  calculated: { label: 'Calculated', variant: 'info' },
  delivered: { label: 'Delivered', variant: 'success' },
  disputed_open: { label: 'Disputed — open', variant: 'warning' },
  resolved: { label: 'Resolved', variant: 'success' },
};

const MISSING_STEP_LABELS: Record<string, string> = {
  worker_notice: 'Worker notice',
  director_of_labor_notice: 'Director of Labor (GDOL) notice',
  conceded_wages_paid: 'Unconditional conceded wages payment',
};

const EVENT_TYPE_LABELS: Record<string, string> = {
  calculated: 'Rehearsal calculated',
  delivery_recorded: 'Delivery recorded',
  dispute_opened: 'Wage dispute opened',
  worker_notice_recorded: 'Worker notice recorded',
  director_notice_recorded: 'Director of Labor notice recorded',
  conceded_payment_recorded: 'Conceded payment recorded',
  resolved: 'Dispute resolved',
};

function guamTodayDate(date = new Date()): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Pacific/Guam',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const map = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  return `${map.year}-${map.month}-${map.day}`;
}

function guamDateTimeLocalValue(date = new Date()): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Pacific/Guam',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(date);
  const map = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  return `${map.year}-${map.month}-${map.day}T${map.hour}:${map.minute}`;
}

function apiErrorCode(error: unknown): string | null {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return null;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : null;
}

/**
 * Any 403 response (authorization revoked, View As, or Clerk act impersonation)
 * or 404 module_switched_off fails closed across every request in this panel.
 * Initial load also fails closed on any 404.
 */
function shouldHidePanelOnError(error: unknown, initialLoad: boolean): boolean {
  if (!(error instanceof ApiError)) return false;
  if (error.status === 403) return true;
  const code = apiErrorCode(error);
  if (code === 'module_switched_off' || code === 'view_as_forbidden') return true;
  if (initialLoad && error.status === 404) return true;
  return false;
}

function errorText(error: unknown, fallback: string): string {
  if (error instanceof ApiError) {
    const details = error.data && typeof error.data === 'object'
      ? (error.data as { details?: { missing?: unknown } }).details
      : undefined;
    if (Array.isArray(details?.missing) && details.missing.length > 0) {
      const missingLabels = details.missing
        .map((item) => (typeof item === 'string' ? MISSING_STEP_LABELS[item] ?? item : ''))
        .filter(Boolean);
      if (missingLabels.length > 0) {
        return `${error.message} Missing: ${missingLabels.join(', ')}.`;
      }
    }
    return error.message || fallback;
  }
  return error instanceof Error && error.message ? error.message : fallback;
}

function formatAccessStatus(value: string): string {
  if (!value || value === 'none') return 'None';
  return value.replaceAll('_', ' ').replace(/^\w/, (char) => char.toUpperCase());
}

function summarizeEventPayload(event: FinalPayRehearsalEvent): string[] {
  const payload = event.payload || {};
  const notes: string[] = [];
  if (typeof payload.pay_period_id === 'number') notes.push(`Pay period #${payload.pay_period_id}`);
  if (typeof payload.earned_gross_cents === 'number') notes.push(`Earned gross ${formatIntegerCents(payload.earned_gross_cents)}`);
  if (typeof payload.total_claimed_cents === 'number') notes.push(`Claimed ${formatIntegerCents(payload.total_claimed_cents)}`);
  if (typeof payload.conceded_amount_cents === 'number') notes.push(`Conceded ${formatIntegerCents(payload.conceded_amount_cents)}`);
  if (typeof payload.amount_cents === 'number') notes.push(`Paid ${formatIntegerCents(payload.amount_cents)}`);
  if (typeof payload.disputed_open_amount_cents === 'number') notes.push(`Open balance ${formatIntegerCents(payload.disputed_open_amount_cents)}`);
  if (typeof payload.method === 'string') {
    notes.push(DELIVERY_METHOD_LABELS[payload.method as FinalPayDeliveryMethod] ?? payload.method);
  }
  if (typeof payload.on_time === 'boolean') notes.push(payload.on_time ? 'On time' : 'Late');
  if (typeof payload.resolution_kind === 'string') {
    notes.push(RESOLUTION_KIND_LABELS[payload.resolution_kind as FinalPayResolutionKind] ?? payload.resolution_kind);
  }
  if (typeof payload.reference === 'string' && payload.reference.trim()) notes.push(`Ref ${payload.reference}`);
  return notes;
}

/**
 * Matches backend Timekeeping::FinalPayRehearsal#require_final_run!:
 * regular-cycle final pay run, calculated/approved/committed, non-correction,
 * non-voided, non-parallel, non-test-workspace.
 */
function isEligibleFinalRun(period: PayPeriod): boolean {
  return period.run_purpose === 'final'
    && (period.cycle === undefined || period.cycle === 'regular')
    && ELIGIBLE_FINAL_RUN_STATUSES.has(period.status)
    && !period.correction_status
    && period.parallel_run !== true
    && !period.test_workspace_role;
}

function upsertRehearsal(list: FinalPayRehearsal[], updated: FinalPayRehearsal): FinalPayRehearsal[] {
  const index = list.findIndex((item) => item.id === updated.id);
  if (index === -1) return [...list, updated];
  const next = [...list];
  next[index] = updated;
  return next;
}

export function EmployeeFinalPayRehearsalPanel({ employee, companyId }: Props): ReactElement | null {
  const { user, isClient, isClerkImpersonating } = useAuth();
  const { activeCompany } = useCompany();
  const hasClientAdminCapability = useSelectedCompanyCapability('manage_client_administration', companyId);

  const eligible = employee.company_id === companyId && canAccessFinalPayRehearsal({
    company: activeCompany,
    userRole: user?.role,
    hasClientAdminCapability,
    isClient,
    isImpersonated: Boolean(supportToken) || Boolean(isClerkImpersonating),
  });

  const isDemoCompany = activeCompany?.demo === true;

  const [gateState, setGateState] = useState<GateState>('checking');
  const [loadError, setLoadError] = useState<string | null>(null);
  const [rehearsals, setRehearsals] = useState<FinalPayRehearsal[]>([]);
  const [selectedRehearsal, setSelectedRehearsal] = useState<FinalPayRehearsal | null>(null);
  const [detailLoading, setDetailLoading] = useState(false);
  const [finalPayPeriods, setFinalPayPeriods] = useState<PayPeriod[]>([]);

  // Separation Preview state
  const [previewDate, setPreviewDate] = useState<string>(() => employee.termination_date ?? guamTodayDate());
  const [previewKind, setPreviewKind] = useState<SeparationKind>('discharge');
  const [preview, setPreview] = useState<SeparationPreview | null>(null);
  const [previewBusy, setPreviewBusy] = useState(false);

  // Create Rehearsal form state
  const [selectedPayPeriodChoice, setSelectedPayPeriodChoice] = useState<string>('');
  const [manualPayPeriodId, setManualPayPeriodId] = useState<string>('');
  const [createKind, setCreateKind] = useState<SeparationKind>('discharge');
  const [noticeGivenAt, setNoticeGivenAt] = useState<string>('');
  const [createBusy, setCreateBusy] = useState(false);

  // Lifecycle action state & form-scoped errors
  const [actionTab, setActionTab] = useState<CalculatedActionTab>('delivery');
  const [actionBusy, setActionBusy] = useState<string | null>(null);
  const [formErrors, setFormErrors] = useState<Partial<Record<RehearsalFormKey, string>>>({});
  const [actionNotice, setActionNotice] = useState<string | null>(null);

  // Delivery form
  const [deliveryMethod, setDeliveryMethod] = useState<FinalPayDeliveryMethod>('paper_check');
  const [deliveredAt, setDeliveredAt] = useState<string>(() => guamDateTimeLocalValue());
  const [deliveryReference, setDeliveryReference] = useState<string>('');
  const [deliveryProofReference, setDeliveryProofReference] = useState<string>('');

  // Open dispute form
  const [claimedDollars, setClaimedDollars] = useState<string>('');
  const [concededDollars, setConcededDollars] = useState<string>('');
  const [disputeUnconditional, setDisputeUnconditional] = useState<boolean>(true);
  const [disputeReleaseRequired, setDisputeReleaseRequired] = useState<boolean>(false);

  // Notice form
  const [noticeRecipient, setNoticeRecipient] = useState<FinalPayNoticeRecipient>('worker');
  const [noticeRecordedAt, setNoticeRecordedAt] = useState<string>(() => guamDateTimeLocalValue());
  const [noticeReference, setNoticeReference] = useState<string>('');

  // Conceded payment form
  const [concededPayDollars, setConcededPayDollars] = useState<string>('');
  const [concededPayMethod, setConcededPayMethod] = useState<FinalPayDeliveryMethod>('paper_check');
  const [concededPayDeliveredAt, setConcededPayDeliveredAt] = useState<string>(() => guamDateTimeLocalValue());
  const [concededPayReference, setConcededPayReference] = useState<string>('');
  const [concededPayProofReference, setConcededPayProofReference] = useState<string>('');
  const [concededPayUnconditional, setConcededPayUnconditional] = useState<boolean>(true);
  const [concededPayReleaseRequired, setConcededPayReleaseRequired] = useState<boolean>(false);

  // Resolution form
  const [resolutionKind, setResolutionKind] = useState<FinalPayResolutionKind>('paid_in_full');
  const [resolutionReference, setResolutionReference] = useState<string>('');
  const [resolutionNote, setResolutionNote] = useState<string>('');

  // Concurrency & scope guards (monotonic tokens + abort controllers + sync locks)
  const scopeSeqRef = useRef(0);
  const detailSeqRef = useRef(0);
  const detailAbortRef = useRef<AbortController | null>(null);
  const previewAbortRef = useRef<AbortController | null>(null);
  const mutationInFlightRef = useRef(false);
  const previewInFlightRef = useRef(false);
  const selectedRehearsalIdRef = useRef<number | null>(null);

  const headingId = useId();
  const disputeUnconditionalId = useId();
  const disputeReleaseId = useId();
  const concededUnconditionalId = useId();
  const concededReleaseId = useId();
  const resolutionNoteId = useId();

  const clearFormError = useCallback((form: RehearsalFormKey): void => {
    setFormErrors((current) => {
      if (!(form in current)) return current;
      const next = { ...current };
      delete next[form];
      return next;
    });
  }, []);

  const setFormError = useCallback((form: RehearsalFormKey, message: string): void => {
    setFormErrors((current) => ({ ...current, [form]: message }));
  }, []);

  const clearRehearsalFormErrors = useCallback((): void => {
    setFormErrors((current) => {
      if (!REHEARSAL_SCOPED_FORM_KEYS.some((key) => key in current)) return current;
      const next = { ...current };
      for (const key of REHEARSAL_SCOPED_FORM_KEYS) delete next[key];
      return next;
    });
  }, []);

  const resetDraftForms = useCallback((rehearsal: FinalPayRehearsal | null): void => {
    const nowLocal = guamDateTimeLocalValue();
    setActionTab('delivery');
    setDeliveryMethod('paper_check');
    setDeliveredAt(nowLocal);
    setDeliveryReference('');
    setDeliveryProofReference('');

    setClaimedDollars('');
    setConcededDollars(rehearsal ? integerCentsToDecimalInput(rehearsal.calculation.earned_gross_cents) : '');
    setDisputeUnconditional(true);
    setDisputeReleaseRequired(false);

    if (rehearsal?.dispute && rehearsal.dispute.worker_notice && !rehearsal.dispute.director_of_labor_notice) {
      setNoticeRecipient('director_of_labor');
    } else {
      setNoticeRecipient('worker');
    }
    setNoticeRecordedAt(nowLocal);
    setNoticeReference('');

    setConcededPayDollars(rehearsal?.dispute ? integerCentsToDecimalInput(rehearsal.dispute.conceded_amount_cents) : '');
    setConcededPayMethod('paper_check');
    setConcededPayDeliveredAt(nowLocal);
    setConcededPayReference('');
    setConcededPayProofReference('');
    setConcededPayUnconditional(true);
    setConcededPayReleaseRequired(false);

    setResolutionKind('paid_in_full');
    setResolutionReference('');
    setResolutionNote('');
  }, []);

  const syncSelectedForms = useCallback((rehearsal: FinalPayRehearsal | null, resetAll: boolean): void => {
    const previousId = selectedRehearsalIdRef.current;
    const nextId = rehearsal?.id ?? null;
    selectedRehearsalIdRef.current = nextId;

    if (resetAll || previousId !== nextId) {
      resetDraftForms(rehearsal);
      clearRehearsalFormErrors();
      return;
    }
    if (!rehearsal) return;
    setConcededDollars(integerCentsToDecimalInput(rehearsal.calculation.earned_gross_cents));
    if (rehearsal.dispute) {
      setConcededPayDollars(integerCentsToDecimalInput(rehearsal.dispute.conceded_amount_cents));
      if (!rehearsal.dispute.worker_notice) {
        setNoticeRecipient('worker');
      } else if (!rehearsal.dispute.director_of_labor_notice) {
        setNoticeRecipient('director_of_labor');
      }
    }
  }, [clearRehearsalFormErrors, resetDraftForms]);

  const cancelInFlightDetail = useCallback((): void => {
    detailSeqRef.current += 1;
    detailAbortRef.current?.abort();
    detailAbortRef.current = null;
    setDetailLoading(false);
  }, []);

  const failClosedAndClear = useCallback((): void => {
    scopeSeqRef.current += 1;
    cancelInFlightDetail();
    previewAbortRef.current?.abort();
    previewAbortRef.current = null;
    mutationInFlightRef.current = false;
    previewInFlightRef.current = false;
    selectedRehearsalIdRef.current = null;

    setGateState('hidden');
    setLoadError(null);
    setRehearsals([]);
    setSelectedRehearsal(null);
    setFinalPayPeriods([]);
    setPreview(null);
    setPreviewBusy(false);
    setCreateBusy(false);
    setActionBusy(null);
    setFormErrors({});
    setActionNotice(null);
    resetDraftForms(null);
  }, [cancelInFlightDetail, resetDraftForms]);

  const loadInitial = useCallback(async (signal?: AbortSignal): Promise<void> => {
    const scopeSeq = scopeSeqRef.current;
    const isCurrentScope = (): boolean => scopeSeq === scopeSeqRef.current && !signal?.aborted;

    setGateState('checking');
    setLoadError(null);

    const [rehearsalsOutcome, periodsOutcome] = await Promise.allSettled([
      finalPayRehearsalsApi.list(employee.id, companyId, signal),
      payPeriodsApi.list(undefined, companyId),
    ]);
    if (!isCurrentScope()) return;

    const rehearsalsDenied = rehearsalsOutcome.status === 'rejected'
      && shouldHidePanelOnError(rehearsalsOutcome.reason, true);
    const periodsDenied = periodsOutcome.status === 'rejected'
      && shouldHidePanelOnError(periodsOutcome.reason, false);
    if (rehearsalsDenied || periodsDenied) {
      failClosedAndClear();
      return;
    }

    if (rehearsalsOutcome.status === 'rejected') {
      setRehearsals([]);
      setSelectedRehearsal(null);
      setFinalPayPeriods([]);
      setFormErrors({});
      setLoadError(errorText(rehearsalsOutcome.reason, 'Could not load final-pay rehearsals for this employee.'));
      setGateState('error');
      return;
    }

    const rows = rehearsalsOutcome.value;
    const eligibleRuns = periodsOutcome.status === 'fulfilled'
      ? (periodsOutcome.value.pay_periods ?? []).filter(isEligibleFinalRun)
      : [];
    const latest = rows[rows.length - 1] ?? null;

    let initialSelected: FinalPayRehearsal | null = null;

    if (latest) {
      try {
        const full = await finalPayRehearsalsApi.get(employee.id, latest.id, companyId, signal);
        if (!isCurrentScope()) return;
        initialSelected = full;
      } catch (detailFailure) {
        if (!isCurrentScope()) return;
        if (shouldHidePanelOnError(detailFailure, true)) {
          failClosedAndClear();
          return;
        }
        setRehearsals([]);
        setSelectedRehearsal(null);
        setFinalPayPeriods([]);
        setFormErrors({});
        setLoadError(errorText(detailFailure, 'Could not load final-pay rehearsal details for this employee.'));
        setGateState('error');
        return;
      }
    }

    if (!isCurrentScope()) return;

    const syncedRows = initialSelected ? upsertRehearsal(rows, initialSelected) : rows;
    setFinalPayPeriods(eligibleRuns);
    setSelectedPayPeriodChoice((current) => {
      if (current && (current === '__manual__' || eligibleRuns.some((run) => String(run.id) === current))) {
        return current;
      }
      return eligibleRuns[0] ? String(eligibleRuns[0].id) : '__manual__';
    });
    setRehearsals(syncedRows);
    setSelectedRehearsal(initialSelected);
    syncSelectedForms(initialSelected, true);
    setFormErrors({});
    setGateState('ready');
  }, [companyId, employee.id, failClosedAndClear, syncSelectedForms]);

  useEffect(() => {
    scopeSeqRef.current += 1;
    cancelInFlightDetail();
    previewAbortRef.current?.abort();
    previewAbortRef.current = null;
    mutationInFlightRef.current = false;
    previewInFlightRef.current = false;
    selectedRehearsalIdRef.current = null;

    if (!eligible) {
      setGateState('hidden');
      setLoadError(null);
      setRehearsals([]);
      setSelectedRehearsal(null);
      setFinalPayPeriods([]);
      setPreview(null);
      setFormErrors({});
      setActionNotice(null);
      return;
    }

    const controller = new AbortController();
    setLoadError(null);
    setRehearsals([]);
    setSelectedRehearsal(null);
    setFinalPayPeriods([]);
    setPreview(null);
    setPreviewBusy(false);
    setCreateBusy(false);
    setActionBusy(null);
    setFormErrors({});
    setActionNotice(null);
    setManualPayPeriodId('');
    setNoticeGivenAt('');
    setPreviewDate(employee.termination_date ?? guamTodayDate());
    resetDraftForms(null);
    void loadInitial(controller.signal);

    return () => {
      scopeSeqRef.current += 1;
      controller.abort();
      detailAbortRef.current?.abort();
      detailAbortRef.current = null;
      previewAbortRef.current?.abort();
      previewAbortRef.current = null;
    };
  }, [eligible, employee.id, companyId, employee.termination_date, cancelInFlightDetail, loadInitial, resetDraftForms]);

  const openBalancePreviewCents = useMemo(() => {
    const claimed = dollarsToCents(claimedDollars);
    const conceded = dollarsToCents(concededDollars);
    if (claimed === null || conceded === null) return null;
    return claimed - conceded;
  }, [claimedDollars, concededDollars]);

  if (!eligible || gateState === 'checking' || gateState === 'hidden') return null;

  if (gateState === 'error') {
    return (
      <Card className="border-amber-200/80" aria-labelledby={headingId}>
        <CardHeader className="gap-4 border-b border-neutral-100 pb-4">
          <div className="flex flex-wrap items-start justify-between gap-4">
            <div>
              <CardTitle id={headingId} className="flex flex-wrap items-center gap-2 text-lg">
                <Scale className="h-5 w-5 text-amber-700" aria-hidden="true" />
                Separation preview &amp; final-pay rehearsal
              </CardTitle>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <Badge variant="warning">Rehearsal only</Badge>
              {isDemoCompany && <Badge variant="info">Demo company</Badge>}
            </div>
          </div>
        </CardHeader>
        <CardContent className="pt-6">
          <Alert tone="error" className="flex flex-wrap items-center justify-between gap-4">
            <span>{loadError || 'Could not load final-pay rehearsals for this employee.'}</span>
            <Button type="button" variant="outline" size="sm" onClick={() => void loadInitial()}>
              Try again
            </Button>
          </Alert>
        </CardContent>
      </Card>
    );
  }

  const controlsBusy = detailLoading || createBusy || actionBusy !== null;

  const handleFormError = (form: RehearsalFormKey, failure: unknown, fallback: string): void => {
    if (shouldHidePanelOnError(failure, false)) {
      failClosedAndClear();
      return;
    }
    setFormError(form, errorText(failure, fallback));
  };

  const applyUpdatedRehearsal = (form: RehearsalFormKey, updated: FinalPayRehearsal, noticeMessage: string): void => {
    setRehearsals((current) => upsertRehearsal(current, updated));
    setSelectedRehearsal(updated);
    syncSelectedForms(updated, false);
    clearFormError(form);
    setActionNotice(noticeMessage);
  };

  const handleSelectRehearsal = async (rehearsalId: number): Promise<void> => {
    if (mutationInFlightRef.current) return;
    const scopeSeq = scopeSeqRef.current;
    const detailSeq = ++detailSeqRef.current;
    detailAbortRef.current?.abort();
    const controller = new AbortController();
    detailAbortRef.current = controller;

    setDetailLoading(true);
    clearFormError('select');
    setActionNotice(null);
    try {
      const full = await finalPayRehearsalsApi.get(employee.id, rehearsalId, companyId, controller.signal);
      if (scopeSeq !== scopeSeqRef.current || detailSeq !== detailSeqRef.current || controller.signal.aborted) return;
      setRehearsals((current) => upsertRehearsal(current, full));
      setSelectedRehearsal(full);
      syncSelectedForms(full, true);
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current || detailSeq !== detailSeqRef.current || controller.signal.aborted) return;
      handleFormError('select', failure, 'Could not load the selected rehearsal.');
    } finally {
      if (scopeSeq === scopeSeqRef.current && detailSeq === detailSeqRef.current) {
        if (detailAbortRef.current === controller) detailAbortRef.current = null;
        setDetailLoading(false);
      }
    }
  };

  const handlePreviewSubmit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (previewInFlightRef.current) return;
    clearFormError('preview');
    if (!previewDate.trim()) {
      setFormError('preview', 'Choose an effective separation date first.');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    previewAbortRef.current?.abort();
    const controller = new AbortController();
    previewAbortRef.current = controller;
    previewInFlightRef.current = true;
    setPreviewBusy(true);
    try {
      const result = await finalPayRehearsalsApi.previewSeparation(
        employee.id,
        { effective_date: previewDate.trim(), separation_kind: previewKind },
        companyId,
        controller.signal,
      );
      if (scopeSeq !== scopeSeqRef.current || controller.signal.aborted) return;
      setPreview(result);
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current || controller.signal.aborted) return;
      handleFormError('preview', failure, 'Could not run the separation preview.');
    } finally {
      if (previewAbortRef.current === controller) previewAbortRef.current = null;
      previewInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setPreviewBusy(false);
    }
  };

  const handleCreateRehearsal = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (mutationInFlightRef.current || detailLoading) return;
    clearFormError('create');
    setActionNotice(null);
    const rawId = finalPayPeriods.length > 0 && selectedPayPeriodChoice !== '__manual__'
      ? selectedPayPeriodChoice
      : manualPayPeriodId;
    const payPeriodId = parsePositiveSafeIntegerId(rawId);
    if (payPeriodId === null) {
      setFormError('create', 'Select a calculated final pay period or enter a positive whole-number pay period ID.');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    cancelInFlightDetail();
    mutationInFlightRef.current = true;
    setCreateBusy(true);
    try {
      const response = await finalPayRehearsalsApi.create(
        employee.id,
        {
          pay_period_id: payPeriodId,
          separation_kind: createKind,
          notice_given_at: createKind === 'resignation' && noticeGivenAt.trim()
            ? guamDateTimeWithOffset(noticeGivenAt)
            : undefined,
        },
        companyId,
      );
      if (scopeSeq !== scopeSeqRef.current) return;
      applyUpdatedRehearsal(
        'create',
        response.final_pay_rehearsal,
        response.replayed
          ? 'Existing final-pay rehearsal loaded for this final payroll.'
          : 'Final-pay rehearsal created (rehearsal only — no money moved).',
      );
      setManualPayPeriodId('');
      setNoticeGivenAt('');
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current) return;
      handleFormError('create', failure, 'Could not create the final-pay rehearsal.');
    } finally {
      mutationInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setCreateBusy(false);
    }
  };

  const handleRecordDelivery = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!selectedRehearsal || mutationInFlightRef.current || detailLoading) return;
    clearFormError('delivery');
    setActionNotice(null);
    if (!deliveredAt.trim()) {
      setFormError('delivery', 'Enter the delivery date and time.');
      return;
    }
    if (deliveryReference.trim().length < 3) {
      setFormError('delivery', 'Enter a delivery reference (at least 3 characters).');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    cancelInFlightDetail();
    mutationInFlightRef.current = true;
    setActionBusy('delivery');
    try {
      const updated = await finalPayRehearsalsApi.recordDelivery(
        employee.id,
        selectedRehearsal.id,
        {
          method: deliveryMethod,
          delivered_at: guamDateTimeWithOffset(deliveredAt),
          reference: deliveryReference.trim(),
          proof_reference: deliveryProofReference.trim() || undefined,
        },
        companyId,
      );
      if (scopeSeq !== scopeSeqRef.current) return;
      applyUpdatedRehearsal(
        'delivery',
        updated,
        updated.delivery?.on_time
          ? 'Delivery recorded on time (rehearsal evidence only).'
          : 'Delivery recorded past the statutory deadline (rehearsal evidence only).',
      );
      setDeliveryReference('');
      setDeliveryProofReference('');
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current) return;
      handleFormError('delivery', failure, 'Could not record delivery evidence.');
    } finally {
      mutationInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setActionBusy(null);
    }
  };

  const handleOpenDispute = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!selectedRehearsal || mutationInFlightRef.current || detailLoading) return;
    clearFormError('dispute');
    setActionNotice(null);
    const totalClaimedCents = dollarsToCents(claimedDollars);
    const concededAmountCents = dollarsToCents(concededDollars);
    if (totalClaimedCents === null) {
      setFormError('dispute', 'Enter a valid dollar amount for total claimed wages (for example, 1000.00).');
      return;
    }
    if (concededAmountCents === null) {
      setFormError('dispute', 'Enter a valid dollar amount for conceded wages (for example, 800.00).');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    cancelInFlightDetail();
    mutationInFlightRef.current = true;
    setActionBusy('dispute');
    try {
      const updated = await finalPayRehearsalsApi.openDispute(
        employee.id,
        selectedRehearsal.id,
        {
          total_claimed_cents: totalClaimedCents,
          conceded_amount_cents: concededAmountCents,
          unconditional: disputeUnconditional === true,
          release_required: disputeReleaseRequired === true,
        },
        companyId,
      );
      if (scopeSeq !== scopeSeqRef.current) return;
      applyUpdatedRehearsal('dispute', updated, 'Wage dispute opened on this rehearsal.');
      setClaimedDollars('');
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current) return;
      handleFormError('dispute', failure, 'Could not open the wage dispute.');
    } finally {
      mutationInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setActionBusy(null);
    }
  };

  const handleRecordNotice = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!selectedRehearsal || mutationInFlightRef.current || detailLoading) return;
    clearFormError('notice');
    setActionNotice(null);
    if (!noticeRecordedAt.trim()) {
      setFormError('notice', 'Enter the notice date and time.');
      return;
    }
    if (noticeReference.trim().length < 3) {
      setFormError('notice', 'Enter a notice reference (at least 3 characters).');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    cancelInFlightDetail();
    mutationInFlightRef.current = true;
    setActionBusy('notice');
    try {
      const updated = await finalPayRehearsalsApi.recordNotice(
        employee.id,
        selectedRehearsal.id,
        {
          recipient: noticeRecipient,
          recorded_at: guamDateTimeWithOffset(noticeRecordedAt),
          reference: noticeReference.trim(),
        },
        companyId,
      );
      if (scopeSeq !== scopeSeqRef.current) return;
      const label = noticeRecipient === 'worker' ? 'Worker notice' : 'Director of Labor (GDOL) notice';
      applyUpdatedRehearsal('notice', updated, `${label} recorded.`);
      setNoticeReference('');
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current) return;
      handleFormError('notice', failure, 'Could not record the dispute notice.');
    } finally {
      mutationInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setActionBusy(null);
    }
  };

  const handleRecordConcededPayment = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!selectedRehearsal || mutationInFlightRef.current || detailLoading) return;
    clearFormError('conceded_payment');
    setActionNotice(null);
    const amountCents = dollarsToCents(concededPayDollars);
    if (amountCents === null) {
      setFormError('conceded_payment', 'Enter a valid dollar amount for the conceded payment.');
      return;
    }
    if (!concededPayDeliveredAt.trim()) {
      setFormError('conceded_payment', 'Enter the conceded payment delivery date and time.');
      return;
    }
    if (concededPayReference.trim().length < 3) {
      setFormError('conceded_payment', 'Enter a payment reference (at least 3 characters).');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    cancelInFlightDetail();
    mutationInFlightRef.current = true;
    setActionBusy('conceded_payment');
    try {
      const updated = await finalPayRehearsalsApi.recordConcededPayment(
        employee.id,
        selectedRehearsal.id,
        {
          amount_cents: amountCents,
          method: concededPayMethod,
          delivered_at: guamDateTimeWithOffset(concededPayDeliveredAt),
          reference: concededPayReference.trim(),
          proof_reference: concededPayProofReference.trim() || undefined,
          unconditional: concededPayUnconditional === true,
          release_required: concededPayReleaseRequired === true,
        },
        companyId,
      );
      if (scopeSeq !== scopeSeqRef.current) return;
      applyUpdatedRehearsal(
        'conceded_payment',
        updated,
        updated.dispute?.conceded_payment?.on_time
          ? 'Unconditional conceded payment recorded on time. Disputed balance remains open until resolved.'
          : 'Unconditional conceded payment recorded past the statutory deadline. Disputed balance remains open until resolved.',
      );
      setConcededPayReference('');
      setConcededPayProofReference('');
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current) return;
      handleFormError('conceded_payment', failure, 'Could not record the conceded payment.');
    } finally {
      mutationInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setActionBusy(null);
    }
  };

  const handleResolveDispute = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!selectedRehearsal || mutationInFlightRef.current || detailLoading) return;
    clearFormError('resolution');
    setActionNotice(null);
    if (resolutionReference.trim().length < 3) {
      setFormError('resolution', 'Enter a resolution reference (at least 3 characters).');
      return;
    }
    if (resolutionNote.trim().length < 10) {
      setFormError('resolution', 'Enter a resolution note explaining the outcome (at least 10 characters).');
      return;
    }

    const scopeSeq = scopeSeqRef.current;
    cancelInFlightDetail();
    mutationInFlightRef.current = true;
    setActionBusy('resolution');
    try {
      const updated = await finalPayRehearsalsApi.resolveDispute(
        employee.id,
        selectedRehearsal.id,
        {
          resolution_kind: resolutionKind,
          reference: resolutionReference.trim(),
          note: resolutionNote.trim(),
        },
        companyId,
      );
      if (scopeSeq !== scopeSeqRef.current) return;
      applyUpdatedRehearsal('resolution', updated, 'Wage dispute resolved and recorded in the rehearsal history.');
      setResolutionReference('');
      setResolutionNote('');
    } catch (failure) {
      if (scopeSeq !== scopeSeqRef.current) return;
      handleFormError('resolution', failure, 'Could not record the dispute resolution.');
    } finally {
      mutationInFlightRef.current = false;
      if (scopeSeq === scopeSeqRef.current) setActionBusy(null);
    }
  };

  const dispute = selectedRehearsal?.dispute;
  const missingSteps = dispute?.compliance.missing ?? [];
  const concededPaidLate = Boolean(dispute && dispute.conceded_amount_cents > 0 && dispute.compliance.conceded_paid_on_time === false);
  const complianceBadge = dispute?.compliance.complete
    ? { variant: 'success' as const, label: 'Compliance complete' }
    : missingSteps.length > 0
      ? { variant: 'warning' as const, label: `${missingSteps.length} step(s) remaining` }
      : concededPaidLate
        ? { variant: 'danger' as const, label: 'Missed statutory deadline (conceded payment late)' }
        : { variant: 'warning' as const, label: 'Compliance incomplete' };

  const needsAnyNotice = Boolean(dispute && dispute.open_amount_status === 'open' && (!dispute.worker_notice || !dispute.director_of_labor_notice));
  const needsConcededPayment = Boolean(
    dispute && dispute.open_amount_status === 'open' && dispute.conceded_amount_cents > 0 && !dispute.conceded_payment,
  );
  const canRecordDeliveryOrDispute = Boolean(
    selectedRehearsal && selectedRehearsal.status === 'calculated' && !selectedRehearsal.delivery && !selectedRehearsal.dispute,
  );

  return (
    <Card className="border-amber-200/80" aria-labelledby={headingId}>
      <CardHeader className="gap-4 border-b border-neutral-100 pb-4">
        <div className="flex flex-wrap items-start justify-between gap-4">
          <div>
            <CardTitle id={headingId} className="flex flex-wrap items-center gap-2 text-lg">
              <Scale className="h-5 w-5 text-amber-700" aria-hidden="true" />
              Separation preview &amp; final-pay rehearsal
            </CardTitle>
            <CardDescription className="mt-2">
              Check what a separation touches before recording it, and rehearse Guam final-pay deadlines, delivery evidence, and wage-dispute steps.
            </CardDescription>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant="warning">Rehearsal only</Badge>
            {isDemoCompany && <Badge variant="info">Demo company</Badge>}
          </div>
        </div>
        <Alert tone="warning" role="note" className="mt-4 border-amber-300 bg-amber-50/90 text-amber-950">
          <div className="flex items-start gap-2">
            <ShieldAlert className="h-5 w-5 flex-none text-amber-700" aria-hidden="true" />
            <div>
              <p className="font-semibold text-amber-950">Rehearsal only — does not move money</p>
              <p className="mt-2 text-sm text-amber-900">
                Records separation checks and final-pay rehearsal evidence{isDemoCompany ? ' in this demo workspace only' : ' for this client'}. It never changes payroll, disburses wages, issues paychecks, or submits filings.
              </p>
            </div>
          </div>
        </Alert>
      </CardHeader>

      <CardContent className="space-y-8 pt-6">
        {/* 1. Separation Preview */}
        <section aria-label="Separation preview" className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div>
              <h3 className="text-base font-semibold text-neutral-950">1. Separation preview (read-only)</h3>
              <p className="text-sm text-neutral-600">
                Inspect earned hours, open shifts or breaks, pending shift reviews, access that ends, and the statutory final-pay deadline before recording a separation.
              </p>
            </div>
          </div>

          <form onSubmit={(event) => void handlePreviewSubmit(event)} className="grid grid-cols-1 gap-4 rounded-xl border border-neutral-200 bg-neutral-50/70 p-4 sm:grid-cols-3 sm:items-end">
            <Input
              label="Effective separation date"
              type="date"
              value={previewDate}
              onChange={(event) => {
                setPreviewDate(event.target.value);
                clearFormError('preview');
              }}
              disabled={previewBusy}
              required
            />
            <Select
              label="Preview separation kind"
              value={previewKind}
              onChange={(event) => {
                setPreviewKind(event.target.value as SeparationKind);
                clearFormError('preview');
              }}
              options={SEPARATION_KIND_OPTIONS}
              disabled={previewBusy}
            />
            <div>
              <Button type="submit" disabled={previewBusy} className="w-full sm:w-auto">
                <CalendarClock className="mr-2 h-4 w-4" aria-hidden="true" />
                {previewBusy ? 'Running preview…' : 'Run separation preview'}
              </Button>
            </div>
          </form>

          {formErrors.preview && <Alert tone="error">{formErrors.preview}</Alert>}

          {preview && (
            <div className="space-y-4 rounded-xl border border-neutral-200 bg-white p-4" data-testid="separation-preview-result">
              <div className="flex flex-wrap items-center justify-between gap-2 border-b border-neutral-100 pb-4">
                <div>
                  <p className="text-sm font-semibold text-neutral-950">
                    {preview.employee.name} · {preview.separation_kind === 'discharge' ? 'Discharge' : 'Resignation'} effective {formatDate(preview.effective_date)}
                  </p>
                  <p className="text-xs text-neutral-500">
                    Current worker status: {preview.employee.status}
                    {preview.employee.termination_date ? ` · Recorded termination date: ${formatDate(preview.employee.termination_date)}` : ''}
                  </p>
                </div>
                <div className="flex flex-wrap items-center gap-2">
                  <Badge variant={preview.can_record_separation ? 'success' : 'default'}>
                    {preview.can_record_separation ? 'Active — ready to separate' : `Status: ${preview.employee.status}`}
                  </Badge>
                  <Badge variant="warning">Hours only · rehearsal</Badge>
                </div>
              </div>

              <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
                {/* Earned time */}
                <div className="rounded-xl border border-neutral-200 p-4">
                  <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Earned time</p>
                  <dl className="mt-2 space-y-2 text-sm">
                    <div className="flex justify-between gap-2">
                      <dt className="text-neutral-600">On or before {formatDate(preview.earned_time.through)}</dt>
                      <dd className="font-semibold text-neutral-950">
                        {preview.earned_time.hours} hrs ({preview.earned_time.day_count} {preview.earned_time.day_count === 1 ? 'day' : 'days'})
                      </dd>
                    </div>
                    <div className="flex justify-between gap-2">
                      <dt className="text-neutral-600">Unpaid earned days</dt>
                      <dd className="font-semibold text-neutral-950">{preview.earned_time.unpaid_day_count}</dd>
                    </div>
                    <div className="flex justify-between gap-2">
                      <dt className="text-neutral-600">Days after effective date</dt>
                      <dd className={preview.earned_time.after_separation_day_count > 0 ? 'font-semibold text-warning-800' : 'font-semibold text-neutral-950'}>
                        {preview.earned_time.after_separation_day_count}
                      </dd>
                    </div>
                  </dl>
                  {preview.earned_time.after_separation_dates.length > 0 && (
                    <p className="mt-2 rounded-lg bg-warning-50 px-2 py-2 text-xs text-warning-900">
                      Post-separation work dates: {preview.earned_time.after_separation_dates.map((date) => formatDate(date)).join(', ')}
                    </p>
                  )}
                  <p className="mt-2 text-xs text-neutral-600">{preview.earned_time.note}</p>
                </div>

                {/* Statutory final-pay deadline */}
                <div className="rounded-xl border border-neutral-200 p-4">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Statutory final-pay deadline</p>
                    <Badge variant="info">{preview.final_pay_deadline.citation}</Badge>
                  </div>
                  <p className="mt-2 text-base font-bold text-neutral-950">
                    {preview.final_pay_deadline.deadline_on
                      ? formatDate(preview.final_pay_deadline.deadline_on)
                      : 'No regular payday scheduled yet'}
                  </p>
                  {preview.final_pay_deadline.deadline_at && (
                    <p className="text-xs text-neutral-600">
                      Due by {formatGuamDateTime(preview.final_pay_deadline.deadline_at)}
                    </p>
                  )}
                  <p className="mt-2 text-xs text-neutral-700">{preview.final_pay_deadline.summary}</p>
                  <p className="mt-2 text-xs text-neutral-500">
                    Ruleset: {preview.final_pay_deadline.ruleset_version} · Rule: {preview.final_pay_deadline.rule_key}
                  </p>
                </div>

                {/* Open work & pending reviews */}
                <div className="rounded-xl border border-neutral-200 p-4">
                  <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Open work &amp; shift reviews</p>
                  <div className="mt-2 space-y-2 text-sm">
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-neutral-600">Open shifts / breaks</span>
                      <Badge variant={preview.open_work.open_shift_count > 0 || preview.open_work.open_break_count > 0 ? 'warning' : 'success'}>
                        {preview.open_work.open_shift_count} open {preview.open_work.open_shift_count === 1 ? 'shift' : 'shifts'} · {preview.open_work.open_break_count} open {preview.open_work.open_break_count === 1 ? 'break' : 'breaks'}
                      </Badge>
                    </div>
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-neutral-600">Shifts waiting for review</span>
                      <Badge variant={preview.pending_reviews.shift_count > 0 ? 'warning' : 'success'}>
                        {preview.pending_reviews.shift_count} waiting
                      </Badge>
                    </div>
                    {preview.pending_reviews.work_dates.length > 0 && (
                      <p className="rounded-lg bg-warning-50 px-2 py-2 text-xs text-warning-900">
                        Review dates: {preview.pending_reviews.work_dates.map((date) => formatDate(date)).join(', ')}
                      </p>
                    )}
                  </div>
                </div>

                {/* Access revocation */}
                <div className="rounded-xl border border-neutral-200 p-4">
                  <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Access that ends on separation</p>
                  <dl className="mt-2 space-y-2 text-sm">
                    <div className="flex justify-between gap-2">
                      <dt className="text-neutral-600">Kiosk credential</dt>
                      <dd className="font-semibold text-neutral-950">{formatAccessStatus(preview.access_revocation.kiosk_credential)}</dd>
                    </div>
                    <div className="flex justify-between gap-2">
                      <dt className="text-neutral-600">Employee App</dt>
                      <dd className="font-semibold text-neutral-950">{formatAccessStatus(preview.access_revocation.employee_app)}</dd>
                    </div>
                  </dl>
                  <p className="mt-2 text-xs text-neutral-600">{preview.access_revocation.note}</p>
                </div>
              </div>

              <p className="rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-2 text-xs text-neutral-700">
                <span className="font-semibold">{preview.dispute_rule.citation}:</span> {preview.dispute_rule.summary}
              </p>
            </div>
          )}
        </section>

        {/* 2. Final-Pay Rehearsals */}
        <section aria-label="Final-pay rehearsals" className="space-y-4 border-t border-neutral-200 pt-6">
          <div>
            <h3 className="text-base font-semibold text-neutral-950">2. Final-pay rehearsals</h3>
            <p className="text-sm text-neutral-600">
              Create a rehearsal against a calculated final payroll for a separated worker, then record delivery evidence or walk through a wage dispute.
            </p>
          </div>

          {actionNotice && <Alert tone="success">{actionNotice}</Alert>}

          {/* Create rehearsal form */}
          <form onSubmit={(event) => void handleCreateRehearsal(event)} className="space-y-4 rounded-xl border border-neutral-200 bg-neutral-50/70 p-4">
            <p className="text-sm font-semibold text-neutral-900">Create rehearsal from a calculated final payroll</p>
            {formErrors.create && <Alert tone="error">{formErrors.create}</Alert>}
            <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
              {finalPayPeriods.length > 0 ? (
                <Select
                  label="Final pay period"
                  value={selectedPayPeriodChoice}
                  onChange={(event) => {
                    setSelectedPayPeriodChoice(event.target.value);
                    clearFormError('create');
                  }}
                  disabled={controlsBusy}
                >
                  {finalPayPeriods.map((period) => (
                    <option key={period.id} value={String(period.id)}>
                      #{period.id} · {formatDate(period.start_date)} – {formatDate(period.end_date)} (Pay {formatDate(period.pay_date)} · {period.status})
                    </option>
                  ))}
                  <option value="__manual__">Enter pay period ID manually…</option>
                </Select>
              ) : (
                <Input
                  label="Final pay period ID"
                  type="text"
                  inputMode="numeric"
                  value={manualPayPeriodId}
                  onChange={(event) => {
                    setManualPayPeriodId(event.target.value);
                    clearFormError('create');
                  }}
                  placeholder="e.g. 42"
                  helperText="Use a calculated, approved, or committed final payroll."
                  disabled={controlsBusy}
                />
              )}

              {finalPayPeriods.length > 0 && selectedPayPeriodChoice === '__manual__' && (
                <Input
                  label="Manual final pay period ID"
                  type="text"
                  inputMode="numeric"
                  value={manualPayPeriodId}
                  onChange={(event) => {
                    setManualPayPeriodId(event.target.value);
                    clearFormError('create');
                  }}
                  placeholder="e.g. 42"
                  disabled={controlsBusy}
                />
              )}

              <Select
                label="Rehearsal separation kind"
                value={createKind}
                onChange={(event) => {
                  setCreateKind(event.target.value as SeparationKind);
                  clearFormError('create');
                }}
                options={SEPARATION_KIND_OPTIONS}
                disabled={controlsBusy}
              />

              {createKind === 'resignation' && (
                <Input
                  label="Notice given at (Guam time, optional)"
                  type="datetime-local"
                  value={noticeGivenAt}
                  onChange={(event) => {
                    setNoticeGivenAt(event.target.value);
                    clearFormError('create');
                  }}
                  helperText="Evidence only; resignation wages are due by next regular payday."
                  disabled={controlsBusy}
                />
              )}
            </div>
            <div>
              <Button type="submit" disabled={controlsBusy}>
                <ClipboardCheck className="mr-2 h-4 w-4" aria-hidden="true" />
                {createBusy ? 'Creating rehearsal…' : 'Create final-pay rehearsal'}
              </Button>
            </div>
          </form>

          {/* Rehearsal list */}
          {formErrors.select && <Alert tone="error">{formErrors.select}</Alert>}

          {rehearsals.length === 0 ? (
            <p className="rounded-xl border border-dashed border-neutral-300 p-4 text-sm text-neutral-600">
              No final-pay rehearsals recorded for this worker yet. Record the worker&apos;s separation, calculate their final payroll, and create a rehearsal above.
            </p>
          ) : (
            <div className="space-y-4" aria-label="Recorded final-pay rehearsals">
              <p className="text-sm font-semibold text-neutral-900">Recorded rehearsals ({rehearsals.length})</p>
              <div className="grid grid-cols-1 gap-4">
                {rehearsals.map((rehearsal) => {
                  const statusBadge = REHEARSAL_STATUS_BADGE[rehearsal.status];
                  const isSelected = selectedRehearsal?.id === rehearsal.id;
                  return (
                    <div
                      key={rehearsal.id}
                      className={`flex flex-wrap items-center justify-between gap-4 rounded-xl border p-4 transition ${
                        isSelected ? 'border-primary-400 bg-primary-50/40' : 'border-neutral-200 bg-white'
                      }`}
                    >
                      <div className="space-y-2">
                        <div className="flex flex-wrap items-center gap-2">
                          <span className="text-sm font-semibold text-neutral-950">
                            Rehearsal #{rehearsal.id} · Pay period #{rehearsal.pay_period_id}
                          </span>
                          <Badge variant={statusBadge.variant}>{statusBadge.label}</Badge>
                          {rehearsal.delivery && (
                            <Badge variant={rehearsal.delivery.on_time ? 'success' : 'danger'}>
                              {rehearsal.delivery.on_time ? 'Delivered on time' : 'Delivered late'}
                            </Badge>
                          )}
                          {rehearsal.dispute && (
                            <Badge variant={rehearsal.dispute.open_amount_status === 'resolved' ? 'success' : 'warning'}>
                              {rehearsal.dispute.open_amount_status === 'resolved'
                                ? 'Dispute resolved'
                                : `Open dispute: ${formatIntegerCents(rehearsal.dispute.disputed_open_amount_cents)}`}
                            </Badge>
                          )}
                        </div>
                        <p className="text-xs text-neutral-600">
                          {rehearsal.separation_kind === 'discharge' ? 'Discharge' : 'Resignation'} on {formatDate(rehearsal.separated_on)}
                          {' · '}Earned gross {formatIntegerCents(rehearsal.calculation.earned_gross_cents)}
                          {' · '}Deadline {formatDate(rehearsal.deadline.deadline_on)} ({rehearsal.deadline.citation})
                        </p>
                      </div>
                      <Button
                        type="button"
                        variant={isSelected ? 'secondary' : 'outline'}
                        size="sm"
                        aria-label={`${isSelected ? 'Inspecting' : 'Inspect'} rehearsal #${rehearsal.id}`}
                        onClick={() => void handleSelectRehearsal(rehearsal.id)}
                        disabled={controlsBusy}
                      >
                        {isSelected ? 'Inspecting' : 'Inspect rehearsal'}
                      </Button>
                    </div>
                  );
                })}
              </div>
            </div>
          )}

          {/* Selected Rehearsal Detail & Lifecycle Actions */}
          {selectedRehearsal && (
            <div className="space-y-6 rounded-xl border border-neutral-200 bg-white p-6" data-testid="selected-rehearsal-detail">
              <div className="flex flex-wrap items-start justify-between gap-4 border-b border-neutral-100 pb-4">
                <div>
                  <div className="flex flex-wrap items-center gap-2">
                    <h4 className="text-base font-semibold text-neutral-950">
                      Rehearsal #{selectedRehearsal.id} (Pay period #{selectedRehearsal.pay_period_id})
                    </h4>
                    <Badge variant={REHEARSAL_STATUS_BADGE[selectedRehearsal.status].variant}>
                      {REHEARSAL_STATUS_BADGE[selectedRehearsal.status].label}
                    </Badge>
                    {selectedRehearsal.rehearsal_only && !selectedRehearsal.disburses_money && (
                      <Badge variant="warning">Rehearsal only · Does not move money</Badge>
                    )}
                  </div>
                  <p className="mt-2 text-xs text-neutral-600">
                    Separated {formatDate(selectedRehearsal.separated_on)} ({selectedRehearsal.separation_kind})
                    {selectedRehearsal.last_worked_on ? ` · Last worked ${formatDate(selectedRehearsal.last_worked_on)}` : ''}
                    {selectedRehearsal.notice_given_at ? ` · Notice given ${formatGuamDateTime(selectedRehearsal.notice_given_at)}` : ''}
                  </p>
                </div>
                <div className="text-right">
                  <p className="text-xs font-medium text-neutral-500">Earned gross</p>
                  <p className="text-lg font-bold text-neutral-950">{formatIntegerCents(selectedRehearsal.calculation.earned_gross_cents)}</p>
                </div>
              </div>

              {/* Deadline & calculation summary */}
              <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                <div className="rounded-xl border border-neutral-200 bg-neutral-50/60 p-4 text-sm">
                  <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Statutory deadline</p>
                  <p className="mt-2 font-semibold text-neutral-950">
                    {formatDate(selectedRehearsal.deadline.deadline_on)} · {selectedRehearsal.deadline.citation}
                  </p>
                  <p className="text-xs text-neutral-600">
                    Due by {formatGuamDateTime(selectedRehearsal.deadline.deadline_at)} ({selectedRehearsal.deadline.ruleset_version})
                  </p>
                </div>
                <div className="rounded-xl border border-neutral-200 bg-neutral-50/60 p-4 text-sm">
                  <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Calculation evidence</p>
                  <p className="mt-2 text-neutral-900">
                    {selectedRehearsal.calculation.evidence.days
                      ? `${selectedRehearsal.calculation.evidence.days.length} pre-separation day(s) included`
                      : 'Pre-separation earned time snapshot'}
                    {selectedRehearsal.calculation.evidence.item
                      ? ` · Reg ${selectedRehearsal.calculation.evidence.item.regular_hours}h / OT ${selectedRehearsal.calculation.evidence.item.overtime_hours}h`
                      : ''}
                  </p>
                  {selectedRehearsal.calculation.evidence.refused_post_separation_dates &&
                    selectedRehearsal.calculation.evidence.refused_post_separation_dates.length > 0 && (
                      <p className="mt-2 text-xs text-warning-800">
                        Excluded post-separation dates: {selectedRehearsal.calculation.evidence.refused_post_separation_dates.join(', ')}
                      </p>
                    )}
                </div>
              </div>

              {/* Calculated -> Choose Delivery OR Open Dispute */}
              {canRecordDeliveryOrDispute && (
                <div className="space-y-4 rounded-xl border border-neutral-200 p-4">
                  <div className="flex flex-wrap items-center gap-2" role="group" aria-label="Rehearsal next step">
                    <Button
                      type="button"
                      aria-pressed={actionTab === 'delivery'}
                      variant={actionTab === 'delivery' ? 'primary' : 'outline'}
                      size="sm"
                      disabled={controlsBusy}
                      onClick={() => setActionTab('delivery')}
                    >
                      Delivery evidence
                    </Button>
                    <Button
                      type="button"
                      aria-pressed={actionTab === 'dispute'}
                      variant={actionTab === 'dispute' ? 'primary' : 'outline'}
                      size="sm"
                      disabled={controlsBusy}
                      onClick={() => setActionTab('dispute')}
                    >
                      Wage dispute
                    </Button>
                  </div>

                  {actionTab === 'delivery' ? (
                    <form onSubmit={(event) => void handleRecordDelivery(event)} className="space-y-4">
                      {formErrors.delivery && <Alert tone="error">{formErrors.delivery}</Alert>}
                      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                        <Select
                          label="Delivery method"
                          value={deliveryMethod}
                          onChange={(event) => {
                            setDeliveryMethod(event.target.value as FinalPayDeliveryMethod);
                            clearFormError('delivery');
                          }}
                          options={DELIVERY_METHOD_OPTIONS}
                          disabled={controlsBusy}
                        />
                        <Input
                          label="Delivered at (Guam time)"
                          type="datetime-local"
                          value={deliveredAt}
                          onChange={(event) => {
                            setDeliveredAt(event.target.value);
                            clearFormError('delivery');
                          }}
                          disabled={controlsBusy}
                          required
                        />
                        <Input
                          label="Delivery reference"
                          value={deliveryReference}
                          onChange={(event) => {
                            setDeliveryReference(event.target.value);
                            clearFormError('delivery');
                          }}
                          placeholder="e.g. CHK-1042"
                          disabled={controlsBusy}
                          required
                        />
                        <Input
                          label="Proof reference (optional)"
                          value={deliveryProofReference}
                          onChange={(event) => {
                            setDeliveryProofReference(event.target.value);
                            clearFormError('delivery');
                          }}
                          placeholder="e.g. Signed receipt #14"
                          disabled={controlsBusy}
                        />
                      </div>
                      <Button type="submit" disabled={controlsBusy}>
                        {actionBusy === 'delivery' ? 'Recording delivery…' : 'Record delivery'}
                      </Button>
                    </form>
                  ) : (
                    <form onSubmit={(event) => void handleOpenDispute(event)} className="space-y-4">
                      {formErrors.dispute && <Alert tone="error">{formErrors.dispute}</Alert>}
                      <p className="text-xs text-neutral-600">
                        Under 22 GCA § 3202, conceded wages must be paid unconditionally with no release or waiver attached. The disputed difference remains open until explicitly resolved.
                      </p>
                      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                        <Input
                          label="Total claimed ($)"
                          inputMode="decimal"
                          value={claimedDollars}
                          onChange={(event) => {
                            setClaimedDollars(event.target.value);
                            clearFormError('dispute');
                          }}
                          placeholder="e.g. 1000.00"
                          disabled={controlsBusy}
                          required
                        />
                        <Input
                          label="Conceded amount ($)"
                          inputMode="decimal"
                          value={concededDollars}
                          onChange={(event) => {
                            setConcededDollars(event.target.value);
                            clearFormError('dispute');
                          }}
                          placeholder="e.g. 800.00"
                          disabled={controlsBusy}
                          required
                        />
                      </div>
                      {openBalancePreviewCents !== null && (
                        <p className="text-xs font-medium text-neutral-700">
                          Open disputed balance preview:{' '}
                          <span className={openBalancePreviewCents > 0 ? 'font-semibold text-neutral-950' : 'font-semibold text-danger-700'}>
                            {formatIntegerCents(openBalancePreviewCents)}
                          </span>
                        </p>
                      )}
                      <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-4">
                        <div className="flex items-start gap-2">
                          <input
                            id={disputeUnconditionalId}
                            type="checkbox"
                            className="h-4 w-4 rounded border-neutral-300 text-primary-700 focus:ring-primary-500"
                            checked={disputeUnconditional}
                            onChange={(event) => {
                              setDisputeUnconditional(event.target.checked);
                              clearFormError('dispute');
                            }}
                            disabled={controlsBusy}
                          />
                          <Label htmlFor={disputeUnconditionalId} className="leading-5 text-neutral-900">
                            Confirm conceded wages are paid unconditionally (22 GCA § 3202)
                          </Label>
                        </div>
                        <div className="flex items-start gap-2">
                          <input
                            id={disputeReleaseId}
                            type="checkbox"
                            className="h-4 w-4 rounded border-neutral-300 text-primary-700 focus:ring-primary-500"
                            checked={disputeReleaseRequired}
                            onChange={(event) => {
                              setDisputeReleaseRequired(event.target.checked);
                              clearFormError('dispute');
                            }}
                            disabled={controlsBusy}
                          />
                          <Label htmlFor={disputeReleaseId} className="leading-5 text-neutral-700">
                            Requires a release or waiver (server refuses conditional payments)
                          </Label>
                        </div>
                      </div>
                      <Button type="submit" disabled={controlsBusy}>
                        {actionBusy === 'dispute' ? 'Opening dispute…' : 'Open wage dispute'}
                      </Button>
                    </form>
                  )}
                </div>
              )}

              {/* Delivery Evidence Summary */}
              {selectedRehearsal.delivery && (
                <div className="rounded-xl border border-neutral-200 p-4" data-testid="rehearsal-delivery-summary">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <h5 className="text-sm font-semibold text-neutral-950">Recorded delivery evidence</h5>
                    <Badge variant={selectedRehearsal.delivery.on_time ? 'success' : 'danger'}>
                      {selectedRehearsal.delivery.on_time ? 'On time' : 'Late'}
                    </Badge>
                  </div>
                  <dl className="mt-2 grid grid-cols-1 gap-2 text-sm sm:grid-cols-2">
                    <div>
                      <dt className="text-xs text-neutral-500">Method</dt>
                      <dd className="font-medium text-neutral-950">{DELIVERY_METHOD_LABELS[selectedRehearsal.delivery.method]}</dd>
                    </div>
                    <div>
                      <dt className="text-xs text-neutral-500">Delivered at</dt>
                      <dd className="font-medium text-neutral-950">{formatGuamDateTime(selectedRehearsal.delivery.delivered_at)}</dd>
                    </div>
                    <div>
                      <dt className="text-xs text-neutral-500">Reference</dt>
                      <dd className="font-medium text-neutral-950">{selectedRehearsal.delivery.reference}</dd>
                    </div>
                    {selectedRehearsal.delivery.proof_reference && (
                      <div>
                        <dt className="text-xs text-neutral-500">Proof reference</dt>
                        <dd className="font-medium text-neutral-950">{selectedRehearsal.delivery.proof_reference}</dd>
                      </div>
                    )}
                  </dl>
                </div>
              )}

              {/* Dispute Lifecycle */}
              {dispute && (
                <div className="space-y-4 rounded-xl border border-warning-200 bg-warning-50/30 p-4" data-testid="rehearsal-dispute-section">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="flex flex-wrap items-center gap-2">
                      <h5 className="text-sm font-semibold text-neutral-950">Wage dispute ({dispute.citation})</h5>
                      <Badge variant={dispute.open_amount_status === 'resolved' ? 'success' : 'warning'}>
                        {dispute.open_amount_status === 'resolved' ? 'Resolved' : 'Open balance'}
                      </Badge>
                    </div>
                    <span className="text-xs text-neutral-600">Opened {formatGuamDateTime(dispute.opened_at)}</span>
                  </div>

                  <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
                    <div className="rounded-lg border border-neutral-200 bg-white p-4">
                      <p className="text-xs text-neutral-500">Total claimed</p>
                      <p className="text-base font-bold text-neutral-950">{formatIntegerCents(dispute.total_claimed_cents)}</p>
                    </div>
                    <div className="rounded-lg border border-neutral-200 bg-white p-4">
                      <p className="text-xs text-neutral-500">Conceded (unconditional)</p>
                      <p className="text-base font-bold text-neutral-950">{formatIntegerCents(dispute.conceded_amount_cents)}</p>
                    </div>
                    <div className="rounded-lg border border-neutral-200 bg-white p-4">
                      <p className="text-xs text-neutral-500">
                        {dispute.open_amount_status === 'resolved' ? 'Original disputed amount' : 'Disputed open balance'}
                      </p>
                      <p className="text-base font-bold text-neutral-950">{formatIntegerCents(dispute.disputed_open_amount_cents)}</p>
                    </div>
                  </div>

                  {/* Compliance checklist */}
                  <div className="space-y-2 rounded-lg border border-neutral-200 bg-white p-4">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Statutory dispute checklist</p>
                      <Badge variant={complianceBadge.variant}>{complianceBadge.label}</Badge>
                    </div>
                    {concededPaidLate && (
                      <p className="rounded-lg border border-danger-200 bg-danger-50 px-4 py-2 text-xs text-danger-800">
                        Conceded wages were delivered after the statutory deadline. The missed deadline stays on the rehearsal record even after both notices and resolution are logged.
                      </p>
                    )}
                    <ul className="space-y-2 text-sm">
                      <li className="flex flex-wrap items-center justify-between gap-2">
                        <span className="flex items-center gap-2 text-neutral-800">
                          {dispute.worker_notice
                            ? <CheckCircle2 className="h-4 w-4 text-success-700" aria-hidden="true" />
                            : <AlertTriangle className="h-4 w-4 text-warning-700" aria-hidden="true" />}
                          Worker notice
                        </span>
                        <span className="text-xs text-neutral-600">
                          {dispute.worker_notice
                            ? `${formatGuamDateTime(dispute.worker_notice.recorded_at)} · Ref ${dispute.worker_notice.reference}`
                            : 'Not recorded yet'}
                        </span>
                      </li>
                      <li className="flex flex-wrap items-center justify-between gap-2">
                        <span className="flex items-center gap-2 text-neutral-800">
                          {dispute.director_of_labor_notice
                            ? <CheckCircle2 className="h-4 w-4 text-success-700" aria-hidden="true" />
                            : <AlertTriangle className="h-4 w-4 text-warning-700" aria-hidden="true" />}
                          Director of Labor (GDOL) notice
                        </span>
                        <span className="text-xs text-neutral-600">
                          {dispute.director_of_labor_notice
                            ? `${formatGuamDateTime(dispute.director_of_labor_notice.recorded_at)} · Ref ${dispute.director_of_labor_notice.reference}`
                            : 'Not recorded yet'}
                        </span>
                      </li>
                      <li className="flex flex-wrap items-center justify-between gap-2">
                        <span className="flex items-center gap-2 text-neutral-800">
                          {dispute.conceded_amount_cents === 0 || dispute.conceded_payment
                            ? <CheckCircle2 className="h-4 w-4 text-success-700" aria-hidden="true" />
                            : <AlertTriangle className="h-4 w-4 text-warning-700" aria-hidden="true" />}
                          Conceded wages payment
                        </span>
                        <span className="flex flex-wrap items-center gap-2 text-xs text-neutral-600">
                          {dispute.conceded_amount_cents === 0 ? (
                            'No conceded wages ($0.00)'
                          ) : dispute.conceded_payment ? (
                            <>
                              <span>
                                {DELIVERY_METHOD_LABELS[dispute.conceded_payment.method]} · {formatGuamDateTime(dispute.conceded_payment.delivered_at)} · Ref {dispute.conceded_payment.reference}
                              </span>
                              <Badge variant={dispute.conceded_payment.on_time ? 'success' : 'danger'}>
                                {dispute.conceded_payment.on_time ? 'On time' : 'Late'}
                              </Badge>
                            </>
                          ) : (
                            'Not recorded yet'
                          )}
                        </span>
                      </li>
                    </ul>
                  </div>

                  {/* Notice form */}
                  {needsAnyNotice && (
                    <form onSubmit={(event) => void handleRecordNotice(event)} className="space-y-4 rounded-lg border border-neutral-200 bg-white p-4">
                      <p className="text-sm font-semibold text-neutral-900">Record dispute notice</p>
                      {formErrors.notice && <Alert tone="error">{formErrors.notice}</Alert>}
                      <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
                        <Select
                          label="Notice recipient"
                          value={noticeRecipient}
                          onChange={(event) => {
                            setNoticeRecipient(event.target.value as FinalPayNoticeRecipient);
                            clearFormError('notice');
                          }}
                          disabled={controlsBusy}
                        >
                          <option value="worker" disabled={Boolean(dispute.worker_notice)}>
                            Worker{dispute.worker_notice ? ' (recorded)' : ''}
                          </option>
                          <option value="director_of_labor" disabled={Boolean(dispute.director_of_labor_notice)}>
                            Director of Labor (GDOL){dispute.director_of_labor_notice ? ' (recorded)' : ''}
                          </option>
                        </Select>
                        <Input
                          label="Notice recorded at (Guam time)"
                          type="datetime-local"
                          value={noticeRecordedAt}
                          onChange={(event) => {
                            setNoticeRecordedAt(event.target.value);
                            clearFormError('notice');
                          }}
                          disabled={controlsBusy}
                          required
                        />
                        <Input
                          label="Notice reference"
                          value={noticeReference}
                          onChange={(event) => {
                            setNoticeReference(event.target.value);
                            clearFormError('notice');
                          }}
                          placeholder="e.g. GDOL-Notice-2026-12"
                          disabled={controlsBusy}
                          required
                        />
                      </div>
                      <Button type="submit" size="sm" disabled={controlsBusy}>
                        {actionBusy === 'notice' ? 'Recording notice…' : 'Record notice'}
                      </Button>
                    </form>
                  )}

                  {/* Conceded payment form */}
                  {needsConcededPayment && (
                    <form onSubmit={(event) => void handleRecordConcededPayment(event)} className="space-y-4 rounded-lg border border-neutral-200 bg-white p-4">
                      <p className="text-sm font-semibold text-neutral-900">Record unconditional conceded payment</p>
                      {formErrors.conceded_payment && <Alert tone="error">{formErrors.conceded_payment}</Alert>}
                      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                        <Input
                          label="Conceded payment amount ($)"
                          inputMode="decimal"
                          value={concededPayDollars}
                          onChange={(event) => {
                            setConcededPayDollars(event.target.value);
                            clearFormError('conceded_payment');
                          }}
                          disabled={controlsBusy}
                          required
                        />
                        <Select
                          label="Conceded payment method"
                          value={concededPayMethod}
                          onChange={(event) => {
                            setConcededPayMethod(event.target.value as FinalPayDeliveryMethod);
                            clearFormError('conceded_payment');
                          }}
                          options={DELIVERY_METHOD_OPTIONS}
                          disabled={controlsBusy}
                        />
                        <Input
                          label="Conceded payment delivered at (Guam time)"
                          type="datetime-local"
                          value={concededPayDeliveredAt}
                          onChange={(event) => {
                            setConcededPayDeliveredAt(event.target.value);
                            clearFormError('conceded_payment');
                          }}
                          disabled={controlsBusy}
                          required
                        />
                        <Input
                          label="Conceded payment reference"
                          value={concededPayReference}
                          onChange={(event) => {
                            setConcededPayReference(event.target.value);
                            clearFormError('conceded_payment');
                          }}
                          placeholder="e.g. CHK-2001"
                          disabled={controlsBusy}
                          required
                        />
                        <Input
                          label="Conceded payment proof reference (optional)"
                          value={concededPayProofReference}
                          onChange={(event) => {
                            setConcededPayProofReference(event.target.value);
                            clearFormError('conceded_payment');
                          }}
                          placeholder="e.g. Signed receipt"
                          disabled={controlsBusy}
                        />
                      </div>
                      <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-4">
                        <div className="flex items-start gap-2">
                          <input
                            id={concededUnconditionalId}
                            type="checkbox"
                            className="h-4 w-4 rounded border-neutral-300 text-primary-700 focus:ring-primary-500"
                            checked={concededPayUnconditional}
                            onChange={(event) => {
                              setConcededPayUnconditional(event.target.checked);
                              clearFormError('conceded_payment');
                            }}
                            disabled={controlsBusy}
                          />
                          <Label htmlFor={concededUnconditionalId} className="leading-5 text-neutral-900">
                            Confirm conceded payment is unconditional (no release or waiver)
                          </Label>
                        </div>
                        <div className="flex items-start gap-2">
                          <input
                            id={concededReleaseId}
                            type="checkbox"
                            className="h-4 w-4 rounded border-neutral-300 text-primary-700 focus:ring-primary-500"
                            checked={concededPayReleaseRequired}
                            onChange={(event) => {
                              setConcededPayReleaseRequired(event.target.checked);
                              clearFormError('conceded_payment');
                            }}
                            disabled={controlsBusy}
                          />
                          <Label htmlFor={concededReleaseId} className="leading-5 text-neutral-700">
                            Requires a release or waiver (server refuses conditional payments)
                          </Label>
                        </div>
                      </div>
                      <Button type="submit" size="sm" disabled={controlsBusy}>
                        {actionBusy === 'conceded_payment' ? 'Recording payment…' : 'Record conceded payment'}
                      </Button>
                    </form>
                  )}

                  {/* Resolution form or resolved summary */}
                  {dispute.resolution ? (
                    <div className="rounded-lg border border-success-200 bg-success-50/60 p-4" data-testid="rehearsal-resolution-summary">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <p className="text-sm font-semibold text-success-900">
                          Resolution: {RESOLUTION_KIND_LABELS[dispute.resolution.kind]}
                        </p>
                        <span className="text-xs text-success-800">{formatGuamDateTime(dispute.resolution.resolved_at)}</span>
                      </div>
                      <p className="mt-2 text-xs font-medium text-success-900">Reference: {dispute.resolution.reference}</p>
                      <p className="mt-2 text-sm text-neutral-800">{dispute.resolution.note}</p>
                    </div>
                  ) : (
                    <form onSubmit={(event) => void handleResolveDispute(event)} className="space-y-4 rounded-lg border border-neutral-200 bg-white p-4">
                      <p className="text-sm font-semibold text-neutral-900">Record explicit dispute resolution</p>
                      {formErrors.resolution && <Alert tone="error">{formErrors.resolution}</Alert>}
                      {missingSteps.length > 0 && (
                        <p className="text-xs text-warning-800">
                          Still required before resolution can succeed: {missingSteps.map((step) => MISSING_STEP_LABELS[step] ?? step).join(', ')}.
                        </p>
                      )}
                      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                        <Select
                          label="Resolution kind"
                          value={resolutionKind}
                          onChange={(event) => {
                            setResolutionKind(event.target.value as FinalPayResolutionKind);
                            clearFormError('resolution');
                          }}
                          options={RESOLUTION_KIND_OPTIONS}
                          disabled={controlsBusy}
                        />
                        <Input
                          label="Resolution reference"
                          value={resolutionReference}
                          onChange={(event) => {
                            setResolutionReference(event.target.value);
                            clearFormError('resolution');
                          }}
                          placeholder="e.g. Case 55"
                          disabled={controlsBusy}
                          required
                        />
                      </div>
                      <div className="space-y-2">
                        <Label htmlFor={resolutionNoteId}>Resolution note (10–1000 characters)</Label>
                        <Textarea
                          id={resolutionNoteId}
                          value={resolutionNote}
                          onChange={(event) => {
                            setResolutionNote(event.target.value);
                            clearFormError('resolution');
                          }}
                          placeholder="Explain how the disputed balance was resolved…"
                          disabled={controlsBusy}
                          required
                        />
                      </div>
                      <Button type="submit" size="sm" disabled={controlsBusy}>
                        {actionBusy === 'resolution' ? 'Recording resolution…' : 'Record resolution'}
                      </Button>
                    </form>
                  )}
                </div>
              )}

              {/* Append-only event history */}
              <div className="space-y-2 border-t border-neutral-100 pt-4" aria-label="Rehearsal event history">
                <h5 className="text-sm font-semibold text-neutral-950">Append-only rehearsal history</h5>
                {detailLoading ? (
                  <p className="text-xs text-neutral-500">Loading rehearsal events…</p>
                ) : selectedRehearsal.events && selectedRehearsal.events.length > 0 ? (
                  <ol className="space-y-2">
                    {selectedRehearsal.events.map((rehearsalEvent) => {
                      const details = summarizeEventPayload(rehearsalEvent);
                      return (
                        <li
                          key={rehearsalEvent.id}
                          className="flex flex-wrap items-start justify-between gap-2 rounded-lg border border-neutral-200 bg-neutral-50/70 px-4 py-2 text-xs"
                        >
                          <div>
                            <p className="font-semibold text-neutral-900">
                              {EVENT_TYPE_LABELS[rehearsalEvent.event_type] ?? rehearsalEvent.event_type}
                            </p>
                            {details.length > 0 && (
                              <p className="mt-2 text-neutral-600">{details.join(' · ')}</p>
                            )}
                          </div>
                          <span className="text-neutral-500">{formatGuamDateTime(rehearsalEvent.occurred_at)}</span>
                        </li>
                      );
                    })}
                  </ol>
                ) : (
                  <p className="text-xs text-neutral-500">No events loaded yet.</p>
                )}
              </div>
            </div>
          )}
        </section>
      </CardContent>
    </Card>
  );
}
