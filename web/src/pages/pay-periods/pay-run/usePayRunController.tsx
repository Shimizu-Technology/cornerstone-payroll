import type { ActionReason } from '@/components/ui/action-reason-dialog';
import type { EditablePaycheck } from '@/components/payroll/PayrollItemEditModal';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { apiErrorCode } from '@/lib/api-error-code';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import { estimateDraftGross } from '@/lib/draft-gross';
import { needsSourceCoverageAcknowledgement } from '@/lib/payroll-source-coverage';
import { useFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { useNoticeToast } from '@/components/ui/run-with-feedback';

import { type NamedLoanDraft } from '@/components/payroll/NamedLoanInputs';
import { namedLoanDefaultAmount, refreshDefaultNamedLoanDrafts } from '@/lib/loan-schedules';

import { type PayrollCalculationFailure } from '@/components/payroll/PayrollCalculationIssues';
import { useEffect, useMemo, useState, useCallback, useRef } from 'react';
import type { FormEvent } from 'react';
import { useParams, useLocation, useSearchParams } from 'react-router';

import { Button } from '@/components/ui/button';

import { formatCurrency, formatDate, payPeriodStatusConfig } from '@/lib/utils';
import { canUsePayRunClientFiles, intakeAdaptersForPayPeriod } from '@/lib/importSources';
import { payrollTaxSummary } from '@/lib/payroll-tax-summary';
import { capturedSourceHoursLocked, worksheetHoursCheck, worksheetHoursKey, worksheetPayBasisHold } from '@/lib/captured-source-worksheet';
import { parsePayRunId } from '@/lib/pay-run-filters';
import { payrollTimeHold } from '@/lib/payrollTimeHold';
import { notifyPayrollSourceFreshness } from '@/lib/payroll-source-freshness-event';
import { ApiError, payPeriodsApi, employeesApi, nonEmployeeChecksApi, type PayrollCommitSnapshot } from '@/services/api';

import { useAireCalendarRefresh } from '@/hooks/useAireCalendarRefresh';
import { useCompany } from '@/contexts/CompanyContext';

import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { currentAppPath, payRunsPath, safeInternalReturnPath } from '@/lib/routes';
import { hasOpenChangeRequest } from '@/lib/payrollClientCommitReason';
import { useClientApprovalWatch } from './useClientApprovalWatch';
import type { AddBackResult, ExpectedEntries, LoanScheduleRunBoard, NewHireDocumentGap, PayPeriod, PayrollSourceFreshness, PayRunWorksheetDraftPayload, PayRunWorksheetDraftState, PayrollItem, Employee, PayrollItemWageRateHours, NonEmployeeCheck, SupplementalPayPeriodSummary, PayPeriodComparisonResponse, PayrollFieldDefinition, PayrollLiabilityReconciliation, PayPeriodPayrollFieldAssignment, PayPeriodPayrollFieldInputs, NamedLoanOption } from '@/types';
import { applyWorksheetDraftPayload, buildWorksheetDraftPayload, extractUnsavedWorksheetDelta, worksheetDraftHasEdits } from './worksheetDraft';
import { isWorksheetDraftPending, useWorksheetDraft, worksheetDraftConflict } from './useWorksheetDraft';
import { sentWorksheetHours, type HoursEntry, type PayrollFieldDraftEntry, toNumber, payrollFieldAmountsEqual, effectiveLoanDeduction, unavailableSavedWageRateLabels, buildHoursMap, derivePayrollUiState, numericRecordsEqual, tipRecordsEqual, hoursRecordsEqual, type PayPeriodDetailProps, type CoverageAcknowledgement, type EmploymentGroup, isFlatFeeContractor, payrollResultHours } from './payRunSupport';

export type AddBackSource = 'expected_entries' | 'roster';
export interface AddBackNoticeState { source: AddBackSource; result: AddBackResult; hoursEntered: boolean }

function documentBlockedEmployeesFrom(err: unknown): NewHireDocumentGap[] {
  if (!(err instanceof ApiError)) return [];
  const data = err.data as { code?: string; blocked_employees?: NewHireDocumentGap[] } | undefined;
  return data?.code === 'new_hire_documents_required' && Array.isArray(data.blocked_employees) ? data.blocked_employees : [];
}

/** What someone taking back approval was shown about the client's review. */
const reviewState = (review: PayPeriod['payroll_review']): string =>
  review ? [review.id, review.status, review.published_at ?? '', hasOpenChangeRequest(review)].join('|') : '';

const SAVED_RELOAD_FAILED = 'Your changes were saved, but the current payroll could not load. Reload saved payroll before calculating, approving or committing; don\'t enter or import the hours again.';
const SOURCE_CANCELED_NOTICE = 'Recalculation canceled. You can keep editing the worksheet.';

export function usePayRunController({
  active = true,
  initialPayPeriod,
  onPayPeriodChange,
  refreshToken = 0,
  loadsNonEmployeeChecks = false,
}: PayPeriodDetailProps & { loadsNonEmployeeChecks?: boolean }) {
  const { companyId: companyIdParam, id } = useParams<{ companyId: string; id: string }>();
  const location = useLocation();
  const [searchParams] = useSearchParams();
  const companyId = Number(companyIdParam);
  const payRunId = parsePayRunId(id) ?? 0;
  const returnTo = safeInternalReturnPath(searchParams.get('return_to'), payRunsPath(companyId));
  const currentPath = currentAppPath(location.pathname, location.search);
  const [payPeriod, setPayPeriod] = useState<PayPeriod | null>(null);
  const [loanSchedule, setLoanSchedule] = useState<LoanScheduleRunBoard | null>(null);
  const initialPayPeriodRef = useRef(initialPayPeriod);
  const loadRequestIdRef = useRef(0);
  const comparisonRequestIdRef = useRef(0);
  const supplementalsRequestIdRef = useRef(0);
  const lastRefreshTokenRef = useRef(refreshToken);
  const loadedPeriodIdRef = useRef<number | null>(null);
  const [payrollItems, setPayrollItems] = useState<PayrollItem[]>([]);
  // Read by an input-preserving reload to spot rows it adds.
  const payrollItemsRef = useRef(payrollItems);
  payrollItemsRef.current = payrollItems;
  // The latest add-back's result, kept here so it survives the Hours step
  // remounting and a reload that fails after the add-back succeeded.
  const [addBack, setAddBack] = useState<{ payRunId: number; source: AddBackSource; result: AddBackResult } | null>(null);
  const [employees, setEmployees] = useState<Employee[]>([]);
  const [payrollFields, setPayrollFields] = useState<PayrollFieldDefinition[]>([]);
  const [estimateOnlyAssignments, setEstimateOnlyAssignments] = useState<NonNullable<PayPeriodPayrollFieldInputs['estimate_only_assignments']>>([]);
  const [payrollFieldAssignments, setPayrollFieldAssignments] = useState<PayPeriodPayrollFieldAssignment[]>([]);
  const [retainedRetirementEntries, setRetainedRetirementEntries] = useState<NonNullable<PayPeriodPayrollFieldInputs['retained_manual_entries']>>([]);
  const [payrollFieldDrafts, setPayrollFieldDrafts] = useState<Record<string, PayrollFieldDraftEntry>>({});
  // Mirrors the non-employee checks loaded by NonEmployeeChecksPanel so we
  // can detect when the FIT auto-deposit amount has been overridden away
  // from the calculated total. Updated via the panel's onChecksLoaded prop.
  const [nonEmployeeChecks, setNonEmployeeChecks] = useState<NonEmployeeCheck[]>([]);
  const [hoursMap, setHoursMap] = useState<Record<string, HoursEntry>>({});
  const [bonusMap, setBonusMap] = useState<Record<string, number>>({});
  const [bonusEdits, setBonusEdits] = useState<Record<string, number>>({});
  const [salaryOverrideMap, setSalaryOverrideMap] = useState<Record<string, number>>({});
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // Who an Approve was blocked for, so the error can link to their documents.
  const [documentBlockedEmployees, setDocumentBlockedEmployees] = useState<NewHireDocumentGap[]>([]);
  useEffect(() => { if (!error) setDocumentBlockedEmployees([]); }, [error]);
  const [calculationFailures, setCalculationFailures] = useState<PayrollCalculationFailure[]>([]);
  const [calculationNotice, setCalculationNotice] = useState<string | null>(null);
  // Calculation and setup results confirm as a toast; a new run withdraws the old one.
  useNoticeToast(calculationNotice, calculationNotice === SOURCE_CANCELED_NOTICE ? 'info' : 'success');
  const { notify, dismiss } = useFeedback();
  // Every failure is a toast; a retry shows it again and a resolved error withdraws it.
  const shownError = useRef<string | null>(null);
  const runLoaded = payPeriod !== null;
  useEffect(() => {
    // With no run loaded, the page itself shows the error, so no toast repeats it.
    const toasted = error && runLoaded ? error : null;
    if (shownError.current && shownError.current !== toasted) dismiss({ tone: 'error', message: shownError.current });
    if (toasted) notify({ tone: 'error', message: toasted });
    shownError.current = toasted;
  }, [dismiss, error, errorFeedbackAttempt, notify, runLoaded]);
  const [worksheetRefreshWarning, setWorksheetRefreshWarning] = useState<string | null>(null);
  const [processing, setProcessing] = useState(false);
  const [processingAction, setProcessingAction] = useState<'calculate' | 'approve' | 'unapprove' | 'commit' | 'refresh' | 'restore' | null>(null);
  const calculationInFlightRef = useRef(false);
  const [sourceCoverageOpen, setSourceCoverageOpen] = useState(false);
  const [sourceCoverageReason, setSourceCoverageReason] = useState('');
  const [sourceCoverageAcknowledged, setSourceCoverageAcknowledged] = useState(false);
  const pendingCoverageActionRef = useRef<{
    action: 'calculate' | 'refresh'; companyId: number; payRunId: number; generation: number;
    refreshScope?: { includes_recurring_items: boolean; includes_base_salary: boolean };
  } | null>(null);
  // People whose hours are high but possible, waiting for "These hours are right".
  const [highHoursPrompt, setHighHoursPrompt] = useState<{ employeeId: number; name: string; message: string; key: string }[] | null>(null);
  const pendingHighHoursRef = useRef<{ coverage?: CoverageAcknowledgement; entry?: { field: ExpectedEntries['fields'][number]; value: number }; companyId: number; payRunId: number } | null>(null);
  // The exact high hours each person confirmed (worksheetHoursKey); any other hours ask again.
  const confirmedHighHoursRef = useRef<Record<string, string>>({});
  const [savedImportReloadRequired, setSavedImportReloadRequired] = useState(false);
  const savedImportReloadRequiredRef = useRef(false);
  const [sourceFreshness, setSourceFreshness] = useState<PayrollSourceFreshness | null>(null);
  const sourceHold = payPeriod?.status === 'approved' ? payrollTimeHold(sourceFreshness) : undefined;
  const [commitPeriodId, setCommitPeriodId] = useState<number | null>(null);
  const commitInFlightRef = useRef(false);
  const unapproveInFlightRef = useRef(false);
  const commitRouteGenerationRef = useRef(0);
  const refreshInFlightRouteRef = useRef<number | null>(null);
  const activePageScopeRef = useRef({ companyId, payRunId });
  activePageScopeRef.current = { companyId, payRunId };
  const { activeCompany } = useCompany();
  const [paymentMethodItem, setPaymentMethodItem] = useState<PayrollItem | null>(null);
  const [unapproveAction, setUnapproveAction] = useState<ActionReason | null>(null);
  const [clientApprovalOpen, setClientApprovalOpen] = useState(false);
  const [clientOverrideOpen, setClientOverrideOpen] = useState(false);
  const [clientApprovalLoading, setClientApprovalLoading] = useState(false);
  const [clientApprovers, setClientApprovers] = useState<Array<{ id: number; name: string; email: string }>>([]);
  const [clientApproverId, setClientApproverId] = useState('');
  const [clientApprovalEvidence, setClientApprovalEvidence] = useState('');
  const [clientApprovalNotes, setClientApprovalNotes] = useState('');
  const [clientApprovalConfirmed, setClientApprovalConfirmed] = useState(false);
  useEffect(() => {
    setClientApprovalConfirmed(false);
    setClientApprovalEvidence('');
  }, [payPeriod?.payroll_review?.id]);
  const [adoptingConfirmedWorkweek, setAdoptingConfirmedWorkweek] = useState(false);
  const [importModalOpen, setImportModalOpen] = useState(false);
  // The Import Revel hours window for one run. Once its files are applied it
  // stays open until staff close the result, which names anyone skipped.
  const [revelSourceChoice, setRevelSourceChoice] = useState<{ run: string; applied: boolean } | null>(null);
  const [activeImportDescriptorKey, setActiveImportDescriptorKey] = useState<string | null>(null);
  const [payrollIntakeImportOpen, setPayrollIntakeImportOpen] = useState(false);
  const [timeTrackingImportOpen, setTimeTrackingImportOpen] = useState(false);
  const [timeTrackingAutoPreview, setTimeTrackingAutoPreview] = useState(false);
  const [aireRecordsOpen, setAireRecordsOpen] = useState(false);
  const [checkPrintOpen, setCheckPrintOpen] = useState(false);
  const [checkPrintRefreshToken, setCheckPrintRefreshToken] = useState(0);
  const [finalRecordRefreshToken, setFinalRecordRefreshToken] = useState(0);
  // The final record loads on its own when it mounts. The panel's first
  // report is just its initial load, so only later ones (a reload after a
  // print, or a saved check) refresh it. Refreshing on the first one
  // re-requested the slowest report on every visit.
  const nonEmployeeChecksLoadedRef = useRef(false);
  const handleNonEmployeeChecksLoaded = useCallback((checks: NonEmployeeCheck[]) => {
    setNonEmployeeChecks(checks);
    if (nonEmployeeChecksLoadedRef.current) setFinalRecordRefreshToken(token => token + 1);
    nonEmployeeChecksLoadedRef.current = true;
  }, []);
  const handleNonEmployeeChecksChanged = useCallback(() => {
    setFinalRecordRefreshToken(token => token + 1);
  }, []);
  const [aireSourceRefreshToken, setAireSourceRefreshToken] = useState(0);
  const invalidateAireSource = useCallback(() => {
    setAireSourceRefreshToken(token => token + 1);
    return true;
  }, []);
  const [payDateCorrectionOpen, setPayDateCorrectionOpen] = useState(false);
  const [payDateCorrectionDate, setPayDateCorrectionDate] = useState('');
  const [payDateCorrectionReason, setPayDateCorrectionReason] = useState('');
  const [payDateCorrectionSubmitting, setPayDateCorrectionSubmitting] = useState(false);
  const [reviewingItem, setReviewingItem] = useState<PayrollItem | null>(null);
  const [editingItem, setEditingItem] = useState<EditablePaycheck | null>(null);
  const [correctingItem, setCorrectingItem] = useState<PayrollItem | null>(null);
  const [replacingItem, setReplacingItem] = useState<PayrollItem | null>(null);
  const [supplementals, setSupplementals] = useState<SupplementalPayPeriodSummary[]>([]);
  const [supplementalsLoading, setSupplementalsLoading] = useState(false);
  const [comparison, setComparison] = useState<PayPeriodComparisonResponse | null>(null);
  const [comparisonLoading, setComparisonLoading] = useState(false);
  const [comparisonError, setComparisonError] = useState<string | null>(null);
  const [liabilityReconciliation, setLiabilityReconciliation] = useState<PayrollLiabilityReconciliation | null>(null);
  const [liabilityLoading, setLiabilityLoading] = useState(false);
  const [liabilityError, setLiabilityError] = useState<string | null>(null);
  const [additionalEmployeeIds, setAdditionalEmployeeIds] = useState<Set<number>>(new Set());
  const [searchTerm, setSearchTerm] = useState('');
  const [employeeTypeFilter, setEmployeeTypeFilter] = useState<'all' | 'salary' | 'hourly' | 'contractor'>('all');
  const [departmentFilter, setDepartmentFilter] = useState<string>('all');
  const [hoursSortBy, setHoursSortBy] = useState<'name' | 'rate' | 'hours' | 'gross'>('name');
  const [hoursSortDirection, setHoursSortDirection] = useState<'asc' | 'desc'>('asc');
  const [resultsSortBy, setResultsSortBy] = useState<'name' | 'rate' | 'hours' | 'gross' | 'net' | 'fit'>('name');
  const [resultsSortDirection, setResultsSortDirection] = useState<'asc' | 'desc'>('asc');
  const [hoursTableOpen, setHoursTableOpen] = useState(true);
  const [tipsMap, setTipsMap] = useState<Record<string, { amount: number; pool: string }>>({});
  const [tipsPaidOutMap, setTipsPaidOutMap] = useState<Record<string, number>>({});
  const tipsPaidOutMapRef = useRef<Record<string, number>>({});
  const [namedLoanOptions, setNamedLoanOptions] = useState<NamedLoanOption[]>([]);
  const [namedLoanDrafts, setNamedLoanDrafts] = useState<Record<string, Record<string, NamedLoanDraft>>>({});
  const [refreshSetupOpen, setRefreshSetupOpen] = useState(false);
  const [refreshRecurring, setRefreshRecurring] = useState(false);
  const [refreshBaseSalary, setRefreshBaseSalary] = useState(false);
  const [loansMap, setLoansMap] = useState<Record<string, number>>({});
  const [showTipsLoans, setShowTipsLoans] = useState(false);
  const [showPayrollFields, setShowPayrollFields] = useState(false);
  const tipsLoansVisibilityModeRef = useRef<'auto' | 'manual'>('auto');

  // B-06 saved worksheet draft (payroll.firm_ops): the staged edits autosave
  // and come back on reload. Off, the hook stays inert and nothing changes.
  const [worksheetDraftGuard, setWorksheetDraftGuard] = useState<string | null>(null);
  const worksheetDraftPayload = useMemo(() => {
    const saved = derivePayrollUiState(payrollItems);
    return buildWorksheetDraftPayload({
      hoursMap, savedHoursMap: buildHoursMap(payrollItems, employees), salaryOverrideMap, bonusEdits, tipsMap, tipsPaidOutMap, loansMap,
      saved: { salaryOverrides: saved.salaryOverrides, tips: saved.tips, tipsPaidOut: saved.tipsPaidOut, loans: saved.loans },
      namedLoanDrafts, namedLoanOptions, payrollFieldDrafts, payrollFieldAssignments, additionalEmployeeIds,
    });
  }, [additionalEmployeeIds, bonusEdits, employees, hoursMap, loansMap, namedLoanDrafts, namedLoanOptions, payrollFieldAssignments,
    payrollFieldDrafts, payrollItems, salaryOverrideMap, tipsMap, tipsPaidOutMap]);
  const applyWorksheetDraftState = useCallback((state: PayRunWorksheetDraftState) => {
    setPayPeriod((current) => current ? { ...current, ...state } : current);
  }, []);
  const worksheetDraft = useWorksheetDraft({
    payPeriod,
    editable: Boolean(payPeriod && ['draft', 'calculated'].includes(payPeriod.status) && payPeriod.correction_status !== 'voided' && !savedImportReloadRequired),
    calculating: processing && processingAction === 'calculate',
    payload: worksheetDraftPayload,
    onServerState: applyWorksheetDraftState,
  });
  const { markReloaded: markWorksheetReloaded, reportConflict: reportWorksheetConflict } = worksheetDraft;
  const worksheetDraftUnsavedRef = useRef(worksheetDraft.unsaved);
  worksheetDraftUnsavedRef.current = worksheetDraft.unsaved;
  const worksheetDraftPayloadRef = useRef(worksheetDraftPayload);
  worksheetDraftPayloadRef.current = worksheetDraftPayload;
  const payPeriodRef = useRef(payPeriod);
  payPeriodRef.current = payPeriod;
  const processingRef = useRef(processing);
  processingRef.current = processing;
  const applyWorksheetOverlay = useCallback((overlay: PayRunWorksheetDraftPayload | null | undefined) => {
    if (!worksheetDraftHasEdits(overlay)) return;
    applyWorksheetDraftPayload(overlay, {
      setHoursMap, setSalaryOverrideMap, setBonusEdits, setBonusMap, setTipsMap, setLoansMap, setNamedLoanDrafts,
      setPayrollFieldDrafts, setAdditionalEmployeeIds,
      setTipsPaidOut: (employeeId, amount) => {
        tipsPaidOutMapRef.current = { ...tipsPaidOutMapRef.current, [employeeId]: amount };
        setTipsPaidOutMap((previous) => ({ ...previous, [employeeId]: amount }));
      },
    });
  }, []);
  const restoreWorksheetDraft = useCallback((period: PayPeriod) => {
    if (period.worksheet_draft_enabled) {
      const entries = Object.values(period.worksheet_draft?.payload.employees || {});
      if (tipsLoansVisibilityModeRef.current !== 'manual'
        && entries.some((fields) => fields.tips || fields.tips_paid_out !== undefined || fields.loan_deduction !== undefined)) {
        setShowTipsLoans(true);
      }
      // The saved draft is the source of added employees after a reload.
      setAdditionalEmployeeIds(new Set());
      applyWorksheetOverlay(period.worksheet_draft?.payload);
    }
    markWorksheetReloaded(period.worksheet_draft_enabled ? period.worksheet_draft?.payload ?? null : undefined);
  }, [applyWorksheetOverlay, markWorksheetReloaded]);

  useEffect(() => {
    tipsPaidOutMapRef.current = tipsPaidOutMap;
  }, [tipsPaidOutMap]);

  const syncDerivedPayrollState = useCallback((items: PayrollItem[]) => {
    const derivedState = derivePayrollUiState(items);
    setSalaryOverrideMap(derivedState.salaryOverrides);
    setBonusMap(derivedState.bonuses);
    setBonusEdits({});
    setTipsMap(derivedState.tips);
    tipsPaidOutMapRef.current = derivedState.tipsPaidOut;
    setTipsPaidOutMap(derivedState.tipsPaidOut);
    setLoansMap(derivedState.loans);
    setShowTipsLoans((previous) => (
      tipsLoansVisibilityModeRef.current === 'manual' ? previous : derivedState.showTipsLoans
    ));
  }, []);

  const syncPayrollFieldInputs = useCallback((worksheet: PayPeriodPayrollFieldInputs) => {
    setNamedLoanOptions(worksheet.named_loan_options || []);
    setNamedLoanDrafts((worksheet.named_loan_options || []).reduce<Record<string, Record<string, NamedLoanDraft>>>((drafts, option) => {
      drafts[String(option.employee_id)] ||= {};
      drafts[String(option.employee_id)][String(option.loan_id)] = { mode: option.mode, amount: option.requested_amount ?? namedLoanDefaultAmount(option) };
      return drafts;
    }, {}));
    setPayrollFields(worksheet.fields);
    setPayrollFieldAssignments(worksheet.assignments);
    setEstimateOnlyAssignments(worksheet.estimate_only_assignments || []);
    setRetainedRetirementEntries(worksheet.retained_manual_entries || []);
    setShowPayrollFields(worksheet.assignments.length > 0);
    setPayrollFieldDrafts(Object.fromEntries(worksheet.assignments.map((assignment) => {
      const key = `${assignment.employee_id}:${assignment.payroll_field_definition_id}`;
      return [key, {
        mode: assignment.overridden ? 'override' : 'default',
        amount: assignment.requested_amount ?? assignment.current_amount ?? assignment.suggested_amount ?? null,
        replace_request: false,
      } satisfies PayrollFieldDraftEntry];
    })));
  }, []);

  const loadEligibleEmployees = useCallback(async (periodId: number) => {
    const allEmployees: Employee[] = [];
    let page = 1;
    let totalPages = 1;

    try {
      do {
        const response = await employeesApi.list({ eligible_pay_period_id: periodId, per_page: 100, page });
        allEmployees.push(...response.data);
        totalPages = response.meta.total_pages;
        page += 1;
      } while (page <= totalPages);
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Unknown error';
      throw new Error(`Failed to load pay-period employees page ${page}: ${message}`);
    }

    return allEmployees;
  }, []);

  const loadPayPeriod = useCallback(async (
    periodId: number,
    silent = false,
    preserveInputs = false,
    preserveLocalDelta?: { baseline: PayRunWorksheetDraftPayload; omitHoursForEmployeeId?: string; conflictMessage?: string },
    requireWholeWorksheet = false,
  ): Promise<'loaded' | 'superseded' | 'failed'> => {
    // A late input-preserving reload for a run the user has left must not
    // supersede the current run's load or touch any state.
    if (preserveInputs && periodId !== activePageScopeRef.current.payRunId) return 'superseded';
    const requestId = ++loadRequestIdRef.current;
    // Saved check, correction and payment changes invalidate the final record
    // even if the surrounding pay-run reload subsequently fails.
    setFinalRecordRefreshToken(token => token + 1);
    const requiresSavedSourceWorksheet = requireWholeWorksheet || savedImportReloadRequiredRef.current;
    const retainInputs = preserveInputs && !requiresSavedSourceWorksheet;
    const isCurrentRequest = (): boolean => loadRequestIdRef.current === requestId;

    try {
      if (!silent) setLoading(true);
      setError(null);

      setLiabilityLoading(true);
      setLiabilityError(null);
      const prefetchedPayPeriod = initialPayPeriodRef.current?.id === periodId
        ? initialPayPeriodRef.current
        : null;
      initialPayPeriodRef.current = undefined;

      const [ppResponse, empResponse, liabilityResponse, payrollFieldResponse, loanScheduleResponse] = await Promise.all([
        prefetchedPayPeriod
          ? Promise.resolve({ pay_period: prefetchedPayPeriod })
          : payPeriodsApi.get(periodId),
        loadEligibleEmployees(periodId),
        payPeriodsApi.liabilities(periodId).catch((err) => {
          if (isCurrentRequest()) {
            setLiabilityError(err instanceof Error ? err.message : 'Failed to load payroll liabilities');
          }
          return null;
        }),
        payPeriodsApi.payrollFieldInputs(periodId).catch((err) => {
          if (requiresSavedSourceWorksheet) {
            throw new Error(`Saved payroll worksheet could not load: ${err instanceof Error ? err.message : 'Unknown error'}`);
          }
          console.warn('Failed to load payroll field worksheet', err);
          return { payroll_field_inputs: { fields: [], assignments: [] } };
        }),
        typeof payPeriodsApi.getLoanSchedule === 'function'
          ? payPeriodsApi.getLoanSchedule(periodId).catch(() => null)
          : Promise.resolve(null),
      ]);

      if (!isCurrentRequest()) return 'superseded';
      // A late input-preserving reload (after a resolution or restore) must not
      // replace the run the user has since opened.
      if (preserveInputs && periodId !== activePageScopeRef.current.payRunId) return 'superseded';
      // Rows this reload adds, such as one an add-back rebuilt from the import.
      const knownEmployeeIds = new Set(payrollItemsRef.current.map(item => item.employee_id));
      const addedItems = (ppResponse.pay_period.payroll_items || []).filter(item => !knownEmployeeIds.has(item.employee_id));
      // If this tab has no local unsaved edits and another operator saved a
      // newer draft or run revision, rebuild the worksheet from the server so
      // we restore the remote payload before adopting its versions.
      const currentPeriod = payPeriodRef.current;
      const remoteDraftChanged = Boolean(
        ppResponse.pay_period.worksheet_draft_enabled
        && currentPeriod?.id === periodId
        && (
          (ppResponse.pay_period.worksheet_revision ?? 0) !== (currentPeriod.worksheet_revision ?? 0)
          || (ppResponse.pay_period.worksheet_draft?.lock_version ?? null) !== (currentPeriod.worksheet_draft?.lock_version ?? null)
        ),
      );
      const keepLocalInputs = retainInputs && !(remoteDraftChanged && !worksheetDraftUnsavedRef.current);
      payPeriodRef.current = ppResponse.pay_period;
      setPayPeriod(ppResponse.pay_period);
      setLoanSchedule(loanScheduleResponse?.loan_schedule ?? null);
      setPayrollItems(ppResponse.pay_period.payroll_items || []);
      setEmployees(empResponse);
      if (!keepLocalInputs) {
        syncPayrollFieldInputs(payrollFieldResponse.payroll_field_inputs);
      } else if ('named_loan_options' in payrollFieldResponse.payroll_field_inputs) {
        const freshOptions = payrollFieldResponse.payroll_field_inputs.named_loan_options || [];
        setNamedLoanOptions(freshOptions);
        // A run decision can change a loan's target. Drafts still on the
        // default follow the new amount; staged overrides stay as typed.
        setNamedLoanDrafts(previous => refreshDefaultNamedLoanDrafts(previous, freshOptions));
      }
      setLiabilityReconciliation(liabilityResponse?.payroll_liability_reconciliation || null);
      if (keepLocalInputs) {
        // Keep drafts, but give newly listed employees (such as one just added
        // back) their per-job hour rows.
        const fresh = buildHoursMap(ppResponse.pay_period.payroll_items || [], empResponse);
        const addedIds = new Set(addedItems.map(item => String(item.employee_id)));
        setHoursMap(previous => ({ ...fresh, ...previous, ...Object.fromEntries(Object.entries(fresh).filter(([id]) => addedIds.has(id))) }));
        // A new row's saved amounts are its starting values, not staged edits:
        // replace whatever was staged for that employee with them.
        if (addedItems.length) {
          const added = derivePayrollUiState(addedItems);
          const reset = <T,>(previous: Record<string, T>, saved: Record<string, T>) => ({
            ...Object.fromEntries(Object.entries(previous).filter(([employeeId]) => !addedIds.has(employeeId))), ...saved
          });
          setSalaryOverrideMap(previous => reset(previous, added.salaryOverrides));
          setBonusMap(previous => reset(previous, added.bonuses));
          setBonusEdits(previous => reset(previous, {}));
          setTipsMap(previous => reset(previous, added.tips));
          tipsPaidOutMapRef.current = reset(tipsPaidOutMapRef.current, added.tipsPaidOut);
          setTipsPaidOutMap(tipsPaidOutMapRef.current);
          setLoansMap(previous => reset(previous, added.loans));
        }
      } else {
        const localDelta = preserveLocalDelta
          ? extractUnsavedWorksheetDelta(
            preserveLocalDelta.baseline,
            worksheetDraftPayloadRef.current,
            ppResponse.pay_period.worksheet_draft?.payload,
            preserveLocalDelta.omitHoursForEmployeeId,
          )
          : null;
        setHoursMap(buildHoursMap(ppResponse.pay_period.payroll_items || [], empResponse));
        syncDerivedPayrollState(ppResponse.pay_period.payroll_items || []);
        restoreWorksheetDraft(ppResponse.pay_period);
        if (localDelta) {
          applyWorksheetOverlay(localDelta.overlay);
          if (localDelta.overlapped) {
            reportWorksheetConflict({
              error: preserveLocalDelta?.conflictMessage
                || 'Another operator changed some of the same worksheet fields while this payroll reloaded. Reload saved values before editing again.',
              current_lock_version: ppResponse.pay_period.worksheet_draft?.lock_version ?? null,
              current_worksheet_revision: ppResponse.pay_period.worksheet_revision ?? 0,
              updated_by_name: ppResponse.pay_period.worksheet_draft?.updated_by_name ?? null,
              updated_at: ppResponse.pay_period.worksheet_draft?.updated_at ?? null,
            });
          }
        }
        // Canonical reloads after import, commit, or saved check changes must
        // refresh receipts/history even when the finalized event is unchanged.
        if (loadedPeriodIdRef.current === periodId) invalidateAireSource();
      }
      loadedPeriodIdRef.current = periodId;
      savedImportReloadRequiredRef.current = false;
      setSavedImportReloadRequired(false);
      return 'loaded';
    } catch (err) {
      if (!isCurrentRequest()) return 'superseded';
      setError(err instanceof Error ? err.message : 'Failed to load pay period');
      return 'failed';
    } finally {
      if (isCurrentRequest()) {
        setLiabilityLoading(false);
        setLoading(false);
      }
    }
  }, [applyWorksheetOverlay, invalidateAireSource, loadEligibleEmployees, reportWorksheetConflict, restoreWorksheetDraft, setError, syncDerivedPayrollState, syncPayrollFieldInputs]);

  useEffect((): (() => void) => {
    // Reset cross-pay-period observer state so divergence indicators don't
    // momentarily render against the previous period's checks while the
    // new panel loads.
    setPayPeriod(null);
    setReviewingItem(null);
    setSourceFreshness(null);
    setCommitPeriodId(null);
    setRefreshSetupOpen(false);
    setSourceCoverageOpen(false);
    pendingCoverageActionRef.current = null;
    if (refreshInFlightRouteRef.current !== null) {
      refreshInFlightRouteRef.current = null;
      setProcessing(false);
      setProcessingAction(null);
    }
    setCalculationFailures([]);
    setCalculationNotice(null);
    setWorksheetRefreshWarning(null);
    savedImportReloadRequiredRef.current = false;
    setSavedImportReloadRequired(false);
    setRevelSourceChoice(null);
    setTimeTrackingImportOpen(false);
    setTimeTrackingAutoPreview(false);
    setAireRecordsOpen(false);
    setPayrollItems([]);
    setNonEmployeeChecks([]);
    setSupplementals([]);
    setComparison(null);
    setComparisonError(null);
    tipsLoansVisibilityModeRef.current = 'auto';

    if (payRunId < 1) {
      setPayPeriod(null);
      setError('This pay-run processing link is invalid.');
      setLoading(false);
      return (): void => {
        loadRequestIdRef.current += 1;
      };
    }

    void loadPayPeriod(payRunId);

    return (): void => {
      loadRequestIdRef.current += 1;
    };
  }, [companyId, loadPayPeriod, payRunId, setError]);

  useEffect(() => {
    if (lastRefreshTokenRef.current === refreshToken) return;
    lastRefreshTokenRef.current = refreshToken;
    if (payRunId > 0) {
      setCheckPrintRefreshToken((token) => token + 1);
      invalidateAireSource();
      // Sibling check changes refresh server state, not an operator's drafts.
      // A superseded initial load or a new run still needs input initialization.
      void loadPayPeriod(payRunId, true, payPeriod?.id === payRunId);
    }
  }, [invalidateAireSource, loadPayPeriod, payPeriod?.id, payRunId, refreshToken]);

  useEffect(() => {
    if (payPeriod) onPayPeriodChange?.(payPeriod);
  }, [onPayPeriodChange, payPeriod]);

  const calendarRefreshError = useAireCalendarRefresh({
    companyId, payPeriodId: payRunId,
    calendar: payPeriod?.time_tracking?.aire_calendar,
    enabled: active && payPeriod?.run_purpose === 'regular',
    onUpdated: calendar => {
      setPayPeriod(current => current?.id === payRunId && current.company_id === companyId
        ? { ...current, time_tracking: { ...current.time_tracking!, aire_calendar: calendar } }
        : current);
      invalidateAireSource();
    },
  });

  const loadComparison = useCallback(async (payPeriodId: number) => {
    const requestId = ++comparisonRequestIdRef.current;
    setComparisonLoading(true);
    setComparisonError(null);
    try {
      const res = await payPeriodsApi.comparison(payPeriodId);
      if (comparisonRequestIdRef.current !== requestId) return;
      setComparison(res);
    } catch (err) {
      if (comparisonRequestIdRef.current !== requestId) return;
      setComparison(null);
      setComparisonError(err instanceof Error ? err.message : 'Failed to load pay period comparison');
    } finally {
      if (comparisonRequestIdRef.current === requestId) {
        setComparisonLoading(false);
      }
    }
  }, []);

  // Load any linked corrective supplemental periods for a regular,
  // committed period. Refetches whenever a new corrective is issued.
  const loadSupplementals = useCallback(async (payPeriodId: number) => {
    const requestId = ++supplementalsRequestIdRef.current;
    setSupplementalsLoading(true);
    try {
      const res = await payPeriodsApi.supplementalPayPeriods(payPeriodId);
      if (supplementalsRequestIdRef.current !== requestId) return;
      setSupplementals(res.supplemental_pay_periods);
    } catch {
      if (supplementalsRequestIdRef.current !== requestId) return;
      // Non-fatal: hide the section silently
      setSupplementals([]);
    } finally {
      if (supplementalsRequestIdRef.current === requestId) {
        setSupplementalsLoading(false);
      }
    }
  }, []);

  useEffect(() => {
    if (!payPeriod) return;
    if (payPeriod.cycle === 'supplemental' || !['calculated', 'approved', 'committed'].includes(payPeriod.status)) {
      comparisonRequestIdRef.current += 1;
      setComparison(null);
      setComparisonError(null);
      setComparisonLoading(false);
      return;
    }
    void loadComparison(payPeriod.id);
    return () => {
      comparisonRequestIdRef.current += 1;
    };
  }, [payPeriod, loadComparison]);

  useEffect(() => {
    if (!payPeriod) return;
    // Never loads its own supplementals; an in-flight request was invalidated by the previous cleanup.
    if (payPeriod.cycle === 'supplemental' || payPeriod.status !== 'committed') {
      setSupplementalsLoading(false);
      return;
    }
    void loadSupplementals(payPeriod.id);
    return () => {
      supplementalsRequestIdRef.current += 1;
    };
  }, [payPeriod, loadSupplementals]);

  // The Checks tab mounts only when opened, but the Results FIT-deposit
  // check needs its non-employee checks first. Once the panel reports its
  // own list, that list wins. A void or check-print refresh while Checks is
  // still unopened refetches, so the Results warning can't go stale.
  const nonEmployeeChecksPeriodId = loadsNonEmployeeChecks && payPeriod?.status === 'committed'
    && (Boolean(activeCompany?.demo) || activeCompany?.payroll_environment !== 'migration_rehearsal') ? payPeriod.id : null;
  const nonEmployeeChecksCorrectionStatus = payPeriod?.correction_status ?? null;
  useEffect(() => {
    if (nonEmployeeChecksPeriodId === null) return;
    let current = true;
    nonEmployeeChecksApi.list({ pay_period_id: nonEmployeeChecksPeriodId })
      .then((response) => { if (current && !nonEmployeeChecksLoadedRef.current) setNonEmployeeChecks(response.non_employee_checks); })
      .catch(() => {});
    return () => { current = false; };
  }, [nonEmployeeChecksPeriodId, nonEmployeeChecksCorrectionStatus, checkPrintRefreshToken]);

  const updateHours = (employeeId: number, field: 'regular' | 'overtime', value: number) => {
    if (capturedSourceHoursLocked(payrollItems.find(item => item.employee_id === employeeId))) return;
    // New hours need a new "These hours are right", even if they come back to the confirmed ones.
    delete confirmedHighHoursRef.current[String(employeeId)];
    // Keep exactly what was typed: too many hours are marked and refused, never cut down.
    setHoursMap((prev) => ({
      ...prev,
      [String(employeeId)]: {
        ...prev[String(employeeId)],
        [field]: value,
        ...(prev[String(employeeId)]?.wage_rates?.length === 1 ? {
          wage_rates: prev[String(employeeId)].wage_rates!.map(rate => ({
            ...rate,
            [field === 'regular' ? 'regular_hours' : 'overtime_hours']: value,
          })),
        } : {}),
      },
    }));
  };

  const updateWageRateHours = (
    employeeId: number,
    index: number,
    field: 'regular_hours' | 'overtime_hours',
    value: number
  ) => {
    if (capturedSourceHoursLocked(payrollItems.find(item => item.employee_id === employeeId))) return;
    delete confirmedHighHoursRef.current[String(employeeId)];
    setHoursMap((prev) => {
      const current = prev[String(employeeId)];
      const wageRates = [...(current?.wage_rates || [])];
      if (!wageRates[index]) return prev;

      wageRates[index] = {
        ...wageRates[index],
        [field]: value,
      };

      return {
        ...prev,
        [String(employeeId)]: {
          regular: wageRates.reduce((sum, entry) => sum + toNumber(entry.regular_hours), 0),
          overtime: wageRates.reduce((sum, entry) => sum + toNumber(entry.overtime_hours), 0),
          wage_rates: wageRates,
        },
      };
    });
  };

  // One person's hours go back to what their paycheck has saved; everyone else's edits stay.
  const restoreSavedHours = (employeeId: number) => {
    const saved = buildHoursMap(payrollItems.filter(item => item.employee_id === employeeId), employees.filter(employee => employee.id === employeeId))[String(employeeId)];
    delete confirmedHighHoursRef.current[String(employeeId)];
    setHoursMap((prev) => {
      const next = { ...prev };
      if (saved) next[String(employeeId)] = saved;
      else delete next[String(employeeId)];
      return next;
    });
  };

  const updateSalaryOverride = (employeeId: number, value: number) => {
    setSalaryOverrideMap((prev) => ({ ...prev, [String(employeeId)]: Math.max(0, value) }));
  };

  const updateTip = (employeeId: number, amount: number, pool?: string) => {
    setTipsMap((prev) => {
      const existing = prev[String(employeeId)] || { amount: 0, pool: '' };
      const paidOut = toNumber(tipsPaidOutMapRef.current[String(employeeId)]);
      return { ...prev, [String(employeeId)]: { amount: Math.max(0, amount, paidOut), pool: pool ?? existing.pool } };
    });
  };

  const updateLoan = (employeeId: number, amount: number) => {
    setLoansMap((prev) => ({ ...prev, [String(employeeId)]: Math.max(0, amount) }));
  };

  const updateTipsPaidOut = (employeeId: number, amount: number) => {
    const paidOut = Math.max(0, amount);
    const key = String(employeeId);
    tipsPaidOutMapRef.current = { ...tipsPaidOutMapRef.current, [key]: paidOut };
    setTipsPaidOutMap((prev) => {
      const next = { ...prev, [key]: paidOut };
      tipsPaidOutMapRef.current = next;
      return next;
    });
    setTipsMap((prev) => {
      const existing = prev[key] || { amount: 0, pool: '' };
      if (toNumber(existing.amount) >= paidOut) return prev;
      return { ...prev, [key]: { ...existing, amount: paidOut } };
    });
  };

  const updatePayrollFieldDraft = (employeeId: number, fieldId: number, amount: number | null) => {
    const assignment = payrollFieldAssignments.find((candidate) => (
      candidate.employee_id === employeeId && candidate.payroll_field_definition_id === fieldId
    ));
    if (!assignment) return;

    const key = `${employeeId}:${fieldId}`;
    const excludesRecurring = payPeriod?.includes_recurring_items === false;
    const normalizedAmount = amount == null ? null : Math.max(0, amount);
    const defaultAmount = assignment.requested_amount ?? assignment.current_amount ?? assignment.suggested_amount ?? null;

    setPayrollFieldDrafts((previous) => {
      const current = previous[key];
      if (excludesRecurring && normalizedAmount == null && current?.mode !== 'override') return previous;
      if (current && payrollFieldAmountsEqual(current.amount, normalizedAmount)
        && !(current.mode === 'default' && excludesRecurring)) return previous;

      const returnedToDefault = !assignment.overridden
        && !excludesRecurring
        && payrollFieldAmountsEqual(normalizedAmount, defaultAmount);

      return {
        ...previous,
        [key]: returnedToDefault
          ? { mode: 'default', amount: defaultAmount }
          : { mode: 'override', amount: normalizedAmount, replace_request: true },
      };
    });
  };

  const resetPayrollFieldDraft = (employeeId: number, fieldId: number) => {
    const assignment = payrollFieldAssignments.find((candidate) => (
      candidate.employee_id === employeeId && candidate.payroll_field_definition_id === fieldId
    ));
    if (!assignment) return;

    const key = `${employeeId}:${fieldId}`;
    setPayrollFieldDrafts((previous) => ({
      ...previous,
      [key]: {
        mode: 'default',
        amount: assignment.amount_type === 'percentage'
          ? null
          : assignment.assigned_amount ?? assignment.default_amount ?? 0,
      },
    }));
  };


  const confirmHighHours = () => {
    const pending = pendingHighHoursRef.current;
    const prompt = highHoursPrompt;
    pendingHighHoursRef.current = null;
    setHighHoursPrompt(null);
    if (!pending || !prompt || pending.companyId !== companyId || pending.payRunId !== payRunId) return;
    prompt.forEach(({ employeeId, key }) => { confirmedHighHoursRef.current[String(employeeId)] = key; });
    void handleRunPayroll(pending.coverage, pending.entry);
  };

  const cancelHighHours = () => {
    pendingHighHoursRef.current = null;
    setHighHoursPrompt(null);
  };

  const requestSourceCoverage = (action: 'calculate' | 'refresh', refreshScope?: { includes_recurring_items: boolean; includes_base_salary: boolean }) => {
    pendingCoverageActionRef.current = { action, companyId, payRunId, generation: commitRouteGenerationRef.current, refreshScope };
    setSourceCoverageReason('');
    setSourceCoverageAcknowledged(false);
    setSourceCoverageOpen(true);
  };

  const handleRunPayroll = async (coverage?: CoverageAcknowledgement, entry?: { field: ExpectedEntries['fields'][number]; value: number }) => {
    if (processing || calculationInFlightRef.current) return;

    const entryFieldEmployeeId = entry?.field.employee_id;
    let calculationHours = hoursMap;
    let calculationSalaries = salaryOverrideMap;
    const calculationAdditionalIds = new Set(additionalEmployeeIds);
    if (entry) {
      const { field, value } = entry;
      calculationAdditionalIds.add(field.employee_id);
      setAdditionalEmployeeIds(calculationAdditionalIds);
      if (field.kind === 'owner_pay') {
        calculationSalaries = { ...salaryOverrideMap, [field.employee_id]: value };
        setSalaryOverrideMap(calculationSalaries);
      } else {
        const previous = hoursMap[String(field.employee_id)];
        const savedRows = previous?.wage_rates || field.saved_wage_rate_hours || [];
        const sameJob = savedRows.find(row => row.employee_wage_rate_id === field.employee_wage_rate_id);
        const rows = savedRows.filter(row => row.employee_wage_rate_id !== field.employee_wage_rate_id);
        rows.push({ employee_wage_rate_id: field.employee_wage_rate_id!, rate: Number(field.wage_rate), label: field.wage_rate_label || '', regular_hours: value, overtime_hours: 0,
          // Only the worked hours are typed here; time off on the same job, such as the client's vacation, stays.
          holiday_hours: Number(sameJob?.holiday_hours) || 0, pto_hours: Number(sameJob?.pto_hours) || 0 });
        calculationHours = { ...hoursMap, [field.employee_id]: { regular: rows.reduce((sum, row) => sum + Number(row.regular_hours || 0), 0), overtime: rows.reduce((sum, row) => sum + Number(row.overtime_hours || 0), 0), wage_rates: rows } };
        setHoursMap(calculationHours);
      }
    }
    if (savedImportReloadRequiredRef.current || !payPeriod) return;
    // The same rule the server refuses with (PayrollHoursLimit), named for each person.
    const hoursChecks = Object.entries(calculationHours).map(([employeeId, hoursEntry]) => {
      const item = payrollItems.find(candidate => candidate.employee_id === Number(employeeId));
      const employee = employees.find(candidate => candidate.id === Number(employeeId));
      const name = employee ? `${employee.first_name} ${employee.last_name}` : item?.employee_name || 'This employee';
      const sent = sentWorksheetHours(hoursEntry, employee, item, Number(employeeId) === entryFieldEmployeeId);
      const check = worksheetHoursCheck(sent, item, payPeriod.start_date, payPeriod.end_date);
      return { employeeId: Number(employeeId), name,
        // The saved holiday hours are paid too, so new ones ask again.
        key: worksheetHoursKey({ ...sent, holiday: Number(item?.holiday_hours) || 0 }, check.timeOff), ...check };
    });
    const refusedHours = hoursChecks.filter(check => check.problem);
    if (refusedHours.length) {
      setError(refusedHours.map(check => `${check.name}: ${check.problem}`).join(' '));
      return;
    }
    const unconfirmedHighHours = hoursChecks.filter(check => check.warning && confirmedHighHoursRef.current[String(check.employeeId)] !== check.key);
    if (unconfirmedHighHours.length) {
      pendingHighHoursRef.current = { coverage, entry, companyId, payRunId };
      setHighHoursPrompt(unconfirmedHighHours.map(({ employeeId, name, warning, key }) => ({ employeeId, name, message: warning!, key })));
      return;
    }
    // The server pays high hours only with a confirmation of exactly the hours it is sent.
    const confirmedHighHours = new Map(hoursChecks.filter(check => check.warning).map(check => [String(check.employeeId), check.timeOff]));
    if (needsSourceCoverageAcknowledgement(payPeriod) && !coverage) {
      requestSourceCoverage('calculate');
      return;
    }
    calculationInFlightRef.current = true;
    try {
      setProcessingAction('calculate');
      setProcessing(true);
      setError(null);
      setCalculationFailures([]);
      setCalculationNotice(null);
      setWorksheetRefreshWarning(null);

      const heldItem = payrollItems.find(item => !item.voided && worksheetPayBasisHold(item, employees.find(employee => employee.id === item.employee_id)));
      if (heldItem) {
        setError(worksheetPayBasisHold(heldItem, employees.find(employee => employee.id === heldItem.employee_id))!.reason);
        return;
      }
      const unavailableJob = payrollItems.filter(item => !item.voided && !(payPeriod.excluded_employee_ids || []).includes(item.employee_id))
        .map(item => ({ employee: employees.find(employee => employee.id === item.employee_id), item }))
        .map(({ employee, item }) => ({ employee, labels: unavailableSavedWageRateLabels(employee, item, payPeriod.run_purpose) }))
        .find(entry => entry.labels.length > 0);
      if (unavailableJob) {
        const name = unavailableJob.employee ? `${unavailableJob.employee.first_name} ${unavailableJob.employee.last_name}` : 'this employee';
        setError(`Saved hours for ${name} use an inactive or removed job (${unavailableJob.labels.join(', ')}). Restore or recreate that job in the employee’s pay setup, then reload this run before calculating. Saved payroll has not changed.`);
        return;
      }
      const selectedEmployeeIds = new Set([...(payPeriod.default_employee_ids || []), ...payrollItems.map(item => item.employee_id), ...calculationAdditionalIds]);
      if (!Array.isArray(payPeriod.default_employee_ids) && payPeriod.status === 'draft' && payrollItems.length === 0 && payPeriod.run_purpose === 'regular') {
        employees.forEach(employee => {
          if (!(payPeriod.excluded_employee_ids || []).includes(employee.id)) selectedEmployeeIds.add(employee.id);
        });
      }
      Object.entries(calculationHours).forEach(([employeeId, entry]) => {
        if (entry.regular > 0 || entry.overtime > 0) selectedEmployeeIds.add(Number(employeeId));
      });
      [calculationSalaries, bonusMap, tipsPaidOutMap].forEach(values => {
        Object.entries(values).forEach(([employeeId, amount]) => {
          if (toNumber(amount) > 0) selectedEmployeeIds.add(Number(employeeId));
        });
      });
      Object.entries(tipsMap).forEach(([employeeId, entry]) => {
        if (entry.amount > 0) selectedEmployeeIds.add(Number(employeeId));
      });
      const named_loan_payments: Record<string, Record<string, { mode: 'default' | 'override'; amount?: number }>> = {};
      Object.entries(namedLoanDrafts).forEach(([employeeId, drafts]) => {
        if (!selectedEmployeeIds.has(Number(employeeId))) return;
        named_loan_payments[employeeId] = {};
        Object.entries(drafts).forEach(([loanId, draft]) => {
          const option = namedLoanOptions.find(candidate => String(candidate.employee_id) === employeeId && String(candidate.loan_id) === loanId);
          if (draft.mode === 'override' && !option?.eligible && toNumber(draft.amount) > 0) {
            throw new Error(`The saved repayment for ${option?.name || 'this loan'} is no longer available. Choose no repayment or enter zero, then recalculate.`);
          }
          if (draft.mode === 'override' && option?.deduction_schedule === 'second_payday_of_month') {
            const maxTarget = Number(option.target ?? 0);
            if (maxTarget <= 0 && toNumber(draft.amount) > 0) {
              throw new Error(`${option.name} deducts on the second payday of each month; this payroll isn't one.`);
            }
            if (toNumber(draft.amount) > maxTarget + 0.0001) {
              throw new Error(`${option.name}: at most ${formatCurrency(maxTarget)} can be taken this payday.`);
            }
          }
          if (draft.mode === 'override' && draft.amount == null) throw new Error('Enter the linked loan repayment amount, or choose the scheduled default.');
          named_loan_payments[employeeId][loanId] = draft.mode === 'override' ? { mode: 'override', amount: draft.amount ?? 0 } : { mode: 'default' };
        });
      });

      // Build hours payload
      const hours: Record<string, { regular?: number; overtime?: number; wage_rates?: PayrollItemWageRateHours[] }> = {};
      Object.entries(calculationHours).forEach(([empId, entry]) => {
        const employeeId = Number(empId);
        if (!selectedEmployeeIds.has(employeeId)) return;
        const savedItem = payrollItemByEmployeeId.get(employeeId);
        // A worksheet template can show empty job buckets for saved aggregate
        // hours. Leave those inputs in place unless the operator edits them.
        if (savedItem && entry.wage_rates?.length && !savedItem.wage_rate_hours?.length && employeeId !== entryFieldEmployeeId
          && hoursRecordsEqual({ [empId]: entry }, { [empId]: calculatedHoursMap[empId] })) return;
        hours[empId] = sentWorksheetHours(entry, employees.find(employee => employee.id === employeeId), savedItem, employeeId === entryFieldEmployeeId);
      });
      // Without job hours, the paycheck's saved holiday hours are paid beside the typed ones, so the confirmation names them.
      const high_hours_confirmations = Object.fromEntries(Object.entries(hours).filter(([empId]) => confirmedHighHours.has(empId)).map(([empId, sent]) => (
        [empId, { ...sent, ...(sent.wage_rates ? {} : { holiday: Number(payrollItemByEmployeeId.get(Number(empId))?.holiday_hours) || 0 }), time_off: confirmedHighHours.get(empId) }]
      )));

      // Build salary overrides payload for variable salary employees.
      // Send zeroes too so clearing a variable salary amount removes stale overrides.
      const includedEmployeeIds = new Set([
        ...payrollItems.map((pi) => pi.employee_id),
        ...calculationAdditionalIds,
      ]);
      const salary_overrides: Record<string, number> = {};
      const missingVariableSalaryEmployees: string[] = [];
      employees.forEach((employee) => {
        if (employee.employment_type === 'salary' && employee.salary_type === 'variable') {
          const amount = Math.max(0, toNumber(calculationSalaries[String(employee.id)]));
          if (!includedEmployeeIds.has(employee.id) && amount <= 0) return;
          salary_overrides[String(employee.id)] = amount;
          if (amount <= 0 && payPeriod.includes_base_salary !== false) {
            missingVariableSalaryEmployees.push(`${employee.first_name} ${employee.last_name}`);
          }
        }
      });

      if (missingVariableSalaryEmployees.length > 0) {
        setError(`Enter period pay before recalculating for variable salary employee(s): ${missingVariableSalaryEmployees.join(', ')}`);
        return;
      }

      // Build tips payload. Tips paid out are already in the employee's hands,
      // but they are still taxable tips, so the reported-tip amount must be at
      // least the paid-out offset.
      const tips: Record<string, { amount: number; pool: string }> = {};
      const tips_paid_out: Record<string, number> = {};
      Object.entries(tipsPaidOutMap).forEach(([empId, amount]) => {
        tips_paid_out[empId] = Math.max(0, toNumber(amount));
      });
      new Set([...Object.keys(tipsMap), ...Object.keys(tips_paid_out)]).forEach((empId) => {
        const data = tipsMap[empId];
        const amount = Math.max(0, toNumber(data?.amount), toNumber(tips_paid_out[empId]));
        if (amount > 0 || data) {
          tips[empId] = { amount, pool: data?.pool || '' };
        }
      });

      // Build loan deductions payload
      const loan_deductions: Record<string, number> = {};
      Object.entries(loansMap).forEach(([empId, amount]) => {
        loan_deductions[empId] = Math.max(0, toNumber(amount));
      });

      const payroll_field_inputs: Record<string, Record<string, { mode: 'default' | 'override'; amount?: number; replace_request?: boolean }>> = {};
      payrollFieldAssignments.forEach((assignment) => {
        const field = worksheetPayrollFields.find((candidate) => candidate.id === assignment.payroll_field_definition_id);
        const isLoanField = field?.category === 'loan' && field.tax_treatment === 'post_tax_deduction';
        if (!assignment.editable && !isLoanField) return;
        const key = `${assignment.employee_id}:${assignment.payroll_field_definition_id}`;
        const draft = payrollFieldDrafts[key] || { mode: 'default' as const, amount: null };
        if (draft.mode === 'override' && draft.amount == null) {
          const fieldName = worksheetPayrollFields.find(
            (field) => field.id === assignment.payroll_field_definition_id,
          )?.name || 'payroll field';
          const employee = employees.find((candidate) => candidate.id === assignment.employee_id);
          const employeeName = employee
            ? `${employee.first_name} ${employee.last_name}`
            : `employee #${assignment.employee_id}`;
          throw new Error(
            `Enter an amount for ${fieldName} for ${employeeName}, or use the employee default.`,
          );
        }

        payroll_field_inputs[String(assignment.employee_id)] ||= {};
        payroll_field_inputs[String(assignment.employee_id)][String(assignment.payroll_field_definition_id)] = draft.mode === 'override'
          ? { mode: 'override', amount: Math.max(0, toNumber(draft.amount)), ...(draft.replace_request ? { replace_request: true } : {}) }
          : { mode: 'default' };
      });

      // Include any manually-added employees who were missing from the import
      const employee_ids = [...selectedEmployeeIds];
      if (employee_ids.length === 0) throw new Error('Enter pay or add an employee before calculating this payroll.');
      const selectedRecords = <T,>(values: Record<string, T>) => Object.fromEntries(Object.entries(values).filter(([employeeId]) => selectedEmployeeIds.has(Number(employeeId))));

      // The calculation carries the worksheet itself; it only needs the draft
      // versions this tab saw, after any autosave already in flight.
      const submittedDraftPayload = worksheetDraftPayload;
      await worksheetDraft.flush();
      const response = await payPeriodsApi.runPayroll(payPeriod.id, {
        ...worksheetDraft.expectedVersions(),
        ...coverage,
        hours,
        ...(Object.keys(high_hours_confirmations).length > 0 ? { high_hours_confirmations } : {}),
        ...(Object.keys(bonusEdits).length > 0 ? { bonuses: selectedRecords(bonusEdits) } : {}),
        ...(Object.keys(salary_overrides).length > 0 ? { salary_overrides: selectedRecords(salary_overrides) } : {}),
        ...(Object.keys(tips).length > 0 ? { tips: selectedRecords(tips) } : {}),
        ...(Object.keys(tips_paid_out).length > 0 ? { tips_paid_out: selectedRecords(tips_paid_out) } : {}),
        ...(Object.keys(loan_deductions).length > 0 ? { loan_deductions: selectedRecords(loan_deductions) } : {}),
        ...(Object.keys(payroll_field_inputs).length > 0 ? { payroll_field_inputs: selectedRecords(payroll_field_inputs) } : {}),
        employee_ids,
        named_loan_payments,
      });
      // Calculated: the next high hours are asked about again.
      confirmedHighHoursRef.current = {};
      setPayPeriod(response.pay_period);
      invalidateAireSource();
      setPayrollItems(response.pay_period.payroll_items || []);
      setHoursMap(buildHoursMap(response.pay_period.payroll_items || [], employees));
      syncDerivedPayrollState(response.pay_period.payroll_items || []);
      setSalaryOverrideMap((previous) => ({ ...previous, ...salary_overrides }));
      const failedEmployeeIds = new Set(response.results.errors.map((failure) => String(failure.employee_id)));
      const failedBonuses = Object.fromEntries(Object.entries(bonusEdits).filter(([employeeId]) => failedEmployeeIds.has(employeeId)));
      setBonusEdits(failedBonuses);
      setBonusMap((previous) => ({ ...previous, ...failedBonuses }));
      setHoursMap((previous) => ({ ...previous, ...Object.fromEntries(Object.entries(calculationHours).filter(([employeeId]) => failedEmployeeIds.has(employeeId))) }));
      setAdditionalEmployeeIds(new Set([...calculationAdditionalIds].filter((employeeId) => failedEmployeeIds.has(String(employeeId)))));
      await payPeriodsApi.payrollFieldInputs(payPeriod.id)
        .then((updatedPayrollFieldResponse) => {
          syncPayrollFieldInputs(updatedPayrollFieldResponse.payroll_field_inputs);
          setNamedLoanDrafts(previous => ({
            ...previous,
            ...Object.fromEntries(Object.entries(namedLoanDrafts).filter(([employeeId]) => failedEmployeeIds.has(employeeId))),
          }));
        })
        .catch((refreshError) => {
          console.warn('Payroll ran successfully, but the payroll field worksheet could not be refreshed.', refreshError);
          setWorksheetRefreshWarning('The calculation returned, but payroll fields could not refresh. Reload the page before reviewing or editing the worksheet.');
        });

      // After the rebuilt worksheet and payroll fields: failed rows' saved
      // tips, loans and payroll fields come back from the retained draft, then
      // any newer submitted edits (not yet autosaved) overlay on top.
      restoreWorksheetDraft(response.pay_period);
      if (failedEmployeeIds.size > 0) {
        const failedSubmittedPayload: PayRunWorksheetDraftPayload = {
          employees: Object.fromEntries(
            Object.entries(submittedDraftPayload.employees).filter(([employeeId]) => failedEmployeeIds.has(employeeId)),
          ),
          additional_employee_ids: submittedDraftPayload.additional_employee_ids.filter((employeeId) => failedEmployeeIds.has(String(employeeId))),
        };
        applyWorksheetOverlay(failedSubmittedPayload);
      }
      // An employee added for a failed row may not have autosaved before the
      // calculation; keep it on screen so it saves with the next autosave.
      const failedAdditionalIds = [...calculationAdditionalIds].filter((employeeId) => failedEmployeeIds.has(String(employeeId)));
      if (failedAdditionalIds.length) setAdditionalEmployeeIds((previous) => new Set([...previous, ...failedAdditionalIds]));
      setCalculationFailures(response.results.errors);
      if (response.results.errors.length > 0) {
        setError(`Calculated ${response.results.success.length} employees. ${response.results.errors.length} ${response.results.errors.length === 1 ? 'employee needs' : 'employees need'} attention before approval.`);
      } else {
        setCalculationNotice(`Payroll calculated for ${response.results.success.length} ${response.results.success.length === 1 ? 'employee' : 'employees'}${response.results.skipped.length ? `; ${response.results.skipped.length} skipped` : ''}. Review the results before approval.`);
      }
    } catch (err) {
      if (apiErrorCode(err) === 'hours_source_canceled') {
        confirmedHighHoursRef.current = {};
        setCalculationNotice(SOURCE_CANCELED_NOTICE);
      } else {
        const draftConflict = worksheetDraftConflict(err);
        if (draftConflict) worksheetDraft.reportConflict(draftConflict);
        setError(err instanceof Error ? err.message : 'Failed to run payroll');
      }
    } finally {
      calculationInFlightRef.current = false;
      setProcessing(false);
      setProcessingAction(null);
    }
  };

  const handleRefreshSetup = async (
    refreshScope = { includes_recurring_items: refreshRecurring, includes_base_salary: refreshBaseSalary },
    coverage?: CoverageAcknowledgement,
  ) => {
    if (savedImportReloadRequiredRef.current || !payPeriod || payPeriod.id !== payRunId || processing || refreshInFlightRouteRef.current !== null) return;
    if (worksheetDraft.pending) { setRefreshSetupOpen(false); setWorksheetDraftGuard('Refresh setup'); return; }
    if (payrollItems.length > 0 && needsSourceCoverageAcknowledgement(payPeriod) && !coverage) {
      requestSourceCoverage('refresh', refreshScope);
      return;
    }
    const scope = { companyId, payRunId, generation: commitRouteGenerationRef.current };
    const isCurrentRoute = () => scope.companyId === activePageScopeRef.current.companyId &&
      scope.payRunId === activePageScopeRef.current.payRunId && scope.generation === commitRouteGenerationRef.current;
    refreshInFlightRouteRef.current = scope.generation;
    setProcessingAction('refresh');
    setProcessing(true);
    setError(null);
    setCalculationFailures([]);
    setCalculationNotice(null);
    try {
      const response = await payPeriodsApi.refreshSetup(payPeriod.id, { ...refreshScope, ...coverage });
      if (!isCurrentRoute()) return;
      setRefreshSetupOpen(false);
      const reloaded = await loadPayPeriod(scope.payRunId, true);
      if (!isCurrentRoute()) return;
      if (reloaded === 'superseded') return;
      if (reloaded === 'failed') {
        setPayPeriod(null);
        setPayrollItems([]);
        setError('Setup changed, but the updated payroll could not load. Your inputs are retained. Try again before reviewing or committing payroll.');
        return;
      }
      setCalculationFailures(response.results.errors);
      const failureCount = response.results.errors.length;
      if (failureCount > 0) {
        setError(`${failureCount} ${failureCount === 1 ? 'employee needs' : 'employees need'} attention after refreshing setup.`);
      } else {
        setCalculationNotice('Current setup applied to the saved employees and inputs. Review the recalculated payroll and obtain approval again.');
      }
    } catch (err) {
      if (isCurrentRoute() && isWorksheetDraftPending(err)) {
        setRefreshSetupOpen(false);
        setWorksheetDraftGuard('Refresh setup');
      } else if (isCurrentRoute()) setError(err instanceof Error ? err.message : 'Unable to refresh payroll setup.');
    } finally {
      if (isCurrentRoute()) {
        refreshInFlightRouteRef.current = null;
        setProcessing(false);
        setProcessingAction(null);
      }
    }
  };

  const handleAdoptConfirmedWorkweek = async (): Promise<void> => {
    if (!payPeriod) return;

    try {
      setAdoptingConfirmedWorkweek(true);
      setError(null);
      const response = await payPeriodsApi.adoptConfirmedWorkweek(payPeriod.id);
      setPayPeriod(response.pay_period);
      notify({ tone: 'success', message: 'Confirmed workweek applied to this pay run.' });
    } catch (err) {
      setError(err instanceof ApiError ? err.message : 'Failed to use the confirmed workweek');
    } finally {
      setAdoptingConfirmedWorkweek(false);
    }
  };

  const handleApprove = async () => {
    if (savedImportReloadRequiredRef.current || !payPeriod) return;
    if (worksheetDraft.pending) { setWorksheetDraftGuard('Approval'); return; }
    const heldItem = payrollItems.find(item => !item.voided && worksheetPayBasisHold(item, employees.find(employee => employee.id === item.employee_id)));
    if (heldItem) { setError(worksheetPayBasisHold(heldItem, employees.find(employee => employee.id === heldItem.employee_id))!.reason); return; }
    try {
      setProcessingAction('approve');
      setProcessing(true);
      setError(null);
      const response = await payPeriodsApi.approve(payPeriod.id);
      setPayPeriod(response.pay_period);
      notify({ tone: 'success', message: response.pay_period.client_payroll_approval_required && response.pay_period.payroll_review?.published_at
        ? 'Payroll approved. Sent to the client for approval.'
        : 'Payroll approved.' });
    } catch (err) {
      if (isWorksheetDraftPending(err)) { setWorksheetDraftGuard('Approval'); return; }
      setError(err instanceof Error ? err.message : 'Failed to approve');
      setDocumentBlockedEmployees(documentBlockedEmployeesFrom(err));
    } finally {
      setProcessing(false);
      setProcessingAction(null);
    }
  };

  const openClientApproval = async (): Promise<void> => {
    if (!payPeriod) return;
    setClientApprovalLoading(true);
    setError(null);
    try {
      const response = await payPeriodsApi.clientReview(payPeriod.id);
      setClientApprovers(response.authorized_client_approvers);
      setClientApproverId(response.authorized_client_approvers[0]?.id.toString() || '');
      setClientApprovalEvidence('');
      setClientApprovalNotes('');
      setClientApprovalConfirmed(false);
      setClientApprovalOpen(true);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load client approval');
    } finally {
      setClientApprovalLoading(false);
    }
  };

  useClientApprovalWatch({
    payPeriod, companyId, enabled: active && payPeriod?.id === payRunId,
    paused: loading || processing || clientApprovalOpen || clientApprovalLoading || clientOverrideOpen || unapproveAction !== null || savedImportReloadRequired,
    reload: async () => await loadPayPeriod(payRunId, true, true) === 'loaded' ? payPeriodRef.current : null,
    onAnswer: review => {
      if (hasOpenChangeRequest(review)) notify({ tone: 'info', message: 'The client asked for changes.' });
      else if (review.status === 'approved') {
        notify({ tone: 'success', message: review.approval_method === 'cornerstone_override' ? 'Your firm approved for the client.' : 'Client approved.' });
      }
    },
  });

  const sendClientApproval = useOptionalStepUpRequest((token: string, periodId: number, data: object) =>
    sendPayrollApprovalRequest(token, companyId, `/admin/pay_periods/${periodId}/record_client_approval`, 'POST', data));

  const recordClientApproval = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!payPeriod?.payroll_review || !clientApproverId) return;
    setClientApprovalLoading(true);
    setError(null);
    try {
      const response = await sendClientApproval(payPeriod.id, {
        client_approver_id: Number(clientApproverId),
        revision_id: payPeriod.payroll_review.id,
        acknowledgement: clientApprovalConfirmed ? payPeriod.payroll_review.acknowledgement : '',
        evidence_reference: clientApprovalEvidence.trim(),
        notes: clientApprovalNotes.trim() || undefined,
      });
      const result = await response.json().catch(() => null);
      if (!response.ok && result?.code === 'payroll_time_changed') notifyPayrollSourceFreshness();
      if (!response.ok) throw new Error(stepUpErrorMessage(result, 'Failed to record client approval'));
      setPayPeriod(current => current?.id === payPeriod.id && current.payroll_review?.id === payPeriod.payroll_review?.id
        ? { ...current, payroll_review: result.payroll_review } : current);
      setClientApprovalOpen(false);
      notify({ tone: 'success', message: 'Client approval recorded.' });
    } catch (err) {
      if (!isReverificationCancelledError(err)) setError(err instanceof Error ? err.message : 'Failed to record client approval');
    } finally {
      setClientApprovalLoading(false);
    }
  };

  // "Unapprove to make changes" passes the revision it acts on.
  const handleUnapprove = (changeRequestRevisionId?: number): void => {
    if (!payPeriod) return;
    const review = payPeriod.payroll_review;
    const openedReview = reviewState(review);
    const scope = { companyId, payRunId, generation: commitRouteGenerationRef.current };
    const isCurrentRoute = (): boolean => scope.companyId === activePageScopeRef.current.companyId &&
      scope.payRunId === activePageScopeRef.current.payRunId && scope.generation === commitRouteGenerationRef.current;
    const clientReviewWarning = payPeriod.client_payroll_approval_required && review?.published_at
      ? " This withdraws the client's review and any approval."
      : '';
    // The client's own words are the reason only when this answers their open request.
    const initialReason = changeRequestRevisionId != null && review?.id === changeRequestRevisionId && review.status === 'changes_requested'
      ? Array.from(review.change_request_note?.trim() ?? '').slice(0, 1000).join('').trim()
      : '';
    setUnapproveAction({
      title: 'Take back approval?',
      description: 'This returns payroll to Calculated so you can make changes. You must approve it again.' + clientReviewWarning,
      actionLabel: 'Take back approval',
      focusFallback: () => document.querySelector<HTMLElement>('summary[aria-label="More payroll actions"]'),
      initialReason,
      minLength: 10,
      maxLength: 1000,
      submit: async (reason) => {
        // The page keeps refreshing behind this window, so check again what it was opened for.
        const current = payPeriodRef.current;
        if (!isCurrentRoute()) return;
        if (savedImportReloadRequiredRef.current) throw new Error('Close this window and reload the saved payroll first.');
        if (processingRef.current || commitInFlightRef.current || refreshInFlightRouteRef.current !== null) throw new Error('This payroll is busy with another change. Wait for it to finish, then try again.');
        if (current?.id !== payPeriod.id || current.status !== 'approved' || current.correction_status === 'voided') {
          throw new Error('This payroll changed while this window was open. Close it and check where the payroll stands.');
        }
        if (reviewState(current.payroll_review) !== openedReview) {
          throw new Error("The client's review changed while this window was open. Close it, read the review, then try again if you still need to.");
        }
        unapproveInFlightRef.current = true;
        try {
          setProcessingAction('unapprove');
          setProcessing(true);
          setError(null);
          const response = changeRequestRevisionId
            ? await payPeriodsApi.unapprove(payPeriod.id, reason, changeRequestRevisionId)
            : await payPeriodsApi.unapprove(payPeriod.id, reason);
          if (!isCurrentRoute()) return;
          setPayPeriod(response.pay_period);
          restoreWorksheetDraft(response.pay_period);
          notify({ tone: 'success', message: 'Payroll returned to Calculated. Make your changes, then approve it again.' });
        } catch (err) {
          if (!isCurrentRoute()) return;
          if (apiErrorCode(err) === 'change_request_not_open') await loadPayPeriod(payPeriod.id, true);
          throw err;
        } finally {
          if (isCurrentRoute()) {
            unapproveInFlightRef.current = false;
            setProcessing(false);
            setProcessingAction(null);
          }
        }
      },
    });
  };

  useEffect(() => {
    commitRouteGenerationRef.current += 1;
    return () => { commitRouteGenerationRef.current += 1; };
  }, [companyId, payRunId]);

  // Another company or pay run: no confirmation or open hours question carries over.
  useEffect(() => {
    confirmedHighHoursRef.current = {};
    pendingHighHoursRef.current = null;
    setHighHoursPrompt(null);
    setUnapproveAction(null);
    // Its late answer is ignored, so it can't free this page's buttons itself.
    if (unapproveInFlightRef.current) {
      unapproveInFlightRef.current = false;
      setProcessing(false);
      setProcessingAction(null);
    }
  }, [companyId, payRunId]);

  useEffect(() => {
    if (payPeriod?.status !== 'approved' || payPeriod.correction_status === 'voided') {
      setCommitPeriodId(null);
      setSourceFreshness(null);
    }
  }, [payPeriod?.id, payPeriod?.status, payPeriod?.correction_status]);

  const handleCommit = async (confirmedPeriodId: number, snapshot: PayrollCommitSnapshot) => {
    if (sourceHold) throw new Error(sourceHold);
    if (processing || commitInFlightRef.current) throw new Error('This payroll is already being committed. Wait for it to finish.');
    if (savedImportReloadRequiredRef.current || !payPeriod || payPeriod.id !== payRunId || confirmedPeriodId !== payRunId || commitPeriodId !== confirmedPeriodId ||
        payPeriod.status !== 'approved' || payPeriod.correction_status === 'voided') {
      throw new Error('This pay run changed. Close this dialog and reopen the current run before committing.');
    }
    commitInFlightRef.current = true;
    const currentRouteGeneration = commitRouteGenerationRef.current;
    const isCurrentRoute = () => currentRouteGeneration === commitRouteGenerationRef.current;
    setProcessingAction('commit');
    setProcessing(true);
    setError(null);
    try {
      const response = await payPeriodsApi.commit(confirmedPeriodId, snapshot);
      if (!isCurrentRoute()) return;
      setCommitPeriodId(null);
      setPayPeriod(response.pay_period);
      // The employee search also filters Paychecks, which has no search box of
      // its own, so a name typed before committing would hide every check there.
      setSearchTerm('');
      notify({ tone: 'success', message: 'Payroll committed. This pay run is now final.' });
      await loadPayPeriod(confirmedPeriodId, true);
    } catch (err) {
      if (isCurrentRoute() && isWorksheetDraftPending(err)) {
        setCommitPeriodId(null);
        setWorksheetDraftGuard('Commit');
        return;
      }
      if (isCurrentRoute()) throw err;
    } finally {
      commitInFlightRef.current = false;
      setProcessing(false);
      setProcessingAction(null);
    }
  };

  const handleDiscardWorksheetDraft = async () => {
    if (!payPeriod) return;
    if (await worksheetDraft.discard()) {
      setWorksheetDraftGuard(null);
      await loadPayPeriod(payPeriod.id, true);
    }
  };

  const reloadWorksheetDraft = () => {
    if (payPeriod) void loadPayPeriod(payPeriod.id, true);
  };

  const openPayDateCorrection = () => {
    if (!payPeriod) return;
    setPayDateCorrectionDate(payPeriod.pay_date);
    setPayDateCorrectionReason('');
    setPayDateCorrectionOpen(true);
  };

  const handleCorrectPayDate = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!payPeriod) return;

    if (!payDateCorrectionDate) {
      setError('Pay date is required');
      return;
    }

    if (payDateCorrectionDate < payPeriod.end_date) {
      setError('Pay date must be on or after end date');
      return;
    }

    if (!payDateCorrectionReason.trim()) {
      setError('A reason is required to correct a committed pay date');
      return;
    }

    try {
      setPayDateCorrectionSubmitting(true);
      setError(null);
      const response = await payPeriodsApi.correctPayDate(payPeriod.id, {
        pay_date: payDateCorrectionDate,
        reason: payDateCorrectionReason.trim(),
      });
      setPayPeriod(response.pay_period);
      setPayDateCorrectionOpen(false);
      setPayDateCorrectionReason('');
      notify({ tone: 'success', message: `Pay date corrected to ${formatDate(response.pay_period.pay_date)}.` });
      await loadPayPeriod(payPeriod.id, true);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to correct pay date');
    } finally {
      setPayDateCorrectionSubmitting(false);
    }
  };

  const reloadSavedSourceImport = async (): Promise<boolean> => {
    const scope = { companyId, payRunId, generation: commitRouteGenerationRef.current };
    const isCurrentRoute = () => scope.companyId === activePageScopeRef.current.companyId &&
      scope.payRunId === activePageScopeRef.current.payRunId && scope.generation === commitRouteGenerationRef.current;
    if (!isCurrentRoute() || !payPeriod || payPeriod.id !== payRunId) return false;
    savedImportReloadRequiredRef.current = true;
    setSavedImportReloadRequired(true);
    setCalculationNotice(null);
    const result = await loadPayPeriod(scope.payRunId, true);
    if (!isCurrentRoute()) return false;
    if (result === 'failed') {
      setError(SAVED_RELOAD_FAILED);
    }
    return result === 'loaded' || (result === 'superseded' && !savedImportReloadRequiredRef.current);
  };

  const handleImportComplete = (updatedPayPeriod: PayPeriod & { payroll_items?: PayrollItem[] }) => {
    // Import endpoints return the newly calculated rows but not every field
    // from the canonical pay-run response. Preserve the current run context
    // (notably the base-salary intent) and then refresh the full record.
    setPayPeriod((current) => current ? { ...current, ...updatedPayPeriod } : updatedPayPeriod);
    setPayrollItems(updatedPayPeriod.payroll_items || []);
    setHoursMap(buildHoursMap(updatedPayPeriod.payroll_items || [], employees));
    syncDerivedPayrollState(updatedPayPeriod.payroll_items || []);
    setAdditionalEmployeeIds(new Set());
    restoreWorksheetDraft(updatedPayPeriod);
    void loadPayPeriod(updatedPayPeriod.id, true);
  };

  const worksheetHoursOf = (item: PayrollItem): Record<string, HoursEntry> => {
    const key = String(item.employee_id);
    return { [key]: buildHoursMap([item], employees)[key] };
  };

  const handlePayrollItemSaved = (updated: PayrollItem) => {
    setPayrollItems(previous => previous.some(item => item.id === updated.id)
      ? previous.map(item => (item.id === updated.id ? updated : item))
      : [...previous, updated]);
    // The worksheet would otherwise calculate from the hours it had before this save.
    setHoursMap(previous => ({ ...previous, ...worksheetHoursOf(updated) }));
    // The whole worksheet has to load: without its loans and fields, the next
    // calculation would leave them out.
    if (payPeriod) void loadPayPeriod(payPeriod.id, true, false, undefined, true).then(result => {
      if (result !== 'failed') return;
      savedImportReloadRequiredRef.current = true;
      setSavedImportReloadRequired(true);
      setError(SAVED_RELOAD_FAILED);
    });
  };

  const handlePayrollItemApplied = (updated?: PayrollItem) => {
    if (!updated) return;

    setPayrollItems((prev) => {
      const exists = prev.some((item) => item.id === updated.id);
      return exists
        ? prev.map((item) => (item.id === updated.id ? { ...item, ...updated } : item))
        : [...prev, updated];
    });
    setHoursMap(prev => ({ ...prev, ...worksheetHoursOf(updated) }));
    // The apply bumped the worksheet revision and may have cleared draft
    // hours (payroll.firm_ops); reload so autosave and Calculate stay current,
    // preserving only genuinely unsaved local edits (including edits typed
    // while the reload is in flight) without overwriting newer remote drafts.
    if (payPeriod?.worksheet_draft_enabled) {
      const targetPeriodId = payPeriod.id;
      const updatedEmployeeKey = String(updated.employee_id);
      void (async () => {
        await worksheetDraft.flush();
        const baseline = worksheetDraft.getLastSavedPayload();
        await loadPayPeriod(targetPeriodId, true, false, {
          baseline,
          omitHoursForEmployeeId: updatedEmployeeKey,
          conflictMessage: 'Another operator changed some of the same worksheet fields while your timecard applied. Reload saved values before editing again.',
        });
      })();
    }
  };

  useEffect(() => {
    if (loading || !payPeriod?.id || !['#time-tracking-sync', '#expected-payroll-entries', '#payroll-ineligible-workers', '#payroll-blockers', '#payroll-loan-inputs', '#payroll-commit', '#payroll-client-review', '#payroll-feedback', '#payroll-results'].includes(location.hash)) return;
    const target = document.getElementById(location.hash.slice(1));
    for (let parent = target; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
    target?.scrollIntoView?.({ block: 'start' });
    target?.focus({ preventScroll: true });
  }, [loading, payPeriod?.id, location.hash, location.pathname]);

  const correctionRouteGeneration = commitRouteGenerationRef.current;

  const handleRestoreEmployee = async (employeeId: number, source: AddBackSource = 'expected_entries'): Promise<AddBackResult | undefined> => {
    if (!payPeriod || payPeriod.id !== payRunId || processing || savedImportReloadRequiredRef.current || refreshInFlightRouteRef.current !== null) return;
    setAddBack(null);
    const scope = { companyId, payRunId, generation: commitRouteGenerationRef.current };
    const isCurrentRoute = () => scope.companyId === activePageScopeRef.current.companyId &&
      scope.payRunId === activePageScopeRef.current.payRunId && scope.generation === commitRouteGenerationRef.current;
    refreshInFlightRouteRef.current = scope.generation;
    setProcessingAction('restore');
    setProcessing(true);
    try {
      const { add_back: result } = await payPeriodsApi.restoreEmployee(payRunId, employeeId);
      if (!isCurrentRoute()) return;
      // Shown even if the reload below fails, so what wasn't brought back is never lost.
      if (result) setAddBack({ payRunId, source, result });
      const reload = await loadPayPeriod(payRunId, true, true);
      if (!isCurrentRoute() || reload === 'superseded') return result;
      if (reload === 'failed') throw new Error('Employee added back, but the run could not reload. Try Add back again to refresh it.');
      return result;
    } finally {
      if (isCurrentRoute()) {
        refreshInFlightRouteRef.current = null;
        setProcessing(false);
        setProcessingAction(null);
      }
    }
  };

  const addBackNotice: AddBackNoticeState | null = addBack?.payRunId === payRunId ? {
    source: addBack.source, result: addBack.result,
    hoursEntered: payrollItems.some(item => item.employee_id === addBack.result.employee_id &&
      (toNumber(item.salary_override) > 0 || [item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours].some(hours => toNumber(hours) > 0)))
  } : null;

  if (loading) {
    return { status: 'loading' as const, fallback: <WorkspaceLoader label="Loading payroll processing tools" minHeightClassName="min-h-[24rem]" /> };
  }

  if (!payPeriod) {
    return { status: 'missing' as const, fallback: (
      <div className="rounded-2xl border border-danger-200 bg-danger-50 p-6" role="alert">
        <p className="font-semibold text-danger-800">Pay period not found</p>
        {error && <p className="mt-1 text-sm text-danger-700">{error}</p>}
        {payRunId > 0 && (
          <Button className="mt-4" variant="outline" onClick={() => void loadPayPeriod(payRunId)}>Try again</Button>
        )}
      </div>
    ) };
  }

  const isDraft = payPeriod.status === 'draft';
  const isCalculated = payPeriod.status === 'calculated';
  const isApproved = payPeriod.status === 'approved';
  const isCommitted = payPeriod.status === 'committed';
  const isVoided = payPeriod.correction_status === 'voided';
  const isCorrection = payPeriod.correction_status === 'correction';
  const payableItems = payrollItems.filter((item) => !item.voided && toNumber(item.net_pay) > 0);
  const paperCheckCount = payableItems.filter((item) => item.effective_payment_delivery_method !== 'direct_deposit').length;
  const directDepositCount = payableItems.filter((item) => item.effective_payment_delivery_method === 'direct_deposit').length;
  const statusConfig = payPeriodStatusConfig[payPeriod.status];

  const canEditPayPeriod = !isCommitted && !isVoided && !savedImportReloadRequired;
  const enabledIntakeAdapters = canEditPayPeriod
    ? intakeAdaptersForPayPeriod(payPeriod.payroll_intake_adapters, payPeriod.payroll_intake_source_types)
    : [];
  const reviewedHoursAdapter = enabledIntakeAdapters.find((adapter) => adapter.key === activeImportDescriptorKey && adapter.tracks_reviewed_hours)
    || enabledIntakeAdapters.find((adapter) => adapter.tracks_reviewed_hours)
    || null;
  const activeIntakeAdapter = enabledIntakeAdapters.find((adapter) => adapter.key === activeImportDescriptorKey)
    || enabledIntakeAdapters.find((adapter) => !adapter.tracks_reviewed_hours)
    || null;
  const canImportMosa = Boolean(reviewedHoursAdapter);
  const canImportSpikeIntake = enabledIntakeAdapters.some((adapter) => !adapter.tracks_reviewed_hours);
  const openIntakeAdapter = (adapterKey: string) => {
    const adapter = enabledIntakeAdapters.find((candidate) => candidate.key === adapterKey);
    setActiveImportDescriptorKey(adapterKey);
    if (adapter?.key === 'mosa_revel' && canUsePayRunClientFiles(payPeriod) && !financialActionsHeld) {
      setRevelSourceChoice({ run: `${companyId}:${payRunId}`, applied: false });
    } else if (adapter?.tracks_reviewed_hours) setImportModalOpen(true);
    else setPayrollIntakeImportOpen(true);
  };
  const activeTimeTrackingSources = payPeriod.time_tracking?.active_source_types || [];
  const canImportTimeTracking = isDraft && canEditPayPeriod && activeTimeTrackingSources.length > 0;
  const canLinkAireRecord = isCommitted && !isVoided && ((payPeriod.time_tracking?.active_source_capabilities || []).includes('finalized_batch_v2') || activeTimeTrackingSources.includes('aire_services'));
  const linkedAireRecords = payPeriod.time_tracking?.linked_aire_records || [];
  const finalizedAireBatchId = payPeriod.time_tracking?.aire_calendar?.finalized_batch?.payroll_batch_id;
  const currentAireRecord = finalizedAireBatchId
    ? linkedAireRecords.find((record) => record.external_batch_id === finalizedAireBatchId) || null
    : linkedAireRecords[0] || null;

  // Summaries
  const reportablePayrollItems = payrollItems.filter(i => i.payroll_included !== false);
  // Committed history may predate captured earning evidence. Only explicit
  // server holds apply there; worksheet fallbacks still protect editable runs.
  const hasCorrectionPayBasisHold = reportablePayrollItems.some((item): boolean => isCommitted
    ? Boolean(item.correction_pay_basis_hold)
    : Boolean(worksheetPayBasisHold(item, employees.find((employee): boolean => employee.id === item.employee_id))));
  const correctionCalculationHeld = !isCommitted && hasCorrectionPayBasisHold;
  const financialActionsHeld = correctionCalculationHeld || savedImportReloadRequired;
  const revelSourceChoiceOpen = revelSourceChoice?.run === `${companyId}:${payRunId}`
    && (revelSourceChoice.applied || (canUsePayRunClientFiles(payPeriod) && !financialActionsHeld));
  // Once a hold or an approval closes the window it stays closed, rather than
  // coming back by itself when the payroll opens up again.
  if (revelSourceChoice && !revelSourceChoiceOpen) setRevelSourceChoice(null);
  const hasLinkedAireRecord = linkedAireRecords.length > 0;
  const payrollItemByEmployeeId = new Map(reportablePayrollItems.map((item) => [item.employee_id, item]));
  const contractorItems = reportablePayrollItems.filter(i => i.employment_type === 'contractor');
  const totalGross = reportablePayrollItems.reduce((s, i) => s + toNumber(i.gross_pay), 0);
  const totalWithholding = reportablePayrollItems.reduce((s, i) => s + toNumber(i.withholding_tax), 0);
  const totalAddlWH = reportablePayrollItems.reduce((s, i) => s + toNumber(i.additional_withholding), 0);
  const totalSS = reportablePayrollItems.reduce((s, i) => s + toNumber(i.social_security_tax), 0);
  const totalMedicare = reportablePayrollItems.reduce(
    (s, i) => s + payrollTaxSummary(i).totalMedicare,
    0,
  );
  const totalDeductions = reportablePayrollItems.reduce((s, i) => s + toNumber(i.total_deductions), 0);
  const totalNet = reportablePayrollItems.reduce((s, i) => s + toNumber(i.net_pay), 0);
  const totalEmployerSS = reportablePayrollItems.reduce((s, i) => s + toNumber(i.employer_social_security_tax), 0);
  const totalEmployerMedicare = reportablePayrollItems.reduce((s, i) => s + toNumber(i.employer_medicare_tax), 0);
  const totalDRTDeposit = totalWithholding + totalAddlWH;

  // Detect FIT-deposit override: if the user has edited the auto-FIT
  // non-employee check's amount, it'll no longer equal the calculated
  // FIT total derived from PayrollItem.withholding_tax. Surfacing this
  // divergence prevents silent desync between "what payroll says we owe"
  // and "what we're actually depositing."
  const fitDepositCheck = nonEmployeeChecks.find(
    c =>
      !c.voided &&
      (c.auto_generated_type === 'fit_deposit' ||
        (c.check_type === 'tax_deposit' &&
          (c.payable_to === 'Treasurer of Guam' || c.payable_to === 'EFTPS - Federal Income Tax')))
  );
  const fitDepositAmount = fitDepositCheck ? Number(fitDepositCheck.amount) : null;
  const fitDivergence =
    fitDepositAmount !== null && Math.abs(fitDepositAmount - totalDRTDeposit) > 0.005
      ? { calculated: totalDRTDeposit, deposited: fitDepositAmount, delta: fitDepositAmount - totalDRTDeposit }
      : null;
  const totalContractorPay = contractorItems.reduce((s, i) => s + toNumber(i.gross_pay), 0);

  const comparisonHighlights = comparison
    ? ['employee_count', 'gross_pay', 'net_pay', 'fit', 'reported_tips', 'loan_deduction']
      .filter((key) => comparison.summary[key])
      .map((key) => ({ key, ...comparison.summary[key] }))
    : [];
  const comparisonFlagTone = comparison?.review_flags.status === 'warning'
    ? 'border-danger-200 bg-danger-50 text-danger-800'
    : comparison?.review_flags.status === 'review'
      ? 'border-warning-200 bg-warning-50 text-warning-800'
      : 'border-emerald-200 bg-emerald-50 text-emerald-800';
  const comparisonRowLimit = 10;
  const comparisonTotalRows = comparison?.employee_changes.length || 0;
  const comparisonRows = comparison?.employee_changes.slice(0, comparisonRowLimit) || [];
  const comparisonHiddenRows = Math.max(0, comparisonTotalRows - comparisonRows.length);

  const visiblePayrollFields = payrollFields
    .filter((field) => field.show_in_payroll_grid)
    .filter((field) => payrollItems.some((item) => (item.payroll_field_entries || []).some((entry) => entry.active !== false && entry.payroll_field_definition_id === field.id)))
    .sort((left, right) => (left.sort_order - right.sort_order) || left.name.localeCompare(right.name));
  const worksheetPayrollFields = payrollFields
    .filter((field) => field.show_in_payroll_grid)
    .filter((field) => payrollFieldAssignments.some((assignment) => assignment.payroll_field_definition_id === field.id))
    .sort((left, right) => (left.sort_order - right.sort_order) || left.name.localeCompare(right.name));
  const payrollFieldAssignmentLookup = new Map(
    payrollFieldAssignments.map((assignment) => [
      `${assignment.employee_id}:${assignment.payroll_field_definition_id}`,
      assignment,
    ])
  );
  const calculatedUiState = derivePayrollUiState(payrollItems);
  const calculatedHoursMap = buildHoursMap(payrollItems, employees);
  const payrollFieldDraftsChanged = payrollFieldAssignments.some((assignment) => {
    const key = `${assignment.employee_id}:${assignment.payroll_field_definition_id}`;
    const currentDraft = payrollFieldDrafts[key];
    const calculatedMode = assignment.overridden ? 'override' : 'default';
    const calculatedAmount = assignment.requested_amount ?? assignment.current_amount ?? assignment.suggested_amount ?? null;
    return !currentDraft
      || currentDraft.mode !== calculatedMode
      || !payrollFieldAmountsEqual(currentDraft.amount, calculatedAmount);
  });
  const hasStagedWorksheetChanges = (
    additionalEmployeeIds.size > 0
    || !hoursRecordsEqual(hoursMap, calculatedHoursMap)
    || !numericRecordsEqual(salaryOverrideMap, calculatedUiState.salaryOverrides)
    || !numericRecordsEqual(bonusMap, calculatedUiState.bonuses)
    || !tipRecordsEqual(tipsMap, calculatedUiState.tips)
    || !numericRecordsEqual(tipsPaidOutMap, calculatedUiState.tipsPaidOut)
    || !numericRecordsEqual(loansMap, calculatedUiState.loans)
    || namedLoanOptions.some(option => {
      const draft = namedLoanDrafts[String(option.employee_id)]?.[String(option.loan_id)];
      return draft && (draft.mode !== option.mode || (draft.mode === 'override'
        && Math.abs(toNumber(draft.amount) - toNumber(option.requested_amount)) > 0.005));
    })
    || payrollFieldDraftsChanged
  );
  const hasPendingCalculationChanges = isCalculated && hasStagedWorksheetChanges;
  const standaloneLoanConflicts = namedLoanOptions.filter(option => {
    const draft = namedLoanDrafts[String(option.employee_id)]?.[String(option.loan_id)];
    const mode = draft?.mode ?? option.mode;
    const requestedAmount = draft ? draft.amount : option.requested_amount;
    const draftDiffers = draft && (draft.mode !== option.mode
      || Math.abs(toNumber(draft.amount) - toNumber(option.requested_amount)) > 0.005);
    const hasStagedNamedRepayment = draftDiffers && draft?.mode === 'override'
      && draft.amount != null && draft.amount > 0;
    return option.eligible
      && toNumber(loansMap[String(option.employee_id)]) > 0
      && toNumber(option.current_amount) <= 0
      && !hasStagedNamedRepayment
      && !(mode === 'override' && requestedAmount != null && toNumber(requestedAmount) === 0);
  });
  const estimateWorksheetGross = (employee: Employee): number | null => {
    const item = payrollItemByEmployeeId.get(employee.id);
    if ((isCalculated || worksheetPayBasisHold(item, employee)) && item) return toNumber(item.gross_pay);
    const key = String(employee.id);
    return estimateDraftGross({
      employee, item, period: payPeriod, hours: hoursMap[key],
      salaryOverride: salaryOverrideMap[key], bonus: bonusMap[key],
      reportedTips: tipsMap[key]?.amount, tipsPaidOut: tipsPaidOutMap[key],
      fields: [...payrollFields.flatMap(field => {
        const assignment = payrollFieldAssignmentLookup.get(`${employee.id}:${field.id}`);
        if (!assignment) return [];
        const draft = payrollFieldDrafts[`${employee.id}:${field.id}`];
        return [{ id: field.id, taxTreatment: field.tax_treatment, amountType: assignment.amount_type,
          editable: assignment.editable, mode: draft?.mode ?? 'default', source: assignment.current_source,
          currentAmount: assignment.current_amount,
          amount: draft?.mode === 'override' ? draft.amount : assignment.assigned_amount ?? assignment.default_amount,
          percentage: assignment.assigned_percentage ?? assignment.default_percentage }];
      }), ...estimateOnlyAssignments.filter(assignment => assignment.employee_id === employee.id).map(assignment => ({
        id: assignment.payroll_field_definition_id, taxTreatment: assignment.tax_treatment,
        amountType: assignment.amount_type, editable: false, automatic: true, mode: 'default' as const,
        source: assignment.current_source, currentAmount: assignment.current_amount, currentActive: assignment.current_active,
        amount: assignment.assigned_amount ?? assignment.default_amount,
        percentage: assignment.assigned_percentage ?? assignment.default_percentage,
      }))],
    });
  };

  // showTipsLoans is toggled by user or auto-set when imported data has tips/loans

  const employeeLookup = new Map(employees.map((emp) => [emp.id, emp]));
  const payrollItemNameParts = (item: PayrollItem): { firstName: string; lastName: string } => {
    const employee = employeeLookup.get(item.employee_id);
    const firstName = item.employee_first_name || employee?.first_name || '';
    const lastName = item.employee_last_name || employee?.last_name || '';

    if (!firstName && !lastName && item.employee_name) {
      return { firstName: '', lastName: item.employee_name };
    }

    return {
      firstName,
      lastName,
    };
  };
  const payrollItemDisplayedHours = (item: PayrollItem): number => {
    const employee = employeeLookup.get(item.employee_id);
    if (isFlatFeeContractor(item, employee?.contractor_pay_type)) return 0;
    const { regular, overtime, holiday, pto } = payrollResultHours(item);
    return regular + overtime + holiday + pto;
  };
  const departmentOptions = Array.from(
    new Map(
      [
        ...employees
          .filter((emp) => emp.department_id && emp.department?.name)
          .map((emp) => [String(emp.department_id), emp.department?.name || ''] as const),
        ...payrollItems
          .filter((item) => item.department_id && item.department_name)
          .map((item) => [String(item.department_id), item.department_name || ''] as const),
      ].sort((left, right) => left[1].localeCompare(right[1]))
    ).entries()
  );

  const employmentGroupKey = (employmentType: string): EmploymentGroup => employmentType === 'contractor' ? 'contractor' : 'w2';
  const employmentGroupOrder: Record<EmploymentGroup, number> = { w2: 0, contractor: 1 };
  const employmentGroupLabel = (group: EmploymentGroup, activeFilter: typeof employeeTypeFilter) => {
    if (group === 'contractor') return '1099 contractors';
    if (activeFilter === 'salary') return 'Salary Employees';
    if (activeFilter === 'hourly') return 'Hourly Employees';
    return 'W-2 Employees';
  };
  const employmentGroupTone = (employmentType: string) => (
    employmentType === 'contractor'
      ? { row: 'bg-emerald-50', text: 'text-emerald-700' }
      : { row: 'bg-indigo-50', text: 'text-indigo-700' }
  );
  const employeeNameSortKey = (employee: Pick<Employee, 'first_name' | 'last_name'>) => (
    `${employee.last_name || ''} ${employee.first_name || ''}`.trim()
  );
  const matchesEmployeeFilters = (employmentType: string, searchableValues: string[], departmentId?: number | null) => {
    if (employeeTypeFilter !== 'all' && employmentType !== employeeTypeFilter) return false;
    if (departmentFilter !== 'all' && String(departmentId || '') !== departmentFilter) return false;
    if (!searchTerm.trim()) return true;

    const term = searchTerm.trim().toLowerCase();
    return searchableValues.some((value) => value.toLowerCase().includes(term));
  };

  const compareDirectional = (left: number | string, right: number | string, direction: 'asc' | 'desc') => {
    const multiplier = direction === 'asc' ? 1 : -1;
    if (typeof left === 'string' && typeof right === 'string') {
      return left.localeCompare(right) * multiplier;
    }

    return ((Number(left) || 0) - (Number(right) || 0)) * multiplier;
  };
  const employeeLastNameSortKey = (item: PayrollItem) => {
    const employee = employeeLookup.get(item.employee_id);
    const lastName = item.employee_last_name || employee?.last_name || '';
    const firstName = item.employee_first_name || employee?.first_name || '';
    return `${lastName} ${firstName} ${item.employee_name || ''}`.trim();
  };

  const sortPayrollItems = [...reportablePayrollItems]
    .filter((item) => matchesEmployeeFilters(
      item.employment_type,
      [item.employee_name || '', item.check_number || '', item.department_name || employeeLookup.get(item.employee_id)?.department?.name || ''],
      item.department_id ?? employeeLookup.get(item.employee_id)?.department_id
    ))
    .sort((left, right) => {
      const groupDiff = employeeTypeFilter === 'all'
        ? (employmentGroupOrder[employmentGroupKey(left.employment_type)] ?? 9) - (employmentGroupOrder[employmentGroupKey(right.employment_type)] ?? 9)
        : 0;
      if (groupDiff !== 0) return groupDiff;

      const nameTieBreak = () => employeeLastNameSortKey(left).localeCompare(employeeLastNameSortKey(right));

      switch (resultsSortBy) {
      case 'rate':
        return compareDirectional(toNumber(left.pay_rate), toNumber(right.pay_rate), resultsSortDirection) || nameTieBreak();
      case 'hours':
        return compareDirectional(
          payrollItemDisplayedHours(left),
          payrollItemDisplayedHours(right),
          resultsSortDirection
        ) || nameTieBreak();
      case 'gross':
        return compareDirectional(toNumber(left.gross_pay), toNumber(right.gross_pay), resultsSortDirection) || nameTieBreak();
      case 'net':
        return compareDirectional(toNumber(left.net_pay), toNumber(right.net_pay), resultsSortDirection) || nameTieBreak();
      case 'fit':
        return compareDirectional(toNumber(left.withholding_tax), toNumber(right.withholding_tax), resultsSortDirection) || nameTieBreak();
      case 'name':
      default:
        return compareDirectional(
          employeeLastNameSortKey(left),
          employeeLastNameSortKey(right),
          resultsSortDirection
        );
      }
    });
  const registerTotals = sortPayrollItems.reduce((totals, item) => {
    totals.hours += payrollItemDisplayedHours(item);
    totals.gross += toNumber(item.gross_pay);
    totals.customEarnings += (item.custom_earnings || []).reduce((sum, earning) => sum + toNumber(earning.amount), 0);
    totals.customDeductions += (item.custom_deductions || []).reduce((sum, deduction) => sum + toNumber(deduction.amount), 0);
    totals.payrollAdjustments += (item.payroll_adjustments || [])
      .filter((adjustment) => adjustment.active !== false)
      .reduce((sum, adjustment) => {
        const amount = toNumber(adjustment.amount);
        return sum + (adjustment.treatment === 'pre_tax_deduction' || adjustment.treatment === 'post_tax_deduction' ? -amount : amount);
      }, 0);
    totals.tips += toNumber(item.reported_tips);
    totals.tipsPaidOut += toNumber(item.tips_paid_out);
    totals.loans += effectiveLoanDeduction(item);
    totals.withholding += toNumber(item.withholding_tax);
    totals.additionalWithholding += toNumber(item.additional_withholding);
    totals.socialSecurity += toNumber(item.social_security_tax);
    totals.employeeMedicare += payrollTaxSummary(item).totalMedicare;
    totals.employerMedicare += toNumber(item.employer_medicare_tax);
    totals.deductions += toNumber(item.total_deductions);
    totals.net += toNumber(item.net_pay);
    return totals;
  }, {
    hours: 0,
    gross: 0,
    customEarnings: 0,
    customDeductions: 0,
    payrollAdjustments: 0,
    tips: 0,
    tipsPaidOut: 0,
    loans: 0,
    withholding: 0,
    additionalWithholding: 0,
    socialSecurity: 0,
    employeeMedicare: 0,
    employerMedicare: 0,
    deductions: 0,
    net: 0,
  });
  const registerPayrollFieldTotals = new Map(
    visiblePayrollFields.map((field) => [
      field.id,
      sortPayrollItems.reduce((sum, item) => {
        const entry = (item.payroll_field_entries || []).find(
          (candidate) => candidate.active !== false && candidate.payroll_field_definition_id === field.id
        );
        return sum + toNumber(entry?.amount);
      }, 0),
    ])
  );

  const lifecycle = payPeriod.lifecycle || {};
  const processedAt = payPeriod.processed_at || payPeriod.committed_at || lifecycle.committed?.timestamp;
  const processedBy = payPeriod.processed_by_name || lifecycle.committed?.actor_name;
  const payDateCorrections = payPeriod.pay_date_corrections || [];
  const formatCorrectionPayDate = (date?: string | null) => (
    date ? formatDate(date, { month: 'long', day: 'numeric', year: 'numeric' }) : 'Unknown date'
  );
  const lifecycleActor = (actorName?: string | null) => {
    if (actorName) return `by ${actorName}`;
    return 'Operator not recorded';
  };
  const lifecycleItems = [
    {
      label: 'Created',
      timestamp: lifecycle.created?.timestamp || payPeriod.created_at,
      actor: lifecycleActor(lifecycle.created?.actor_name),
      tone: 'default' as const,
    },
    {
      label: isDraft ? 'Last calculation attempt' : 'Calculated',
      timestamp: lifecycle.calculated?.timestamp,
      actor: lifecycleActor(lifecycle.calculated?.actor_name),
      tone: isDraft ? 'default' as const : 'warning' as const,
    },
    {
      label: 'Approved',
      timestamp: lifecycle.approved?.timestamp,
      actor: lifecycleActor(lifecycle.approved?.actor_name),
      tone: (isApproved || isCommitted) ? 'info' as const : 'default' as const,
    },
    ...(lifecycle.unapproved?.timestamp ? [{
      label: 'Unapproved',
      timestamp: lifecycle.unapproved.timestamp,
      actor: lifecycleActor(lifecycle.unapproved.actor_name),
      tone: 'warning' as const,
    }] : []),
    {
      label: 'Committed / processed',
      timestamp: processedAt,
      actor: processedBy
        ? `by ${processedBy}`
        : lifecycleActor(lifecycle.committed?.actor_name),
      tone: isCommitted ? 'success' as const : 'default' as const,
    },
  ].sort((left, right) => {
    if (left.timestamp && right.timestamp) {
      return new Date(left.timestamp).getTime() - new Date(right.timestamp).getTime();
    }

    if (left.timestamp) return -1;
    if (right.timestamp) return 1;
    return 0;
  });



  const displayEmployeesForHours = (() => {
        const payrollEmployeeIds = new Set(payrollItems.map((pi) => pi.employee_id));
        const filtered = isCalculated || payPeriod.run_purpose !== 'regular'
          ? employees.filter((emp) => payrollEmployeeIds.has(emp.id) || additionalEmployeeIds.has(emp.id))
          : employees;
        const displayEmployees = [...filtered]
          .filter((emp) => matchesEmployeeFilters(
            emp.employment_type,
            [`${emp.first_name} ${emp.last_name}`, `${emp.last_name}, ${emp.first_name}`, emp.department?.name || ''],
            emp.department_id
          ))
          .sort((a, b) => {
            const groupDiff = employeeTypeFilter === 'all'
              ? (employmentGroupOrder[employmentGroupKey(a.employment_type)] ?? 9) - (employmentGroupOrder[employmentGroupKey(b.employment_type)] ?? 9)
              : 0;
            if (groupDiff !== 0) return groupDiff;

            const nameTieBreak = () => employeeNameSortKey(a).localeCompare(employeeNameSortKey(b));

            if (hoursSortBy === 'rate') {
              return compareDirectional(toNumber(a.pay_rate), toNumber(b.pay_rate), hoursSortDirection) || nameTieBreak();
            }

            if (hoursSortBy === 'hours') {
              const aHours = toNumber(hoursMap[String(a.id)]?.regular) + toNumber(hoursMap[String(a.id)]?.overtime);
              const bHours = toNumber(hoursMap[String(b.id)]?.regular) + toNumber(hoursMap[String(b.id)]?.overtime);
              return compareDirectional(aHours, bHours, hoursSortDirection) || nameTieBreak();
            }

            if (hoursSortBy === 'gross') {
              const left = estimateWorksheetGross(a);
              const right = estimateWorksheetGross(b);
              if (left == null || right == null) return Number(left == null) - Number(right == null) || nameTieBreak();
              return compareDirectional(left, right, hoursSortDirection) || nameTieBreak();
            }

            return compareDirectional(
              employeeNameSortKey(a),
              employeeNameSortKey(b),
              hoursSortDirection
            );
          });
    return displayEmployees;
  })();

  const reloadClientReview = async (): Promise<void> => {
    const current = activePageScopeRef.current;
    if (current.companyId === companyId && current.payRunId === payPeriod.id &&
        correctionRouteGeneration === commitRouteGenerationRef.current) {
      await loadPayPeriod(payPeriod.id, true);
    }
  };

  const handleLoanScheduleChanged = async (updatedBoard?: LoanScheduleRunBoard) => {
    if (updatedBoard) setLoanSchedule(updatedBoard);
    if (payPeriod.worksheet_draft_enabled) {
      await worksheetDraft.flush();
      const baseline = worksheetDraft.getLastSavedPayload();
      return loadPayPeriod(payPeriod.id, true, false, {
        baseline,
        conflictMessage: 'Another operator changed some of the same worksheet fields while your loan schedule decision reloaded. Reload saved values before editing again.',
      });
    }
    return loadPayPeriod(payPeriod.id, true, true);
  };

  return { status: 'ready' as const, sections: {
    highHours: { prompt: highHoursPrompt, processing, onConfirm: confirmHighHours, onCancel: cancelHighHours },
    coverage: { commitRouteGenerationRef, companyId, handleRefreshSetup, handleRunPayroll, payRunId, pendingCoverageActionRef, processing, setSourceCoverageAcknowledged, setSourceCoverageOpen, setSourceCoverageReason, sourceCoverageAcknowledged, sourceCoverageOpen, sourceCoverageReason },
    reviewDialogs: { companyId, currentPath, loadPayPeriod, payPeriod, payRunId, paymentMethodItem, reviewingItem, setPaymentMethodItem, setReviewingItem },
    summary: { payRunId, contractorItems, hasCorrectionPayBasisHold, payrollItems, totalContractorPay, totalDRTDeposit, totalDeductions, totalGross, totalNet },
    processing: { sourceHold, setSourceFreshness: isApproved ? setSourceFreshness : undefined,
      onPreviewDownloaded: (revision: number) => setPayPeriod(current => current?.id === payRunId && current.company_id === companyId
      ? { ...current, last_preview_download: { revision, downloaded_at: new Date().toISOString() } } : current), hasManualHours: Object.values(hoursMap).some(entry => toNumber(entry.regular) + toNumber(entry.overtime) > 0), calculationFailures, canEditPayPeriod, canImportMosa, canImportSpikeIntake, canImportTimeTracking, canLinkAireRecord, companyId, correctionCalculationHeld, enabledIntakeAdapters, financialActionsHeld, handleApprove, handleRunPayroll, handleUnapprove, hasLinkedAireRecord, hasPendingCalculationChanges, hasStagedWorksheetChanges, isApproved, isCalculated, isCommitted, isDraft, isVoided, openIntakeAdapter, openPayDateCorrection, payPeriod, payRunId, payrollItems, processing, processingAction, returnTo, savedImportReloadRequired, setAireRecordsOpen, setCommitPeriodId, setImportModalOpen, setPayrollIntakeImportOpen, setRefreshBaseSalary, setRefreshRecurring, setRefreshSetupOpen, setTimeTrackingAutoPreview, setTimeTrackingImportOpen, standaloneLoanConflicts },
    feedback: { calculationFailures, calculationNotice, calendarRefreshError, companyId, currentPath, documentBlockedEmployees, employees, error, errorFeedbackAttempt, payPeriod, payrollItems, processing, reloadSavedSourceImport, savedImportReloadRequired, timeTrackingImportOpen, worksheetRefreshWarning },
    blockers: { adoptingConfirmedWorkweek, canEditPayPeriod, canImportMosa, canImportSpikeIntake, clientApprovalLoading, companyId, enabledIntakeAdapters, financialActionsHeld, handleAdoptConfirmedWorkweek, handleRunPayroll, hasPendingCalculationChanges, loanSchedule, onLoanScheduleChanged: handleLoanScheduleChanged, openClientApproval, openIntakeAdapter, processing, reloadClientReview, setClientOverrideOpen, payPeriod, setImportModalOpen, setPayrollIntakeImportOpen },
    source: { sourceCoverageProcessing: processing, onReviewSourceCoverage: isDraft || isCalculated ? () => { if (!processing) void handleRunPayroll(); } : undefined, aireSourceRefreshToken, companyId, currentAireRecord, hoursMap, invalidateAireSource, loadPayPeriod, payPeriod, setTimeTrackingAutoPreview, setTimeTrackingImportOpen },
    metadata: { formatCorrectionPayDate, isApproved, isCalculated, isCommitted, isCorrection, isVoided, payDateCorrections, payPeriod, processedBy, statusConfig },
    refreshDialog: { error, handleRefreshSetup, processing, refreshBaseSalary, refreshRecurring, refreshSetupOpen, setRefreshBaseSalary, setRefreshRecurring, setRefreshSetupOpen, sourceCoverageOpen },
    loans: { additionalEmployeeIds, canEditPayPeriod, employees, isCalculated, isDraft, namedLoanDrafts, namedLoanOptions, payPeriod, payrollItems, setNamedLoanDrafts, standaloneLoanConflicts },
    comparison: { comparison, comparisonError, comparisonFlagTone, comparisonHiddenRows, comparisonHighlights, comparisonLoading, comparisonRows, comparisonTotalRows, isApproved, isCalculated, isCommitted, loadComparison, payPeriod, payrollItems },
    roster: { companyId, handleRestoreEmployee, addBackNotice, onCalculateExpectedEntry: (field: ExpectedEntries['fields'][number], value: number) => handleRunPayroll(undefined, { field, value }), loadPayPeriod, hasStagedWorksheetChanges, canEditPayPeriod, additionalEmployeeIds, employees, financialActionsHeld, handleRunPayroll, isCalculated, isDraft, payPeriod, payrollItems, processing, processingAction, setAdditionalEmployeeIds, setBonusEdits, setBonusMap, setHoursMap, setLoansMap, setNamedLoanDrafts, setPayrollFieldDrafts, setSalaryOverrideMap, setTipsMap, setTipsPaidOutMap },
    worksheetDraftGuard: { action: worksheetDraftGuard, canCalculate: isDraft || isCalculated, busy: processing,
      conflict: worksheetDraft.conflict,
      error: worksheetDraft.status === 'error' ? worksheetDraft.saveError : null,
      onCalculate: () => { setWorksheetDraftGuard(null); void handleRunPayroll(); },
      onDiscard: handleDiscardWorksheetDraft,
      onReload: () => { setWorksheetDraftGuard(null); reloadWorksheetDraft(); },
      onClose: () => setWorksheetDraftGuard(null) },
    hours: { worksheetDraftBar: worksheetDraft.enabled ? { draft: worksheetDraft, busy: processing, onDiscard: handleDiscardWorksheetDraft, onReload: reloadWorksheetDraft } : null,
      // With autosave on, only edits not saved yet are lost by leaving.
      hasUnsavedWorksheetChanges: worksheetDraft.enabled ? worksheetDraft.unsaved : hasStagedWorksheetChanges,
      hasStagedWorksheetChanges, additionalEmployeeIds, bonusEdits, bonusMap, companyId, currentPath, departmentFilter, departmentOptions, displayEmployeesForHours, employeeTypeFilter, employees, employmentGroupKey, employmentGroupLabel, employmentGroupTone, estimateWorksheetGross, hoursMap, hoursSortBy, hoursSortDirection, hoursTableOpen, isCalculated, isDraft, loadPayPeriod, loansMap, namedLoanDrafts, namedLoanOptions, payPeriod, payrollFieldAssignmentLookup, payrollFieldDrafts, payrollItemByEmployeeId, payrollItems, resetPayrollFieldDraft, retainedRetirementEntries, salaryOverrideMap, searchTerm, setBonusEdits, setBonusMap, setDepartmentFilter, setEmployeeTypeFilter, setHoursSortBy, setHoursSortDirection, setHoursTableOpen, setNamedLoanDrafts, setSearchTerm, setShowPayrollFields, setShowTipsLoans, showPayrollFields, showTipsLoans, tipsLoansVisibilityModeRef, tipsMap, tipsPaidOutMap, updateHours, updateLoan, updatePayrollFieldDraft, updateSalaryOverride, updateTip, updateTipsPaidOut, updateWageRateHours, restoreSavedHours, worksheetPayrollFields },
    results: { companyId, currentPath, departmentFilter, departmentOptions, employeeLookup, employeeTypeFilter, employmentGroupKey, employmentGroupLabel, employmentGroupTone, isCalculated, isCommitted, isDraft, payPeriod, payrollItemDisplayedHours, payrollItemNameParts, payrollItems, registerPayrollFieldTotals, registerTotals, resultsSortBy, resultsSortDirection, searchTerm, setCorrectingItem, setDepartmentFilter, setEditingItem, setEmployeeTypeFilter, setReplacingItem, setResultsSortBy, setResultsSortDirection, setReviewingItem, setSearchTerm, sortPayrollItems, visiblePayrollFields },
    employerTaxes: { fitDivergence, isDraft, payrollItems, totalDRTDeposit, totalEmployerMedicare, totalEmployerSS, totalMedicare, totalSS, totalWithholding },
    liabilities: { isCommitted, liabilityError, liabilityLoading, liabilityReconciliation },
    empty: { companyId, currentPath, employees, isDraft, payrollItems },
    linkedCorrections: { companyId, currentPath, isCommitted, payPeriod, supplementals, supplementalsLoading },
    checks: { checkPrintRefreshToken, companyId, isCommitted, loadPayPeriod, nonEmployeeChecks, paperCheckCount, payPeriod, returnTo, searchTerm, setCheckPrintOpen },
    supporting: { aireSourceRefreshToken, directDepositCount, invalidateAireSource, isCommitted, isVoided, lifecycleItems, loadPayPeriod, paperCheckCount, payPeriod, payableItems, payrollItems, setPaymentMethodItem },
    ocr: { handlePayrollItemApplied, isDraft, payPeriod },
    nonEmployeeChecks: { checkPrintRefreshToken, handleNonEmployeeChecksChanged, handleNonEmployeeChecksLoaded, isCommitted, isVoided, payPeriod },
    printDialog: { checkPrintOpen, isCommitted, loadPayPeriod, payPeriod, setCheckPrintOpen, setCheckPrintRefreshToken },
    reports: { companyId, finalRecordRefreshToken, isCommitted, isDraft, payPeriod, payRunId, payrollItems },
    timecardHistory: { isDraft, payPeriod },
    corrections: { commitRouteGenerationRef, correctionRouteGeneration, isCommitted, isCorrection, isVoided, loadPayPeriod, payPeriod, payRunId, returnTo, setCheckPrintRefreshToken, setPayPeriod, setPayrollItems },
    dialogs: { unapproveAction, closeUnapprove: () => setUnapproveAction(null), revelSourceChoiceOpen,
      revelSourceApplied: revelSourceChoice?.applied ?? false, markRevelSourceApplied: () => setRevelSourceChoice(choice => choice && { ...choice, applied: true }),
      closeRevelSourceChoice: () => setRevelSourceChoice(null), sourceFreshness, activeCompany, activeIntakeAdapter, aireRecordsOpen, clientApprovalConfirmed, clientApprovalEvidence, clientApprovalLoading, clientApprovalNotes, clientApprovalOpen, clientApproverId, clientApprovers, commitPeriodId, companyId, correctingItem, editingItem, employeeLookup, employees, handleCommit, handleCorrectPayDate, handleImportComplete, handlePayrollItemSaved, importModalOpen, invalidateAireSource, isApproved, isVoided, linkedAireRecords, loadEligibleEmployees, loadPayPeriod, loadSupplementals, payDateCorrectionDate, payDateCorrectionOpen, payDateCorrectionReason, payDateCorrectionSubmitting, payPeriod, payRunId, payrollIntakeImportOpen, payrollItems, processing, recordClientApproval, reloadSavedSourceImport, replacingItem, reportablePayrollItems, reviewedHoursAdapter, setAdditionalEmployeeIds, setAireRecordsOpen, setClientApprovalConfirmed, setClientApprovalEvidence, setClientApprovalNotes, setClientApprovalOpen, setClientApproverId, setCommitPeriodId, setCorrectingItem, setEditingItem, setEmployees, setHoursMap, setImportModalOpen, setPayDateCorrectionDate, setPayDateCorrectionOpen, setPayDateCorrectionReason, setPayPeriod, setPayrollIntakeImportOpen, setPayrollItems, setReplacingItem, setTimeTrackingAutoPreview, setTimeTrackingImportOpen, timeTrackingAutoPreview, timeTrackingImportOpen, totalNet }
  } };
}

export type PayRunSections = Extract<ReturnType<typeof usePayRunController>, { status: 'ready' }>['sections'];
export type PayRunSectionProps<K extends keyof PayRunSections> = PayRunSections[K];
