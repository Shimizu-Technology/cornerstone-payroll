import { formatDate, formatDateRange } from '@/lib/display-date';
import { exclusionCategoryLabels } from '@/lib/time-tracking-exclusions';
import { supportsSourceOperation } from '@/lib/time-tracking';
import { formatCurrency, formatGuamDateTime } from '@/lib/utils';
import { useCompany } from '@/contexts/CompanyContext';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { controlClassName } from '@/components/ui/field-styles';
import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { AlertTriangle, CheckCircle2, Clock3, History, Link2, LoaderCircle, ShieldCheck, X } from 'lucide-react';
import { Link, useNavigate } from 'react-router';
import { payrollItemPath, payRunPath, safeInternalReturnPath } from '@/lib/routes';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { ApiError, payPeriodsApi, timeTrackingSourcesApi } from '@/services/api';
import type { ExactTimeCorrectionDisposition, ExactTimeCorrectionLine, ExactTimeCorrectionPreview, TimeTrackingImportData, TimeTrackingImportResultError, TimeTrackingPreviewCategory, TimeTrackingPreviewRow, TimeTrackingSource } from '@/services/api';
import type { Employee, EmployeeWageRate, PayPeriod } from '@/types';
import { overtimeMultiplier } from '@/lib/overtime';

interface Props {
  open: boolean;
  onClose: () => void;
  payPeriod: PayPeriod;
  employees: Employee[];
  /** Fetches current employee pay rates, so a rate added in another tab is usable after Retrieve. */
  loadEmployees?: () => Promise<Employee[]>;
  onImportComplete: () => Promise<boolean>;
  onCorrectionRecorded?: () => void;
  initialSourceId?: number;
  autoPreview?: boolean;
}

type Step = 'select' | 'review' | 'done';
type WageRateMappingState = Map<string, Record<string, number | null>>;

function categoryMappingKey(category: TimeTrackingPreviewCategory): string {
  return [category.source_category_id || '', category.key || '', category.name || '', (category.source_kinds || []).join(',')].join('|');
}

function priorWorkDates(row: TimeTrackingPreviewRow): string {
  const dates = row.categories?.filter(category => category.source_kinds?.includes('carryover')).flatMap(category => category.original_work_dates || []) || [];
  return [...new Set(dates)].sort().map(date => formatDate(date)).join('; ');
}

function categoryHours(category: TimeTrackingPreviewCategory): number {
  return Number(category.total_hours ?? category.hours ?? 0);
}

function normalizeMatchKey(value: string | null | undefined): string {
  return (value || '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
}

// Mirrors TimeTrackingCategoryMapping.normalized and #matching_rate on the server.
function normalizeRuleLabel(value: string): string {
  return value.normalize('NFC').toLowerCase().replace(/[^\p{Alphabetic}\p{Nd}]+/gu, ' ').trim();
}

function requiredRuleRate(labels: string[], rates: EmployeeWageRate[]): EmployeeWageRate | null {
  for (const label of labels) {
    const matches = rates.filter((rate): boolean => Number(rate.rate) > 0 && normalizeRuleLabel(rate.label) === normalizeRuleLabel(label));
    if (matches.length > 0) return matches.length === 1 ? matches[0] : null;
  }
  return null;
}

function formatHours(value: number | null | undefined): string {
  return Number(value || 0).toFixed(2);
}

// A contractor's paid hours: the source's regular and over-40 hours together.
function contractHours(hours: { regular_hours?: number | null; overtime_hours?: number | null }): number {
  return Number(hours.regular_hours || 0) + Number(hours.overtime_hours || 0);
}

function formatRate(cents: number | null | undefined): string {
  return cents == null ? 'Cornerstone rate not mapped' : `$${(cents / 100).toFixed(2)}/hr in Cornerstone`;
}

function formatTimestamp(value: string | null | undefined): string {
  if (!value) return 'Unavailable';
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? value : formatGuamDateTime(value);
}

function formatExclusionReason(reason: string): string {
  return reason.replaceAll('_', ' ').replace(/\b\w/g, (letter) => letter.toUpperCase());
}

function withReconciliationErrors(
  importData: TimeTrackingImportData,
  errors: TimeTrackingImportResultError[],
  mappings: Map<string, number | null>
): TimeTrackingImportData {
  const errorsBySourceId = new Map<string, string>();
  errors.forEach((item): void => {
    const sourceUserId = item.source_user_id || (
      item.employee_id == null
        ? undefined
        : Array.from(mappings.entries()).find(([, employeeId]): boolean => employeeId === item.employee_id)?.[0]
    );
    if (sourceUserId) errorsBySourceId.set(sourceUserId, item.error);
  });
  return {
    ...importData,
    processed_payload: {
      ...importData.processed_payload,
      rows: importData.processed_payload.rows.map((row) => {
        const message = errorsBySourceId.get(row.source_user_id);
        if (!message) return row;

        return {
          ...row,
          warnings: [
            ...(row.warnings || []).filter((warning) => warning.code !== 'reconciliation_mismatch'),
            { code: 'reconciliation_mismatch', message },
          ],
        };
      }),
    },
  };
}

export function TimeTrackingImportModal({
  open,
  onClose,
  payPeriod,
  employees: providedEmployees,
  loadEmployees,
  onImportComplete,
  onCorrectionRecorded,
  initialSourceId,
  autoPreview = false,
}: Props) {
  const requiredRateErrorId = useId();
  const { isAdmin } = useAuth();
  const { activeCompany, companies } = useCompany();
  const payrollCompany = activeCompany?.id === payPeriod.company_id
    ? activeCompany
    : companies.find((company) => company.id === payPeriod.company_id);
  const clientLabel = payrollCompany?.name || (payPeriod.company_id ? `Client #${payPeriod.company_id}` : 'This payroll’s client');
  const navigate = useNavigate();
  const correctionCompanyId = typeof payPeriod.company_id === 'number' && activeCompany?.id === payPeriod.company_id
    && Number.isSafeInteger(payPeriod.company_id) && payPeriod.company_id > 0
    && Number.isSafeInteger(payPeriod.id) && payPeriod.id > 0
    ? payPeriod.company_id : null;
  const [correction, setCorrection] = useState<ExactTimeCorrectionPreview | null>(null);
  const [correctionReason, setCorrectionReason] = useState('');
  const [correctionAcknowledged, setCorrectionAcknowledged] = useState(false);
  const [correctionBusy, setCorrectionBusy] = useState(false);
  const [step, setStep] = useState<Step>('select');
  const [sources, setSources] = useState<TimeTrackingSource[]>([]);
  const [sourceId, setSourceId] = useState<number | ''>('');
  const [startDate, setStartDate] = useState(payPeriod.start_date);
  const [endDate, setEndDate] = useState(payPeriod.end_date);
  const [preview, setPreview] = useState<TimeTrackingImportData | null>(null);
  // Rates fetched with the batch, used until the pay run supplies a newer list.
  const [retrievedEmployees, setRetrievedEmployees] = useState<{ replaces: Employee[]; list: Employee[] } | null>(null);
  const employees = retrievedEmployees?.replaces === providedEmployees ? retrievedEmployees.list : providedEmployees;
  const [mappings, setMappings] = useState<Map<string, number | null>>(new Map());
  const [wageRateMappings, setWageRateMappings] = useState<WageRateMappingState>(new Map());
  const [includedRows, setIncludedRows] = useState<Set<string>>(new Set());
  const [negativeAdjustmentsReviewed, setNegativeAdjustmentsReviewed] = useState(false);
  const [negativeAdjustmentNote, setNegativeAdjustmentNote] = useState('');
  const [reconciliationNote, setReconciliationNote] = useState('');
  const [loading, setLoading] = useState(false);
  const [sourcesLoading, setSourcesLoading] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [appliedCount, setAppliedCount] = useState(0);
  const [roundingExceptionCount, setRoundingExceptionCount] = useState(0);
  const [appliedThisSession, setAppliedThisSession] = useState(false);
  const [savedImportRefreshFailed, setSavedImportRefreshFailed] = useState(false);
  const dialogRef = useRef<HTMLDivElement>(null);
  const closeButtonRef = useRef<HTMLButtonElement>(null);
  const onCloseRef = useRef(onClose);
  const autoPreviewAttemptedRef = useRef(false);
  const requestGenerationRef = useRef(0);
  const requestScopeRef = useRef('');
  const sourceDiscoveryRef = useRef({ current: '', loaded: '' });
  const sourceDiscoveryScope = JSON.stringify([open, activeCompany?.id, initialSourceId, payPeriod.id, payPeriod.company_id,
    payPeriod.start_date, payPeriod.end_date, payPeriod.pay_date, payPeriod.status]);
  const requestScope = JSON.stringify([open, payPeriod.id, payPeriod.company_id, activeCompany?.id,
    payPeriod.start_date, payPeriod.end_date, payPeriod.pay_date, payPeriod.status, initialSourceId, sourceId, startDate, endDate]);

  useLayoutEffect(() => {
    requestScopeRef.current = requestScope;
    requestGenerationRef.current += 1;
    setCorrection(null);
    setPreview(null);
    setStep('select');
    setSavedImportRefreshFailed(false);
    setCorrectionReason('');
    setCorrectionAcknowledged(false);
    setCorrectionBusy(false);
    setLoading(false);
    setError(null);
    return () => {
      requestGenerationRef.current += 1;
      requestScopeRef.current = '';
    };
  }, [requestScope, setError]);

  useLayoutEffect(() => {
    sourceDiscoveryRef.current = { current: sourceDiscoveryScope, loaded: '' };
    return () => { sourceDiscoveryRef.current = { current: '', loaded: '' }; };
  }, [sourceDiscoveryScope]);

  const closeModal = useCallback(() => {
    requestGenerationRef.current += 1;
    requestScopeRef.current = '';
    sourceDiscoveryRef.current = { current: '', loaded: '' };
    onClose();
  }, [onClose]);

  useEffect(() => {
    onCloseRef.current = closeModal;
  }, [closeModal]);

  const beginScopedRequest = () => {
    const generation = ++requestGenerationRef.current;
    return () => requestGenerationRef.current === generation && requestScopeRef.current === requestScope;
  };

  useEffect(() => {
    if (!open) return;

    const previouslyFocused = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    closeButtonRef.current?.focus();
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault();
        onCloseRef.current();
        return;
      }
      if (event.key !== 'Tab' || !dialogRef.current) return;

      const focusable = Array.from(dialogRef.current.querySelectorAll<HTMLElement>(
        'button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), a[href], summary, [tabindex]:not([tabindex="-1"])'
      ));
      if (focusable.length === 0) {
        event.preventDefault();
        dialogRef.current.focus();
        return;
      }

      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      if (event.shiftKey && document.activeElement === first) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault();
        first.focus();
      }
    };

    document.addEventListener('keydown', handleKeyDown);
    return () => {
      document.removeEventListener('keydown', handleKeyDown);
      previouslyFocused?.focus();
    };
  }, [open]);

  useEffect(() => {
    if (!open) return;

    closeButtonRef.current?.focus();
  }, [open, step]);

  useEffect(() => {
    if (!open) return;
    let cancelled = false;

    setCorrection(null);
    setCorrectionReason('');
    setCorrectionAcknowledged(false);
    setStep('select');
    setPreview(null);
    setMappings(new Map());
    setWageRateMappings(new Map());
    setIncludedRows(new Set());
    setNegativeAdjustmentsReviewed(false);
    setNegativeAdjustmentNote('');
    setReconciliationNote('');
    setError(null);
    setStartDate(payPeriod.start_date);
    setEndDate(payPeriod.end_date);
    setAppliedCount(0);
    setRoundingExceptionCount(0);
    setAppliedThisSession(false);
    setSavedImportRefreshFailed(false);
    autoPreviewAttemptedRef.current = false;
    setSources([]);
    setSourceId('');
    setSourcesLoading(true);

    timeTrackingSourcesApi.list()
      .then((res) => {
        if (cancelled || sourceDiscoveryRef.current.current !== sourceDiscoveryScope) return;
        sourceDiscoveryRef.current.loaded = sourceDiscoveryScope;

        const active = res.time_tracking_sources.filter((source) => source.active);
        const eligible = payPeriod.status === 'committed'
          ? active.filter((source) => supportsSourceOperation(source, 'finalized_batch_v2'))
          : active;
        const preferred = eligible.find((source) => source.id === initialSourceId);
        setSources(eligible);
        setSourceId(preferred?.id || eligible[0]?.id || '');
      })
      .catch((err) => {
        if (!cancelled && sourceDiscoveryRef.current.current === sourceDiscoveryScope) setError(err instanceof Error ? err.message : 'Failed to load time tracking sources');
      })
      .finally(() => {
        if (!cancelled && sourceDiscoveryRef.current.current === sourceDiscoveryScope) setSourcesLoading(false);
      });

    return () => {
      cancelled = true;
    };
  }, [activeCompany?.id, initialSourceId, open, payPeriod.id, payPeriod.company_id, payPeriod.start_date, payPeriod.end_date, payPeriod.pay_date, payPeriod.status, sourceDiscoveryScope, setError]);

  const selectedSource = useMemo(
    () => sources.find((source) => source.id === sourceId) || null,
    [sources, sourceId]
  );
  const connectedPaused = selectedSource?.connected_payroll?.enabled === false;
  const selectedSourceSupportsFinalizedBatch = supportsSourceOperation(selectedSource, 'finalized_batch_v2');
  const sourceShortName = selectedSource?.name || 'The time source';
  const isHistoricalReconciliation = payPeriod.status === 'committed';
  const rows = useMemo(() => preview?.processed_payload?.rows || [], [preview]);
  const isFinalizedBatch = preview?.processed_payload?.validation_version === 'payroll_batch_v2';
  const exclusions = preview?.processed_payload?.exclusions || [];
  const negativeAdjustmentCount = Number(preview?.processed_payload?.negative_adjustment_count || 0);
  const alreadyApplied = preview?.status === 'applied';
  const employeeById = useMemo(() => new Map(employees.map((employee) => [employee.id, employee])), [employees]);

  const activeWageRatesFor = (employeeId: number | null | undefined, lookup = employeeById) => {
    const employee = employeeId ? lookup.get(employeeId) : null;
    return (employee?.wage_rates || []).filter((rate) => rate.active !== false && rate.id != null && rate.rate != null);
  };

  const employeeNeedsRateMapping = (employeeId: number | null | undefined) => {
    const employee = employeeId ? employeeById.get(employeeId) : null;
    return employee?.employment_type === 'hourly' ||
      (employee?.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly');
  };

  const requiresCategoryMapping = (employeeId: number | null | undefined, finalized = isFinalizedBatch, lookup = employeeById) => {
    const employee = employeeId ? lookup.get(employeeId) : null;
    const rates = (employee?.wage_rates || []).filter(rate => rate.active !== false && rate.id != null);
    return finalized || rates.length > 1 || rates.some(rate => rate.rate == null);
  };

  const defaultWageRateMappingFor = (row: TimeTrackingPreviewRow, employeeId: number | null, finalized: boolean, lookup = employeeById) => {
    const activeRates = activeWageRatesFor(employeeId, lookup);
    const ratesByLabel = new Map(activeRates.map((rate) => [normalizeMatchKey(rate.label), rate.id ?? null]));
    const onlyRateId = !finalized && !requiresCategoryMapping(employeeId, finalized, lookup) && activeRates.length === 1 ? activeRates[0]?.id ?? null : null;

    return (row.categories || []).reduce<Record<string, number | null>>((acc, category) => {
      if (finalized && category.required_wage_rate_labels?.length) {
        acc[categoryMappingKey(category)] = requiredRuleRate(category.required_wage_rate_labels, activeRates)?.id ?? null;
        return acc;
      }
      if (finalized && category.wage_rate_mapping_error) return acc;
      const backendMatch = activeRates.some((rate) => rate.id === category.employee_wage_rate_id) ? category.employee_wage_rate_id ?? null : null;
      const labelMatch = ratesByLabel.get(normalizeMatchKey(category.name)) ?? ratesByLabel.get(normalizeMatchKey(category.key || '')) ?? null;
      acc[categoryMappingKey(category)] = backendMatch ?? labelMatch ?? onlyRateId;
      return acc;
    }, {});
  };

  const rowCategories = (row: TimeTrackingPreviewRow) => (row.categories || []).filter((category) => (
    isFinalizedBatch
      ? [categoryHours(category), category.regular_hours ?? 0, category.overtime_hours ?? 0].some(hours => hours !== 0)
      : categoryHours(category) > 0
  ));

  // The preview's error describes the saved employee, so recheck the rule for
  // whoever is selected now. Without rule labels only the server can clear it.
  const requiredRateErrorFor = (row: TimeTrackingPreviewRow, category: TimeTrackingPreviewCategory): string | null => {
    const employeeId = mappings.get(row.source_user_id);
    if (!isFinalizedBatch || isHistoricalReconciliation || !employeeId) return null;
    const labels = category.required_wage_rate_labels;
    if (!labels?.length || !employeeById.has(employeeId)) return category.wage_rate_mapping_error ?? null;
    if (!employeeNeedsRateMapping(employeeId) || requiredRuleRate(labels, activeWageRatesFor(employeeId))) return null;
    return `${category.name} requires this employee's active ${labels.join(' or ')} rate; configure that rate before importing`;
  };

  const rowHasRequiredRateError = (row: TimeTrackingPreviewRow): boolean => (
    rowCategories(row).some((category): boolean => requiredRateErrorFor(row, category) !== null)
  );

  const rowWageRateMappingsComplete = (row: TimeTrackingPreviewRow) => {
    if (isHistoricalReconciliation) return true;
    if (rowHasRequiredRateError(row)) return false;
    const employeeId = mappings.get(row.source_user_id) || null;
    if (!employeeNeedsRateMapping(employeeId)) return true;
    const categories = rowCategories(row);
    if (categories.length === 0) return true;

    const activeRates = activeWageRatesFor(employeeId);
    if (!requiresCategoryMapping(employeeId)) return true;
    if (activeRates.length === 0) return false;
    const rowMappings = wageRateMappings.get(row.source_user_id) || {};
    return categories.every((category) => activeRates.some(rate => rate.id === rowMappings[categoryMappingKey(category)]));
  };

  const mappedGrossEstimate = (row: TimeTrackingPreviewRow): number | null => {
    if (!rowWageRateMappingsComplete(row)) return null;
    const employeeId = mappings.get(row.source_user_id);
    if (!employeeNeedsRateMapping(employeeId)) return row.estimated_gross_delta ?? null;
    const rates = activeWageRatesFor(employeeId);
    const selected = wageRateMappings.get(row.source_user_id) || {};
    const multiplier = overtimeMultiplier(employeeId ? employeeById.get(employeeId)?.employment_type : null);
    return rowCategories(row).reduce((sum, category) => {
      const rate = rates.find(candidate => candidate.id === selected[categoryMappingKey(category)]);
      return sum + Number(rate?.rate || 0) * (Number(category.regular_hours || 0) + Number(category.overtime_hours || 0) * multiplier);
    }, 0);
  };

  const effectiveWarningsFor = (row: TimeTrackingPreviewRow) => (row.warnings || []).filter((warning) => {
    if (warning.code === 'unmatched_employee' && mappings.get(row.source_user_id)) return false;
    if (warning.code === 'unmapped_wage_rate' && rowWageRateMappingsComplete(row)) return false;
    if (isHistoricalReconciliation && ['negative_net_hours', 'negative_net_pay_delta'].includes(warning.code)) return false;
    return true;
  });

  const includedPreviewRows = rows.filter((row) => includedRows.has(row.source_user_id));
  const hasRequiredRateError = includedPreviewRows.some(rowHasRequiredRateError);
  const includedRegularHours = includedPreviewRows.reduce((sum, row) => sum + Number(row.regular_hours || 0), 0);
  const includedOvertimeHours = includedPreviewRows.reduce((sum, row) => sum + Number(row.overtime_hours || 0), 0);
  const excludedEntryCount = exclusions.filter(exclusion => Number(exclusion.held_total_hours) > 0).length;
  const excludedHours = exclusions.reduce((sum, exclusion) => sum + Number(exclusion.held_total_hours || 0), 0);
  const mappedIncludedRows = includedPreviewRows.filter((row) => mappings.get(row.source_user_id));
  const includedEmployeeIds = mappedIncludedRows.map((row) => mappings.get(row.source_user_id)).filter((id): id is number => Boolean(id));
  const duplicateEmployeeIds = new Set(includedEmployeeIds.filter((id, index) => includedEmployeeIds.indexOf(id) !== index));
  const rowsNeedingWageRateMapping = mappedIncludedRows.filter((row) => !rowWageRateMappingsComplete(row));
  const rowsNeedingFrontendOnlyWageRateWarning = rowsNeedingWageRateMapping.filter((row) => !(row.warnings || []).some((warning) => warning.code === 'unmapped_wage_rate')).length;
  const warningCount = mappedIncludedRows.reduce((sum, row) => sum + effectiveWarningsFor(row).length, 0) + rowsNeedingFrontendOnlyWageRateWarning;
  const duplicateMappingCount = mappedIncludedRows.filter((row) => duplicateEmployeeIds.has(mappings.get(row.source_user_id) as number)).length;
  const excludedCount = rows.length - includedPreviewRows.length;
  const unmappedIncludedCount = includedPreviewRows.length - mappedIncludedRows.length;
  const readyRows = mappedIncludedRows.filter((row) => (
    effectiveWarningsFor(row).length === 0 &&
    rowWageRateMappingsComplete(row) &&
    !duplicateEmployeeIds.has(mappings.get(row.source_user_id) as number)
  )).length;
  const negativeReviewComplete = negativeAdjustmentCount === 0 ||
    (negativeAdjustmentsReviewed && negativeAdjustmentNote.trim().length >= 10);
  const trimmedReconciliationNote = reconciliationNote.trim();
  const reconciliationNoteTooShort = trimmedReconciliationNote.length > 0 && trimmedReconciliationNote.length < 10;
  const finalizedRowsComplete = includedPreviewRows.length === rows.length &&
    unmappedIncludedCount === 0 &&
    rowsNeedingWageRateMapping.length === 0;
  const canApply = isHistoricalReconciliation
    ? finalizedRowsComplete && duplicateEmployeeIds.size === 0 && reconciliationNote.trim().length >= 10
    : isFinalizedBatch
    ? finalizedRowsComplete && warningCount === 0 && duplicateEmployeeIds.size === 0 && negativeReviewComplete
    : mappedIncludedRows.length > 0 && warningCount === 0 && duplicateEmployeeIds.size === 0;

  const handlePreview = async () => {
    if (loading || correctionBusy || connectedPaused) return;
    if (!selectedSource) {
      setError('Configure an active time tracking source for this client first.');
      return;
    }

    const isCurrentRequest = beginScopedRequest();
    setLoading(true);
    setError(null);
    setCorrection(null);
    setCorrectionReason('');
    setCorrectionAcknowledged(false);
    try {
      const [res, currentEmployees] = await Promise.all([
        payPeriodsApi.previewTimeTrackingImport(payPeriod.id, {
          source_id: selectedSource.id,
          start_date: selectedSourceSupportsFinalizedBatch ? payPeriod.start_date : startDate,
          end_date: selectedSourceSupportsFinalizedBatch ? payPeriod.end_date : endDate,
        }),
        loadEmployees ? loadEmployees() : employees,
      ]);
      if (!isCurrentRequest()) return;
      const currentEmployeeById = new Map(currentEmployees.map((employee) => [employee.id, employee]));
      const finalized = res.import.processed_payload.validation_version === 'payroll_batch_v2';
      const nextMappings = new Map<string, number | null>();
      const nextWageRateMappings: WageRateMappingState = new Map();
      const included = new Set<string>();
      (res.import.processed_payload.rows || []).forEach((row) => {
        // Keep an employee staff picked before going back; the server only knows the saved link.
        const previousRow = rows.find((candidate): boolean => candidate.source_user_id === row.source_user_id);
        const picked = previousRow ? mappings.get(row.source_user_id) : null;
        const employeeId = picked && picked !== previousRow?.employee_id && currentEmployeeById.has(picked) ? picked : row.employee_id;
        nextMappings.set(row.source_user_id, employeeId);
        nextWageRateMappings.set(row.source_user_id, defaultWageRateMappingFor(row, employeeId, finalized, currentEmployeeById));
        included.add(row.source_user_id);
      });
      setRetrievedEmployees({ replaces: providedEmployees, list: currentEmployees });
      setPreview(res.import);
      setMappings(nextMappings);
      setWageRateMappings(nextWageRateMappings);
      setIncludedRows(included);
      setNegativeAdjustmentsReviewed(false);
      setNegativeAdjustmentNote('');
      setStep(res.import.status === 'applied' ? 'done' : 'review');
    } catch (err) {
      if (isCurrentRequest()) setError(err instanceof Error ? err.message : 'Failed to fetch time tracking hours');
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  };

  const handlePreviewRef = useRef(handlePreview);
  handlePreviewRef.current = handlePreview;

  useEffect(() => {
    if (!open || !autoPreview || sourcesLoading || step !== 'select' || !selectedSource || autoPreviewAttemptedRef.current || sourceDiscoveryRef.current.loaded !== sourceDiscoveryScope) return;
    if (initialSourceId && selectedSource.id !== initialSourceId) return;

    autoPreviewAttemptedRef.current = true;
    void handlePreviewRef.current();
  }, [autoPreview, initialSourceId, open, selectedSource, sourceDiscoveryScope, sourcesLoading, step]);

  const reviewCorrection = async (line: ExactTimeCorrectionLine) => {
    if (loading || correctionBusy || !preview) return;
    const isCurrentRequest = beginScopedRequest();
    setCorrectionBusy(true);
    setError(null);
    setCorrection(null);
    setCorrectionReason('');
    setCorrectionAcknowledged(false);
    try {
      const response = await payPeriodsApi.previewTimeTrackingCorrection(payPeriod.id, {
        import_id: preview.id, source_user_id: line.source_user_id,
        source_time_entry_id: line.source_time_entry_id, line_key: line.line_key,
      });
      if (!isCurrentRequest()) return;
      setCorrection(response.correction);
    } catch (err) {
      if (isCurrentRequest()) setError(err instanceof Error ? err.message : 'Could not review the accounting correction');
    } finally { if (isCurrentRequest()) setCorrectionBusy(false); }
  };

  const confirmCorrection = async () => {
    if (loading || correctionBusy || !preview || !correction) return;
    const isCurrentRequest = beginScopedRequest();
    setCorrectionBusy(true);
    setError(null);
    try {
      const response = await payPeriodsApi.confirmTimeTrackingCorrection(payPeriod.id, {
        import_id: preview.id, source_user_id: correction.source_user_id,
        source_time_entry_id: correction.source_time_entry_id, line_key: correction.line_key,
        preview_token: correction.preview_token, reason: correctionReason,
        acknowledge_accounting_only: correctionAcknowledged,
      });
      if (!isCurrentRequest()) return;
      setPreview(response.import);
      setCorrection(null);
      setIncludedRows(new Set(response.import.processed_payload.rows.map((row) => row.source_user_id)));
      setNegativeAdjustmentsReviewed(false);
      setNegativeAdjustmentNote('');
      onCorrectionRecorded?.();
    } catch (err) {
      if (isCurrentRequest()) setError(err instanceof Error ? err.message : 'Could not commit the accounting correction');
    } finally { if (isCurrentRequest()) setCorrectionBusy(false); }
  };

  const refreshCorrectionDelivery = async (disposition: ExactTimeCorrectionDisposition, retry = false) => {
    if (loading || correctionBusy || !preview) return;
    const isCurrentRequest = beginScopedRequest();
    setCorrectionBusy(true);
    setError(null);
    try {
      const params = { import_id: preview.id, disposition_id: disposition.id };
      const response = retry
        ? await payPeriodsApi.retryTimeTrackingCorrectionDelivery(payPeriod.id, params)
        : await payPeriodsApi.timeTrackingCorrectionDelivery(payPeriod.id, params);
      if (!isCurrentRequest()) return;
      setPreview(current => current && ({ ...current, correction_dispositions: (current.correction_dispositions || [])
        .map(row => row.id === response.disposition.id ? response.disposition : row) }));
      onCorrectionRecorded?.();
    } catch (err) {
      if (isCurrentRequest()) setError(err instanceof Error ? err.message : 'Could not refresh the source confirmation');
    } finally { if (isCurrentRequest()) setCorrectionBusy(false); }
  };

  const reloadSavedImport = async (isCurrentRequest = beginScopedRequest()) => {
    setLoading(true);
    try {
      const loaded = await onImportComplete();
      if (isCurrentRequest()) setSavedImportRefreshFailed(!loaded);
    } catch {
      if (isCurrentRequest()) setSavedImportRefreshFailed(true);
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  };

  const handleApply = async () => {
    if (loading || correctionBusy || !preview || !canApply) return;
    const isCurrentRequest = beginScopedRequest();
    setLoading(true);
    setError(null);
    try {
      const applyMappings = rows.map((row) => {
        const employeeId = mappings.get(row.source_user_id) || null;
        const rowRateMappings = wageRateMappings.get(row.source_user_id) || {};
        return {
          source_user_id: row.source_user_id,
          employee_id: employeeId,
          include: includedRows.has(row.source_user_id) && Boolean(employeeId),
          wage_rate_mappings: (isFinalizedBatch ? rowCategories(row) : (row.categories || [])).map((category) => ({
            source_category_id: category.source_category_id,
            source_category_key: category.key,
            source_category_name: category.name,
            source_kind: (category.source_kinds || []).join(',') || null,
            employee_wage_rate_id: rowRateMappings[categoryMappingKey(category)] || null,
          })),
        };
      });
      const response = isHistoricalReconciliation
        ? await payPeriodsApi.reconcileTimeTrackingImport(payPeriod.id, {
          import_id: preview.id,
          mappings: applyMappings.map(({ source_user_id, employee_id }) => ({ source_user_id, employee_id })),
          reconciliation_note: reconciliationNote.trim(),
        })
        : await payPeriodsApi.applyTimeTrackingImport(payPeriod.id, {
          import_id: preview.id,
          mappings: applyMappings,
          acknowledge_negative_adjustments: negativeAdjustmentsReviewed,
          negative_adjustment_note: negativeAdjustmentNote.trim(),
        });
      if (!isCurrentRequest()) return;
      const res = 'data' in response ? response.data : response;

      if (res.results.errors.length > 0) {
        if (isHistoricalReconciliation) {
          setPreview(withReconciliationErrors(res.import, res.results.errors, mappings));
          setError(`Cornerstone could not link this time tracking record. ${res.results.errors.map((item) => item.error).join(' ')}`);
        } else {
          setError('Some rows could not be imported. Resolve the highlighted mappings and try again.');
        }
        return;
      }

      setAppliedCount('applied' in res.results ? res.results.applied.length : res.results.reconciled.length);
      setRoundingExceptionCount('rounding_exceptions' in res.results ? res.results.rounding_exceptions.length : 0);
      setAppliedThisSession(true);
      setPreview(res.import);
      setStep('done');
      await reloadSavedImport(isCurrentRequest);
    } catch (err) {
      if (!isCurrentRequest()) return;
      const message = err instanceof Error ? err.message : 'Failed to apply time tracking import';
      if (isHistoricalReconciliation && preview) {
        const payload = err instanceof ApiError && err.data && typeof err.data === 'object'
          ? err.data as { data?: { source_user_id?: string; employee_id?: number } }
          : null;
        if (payload?.data?.source_user_id || payload?.data?.employee_id != null) {
          setPreview(withReconciliationErrors(preview, [ { ...payload.data, error: message } ], mappings));
        }
        setError(`Cornerstone could not link this time tracking record. ${message}`);
      } else {
        setError(message);
      }
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  };

  if (!open) return null;

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4 sm:p-6">
      <button className="fixed inset-0 cursor-default bg-neutral-950/55" onClick={closeModal} aria-label="Close time import" />
      <div ref={dialogRef} tabIndex={-1} role="dialog" aria-modal="true" aria-labelledby="time-import-title" className="relative z-50 flex max-h-[94dvh] w-full max-w-5xl flex-col overflow-hidden rounded-2xl border border-neutral-200 bg-white shadow-2xl outline-none">
        <header className="flex items-start justify-between gap-3 border-b border-neutral-200 px-4 py-4 sm:px-8 sm:py-6">
          <div className="min-w-0">
            <h2 id="time-import-title" className="text-lg font-semibold tracking-tight text-neutral-950 sm:text-xl">
              {isFinalizedBatch ? 'Review time tracking hours' : 'Import time tracking'}
            </h2>
            <div className="mt-2 text-sm text-neutral-700">
              <div className="break-words font-semibold text-neutral-950">{clientLabel}</div>
              <div>Work period: {formatDateRange(payPeriod.start_date, payPeriod.end_date)}</div>
              <div>Pay date: {formatDate(payPeriod.pay_date)}</div>
            </div>
            <p className="mt-2 max-w-2xl text-xs text-neutral-600">
              {isFinalizedBatch
                ? isHistoricalReconciliation
                  ? 'Link the committed payroll to this cutoff. Pay will stay unchanged.'
                  : 'Review approved source hours, employee links, pay rates and exclusions. Adding hours does not approve payroll or record payment.'
                : 'Pull approved hours from this client’s configured time tracking source.'}
            </p>
          </div>
          <button ref={closeButtonRef} onClick={closeModal} className="shrink-0 rounded-full p-2 text-neutral-500 transition hover:bg-neutral-100 hover:text-neutral-900" aria-label="Close">
            <X className="h-5 w-5" aria-hidden="true" />
          </button>
        </header>
        {connectedPaused && <p role="status" className="px-4 py-3 sm:px-8">Connected payroll is paused. You can continue manual payroll.</p>}

        <div className="flex-1 space-y-4 overflow-y-auto px-4 py-4 sm:px-8 sm:py-6">
          {error && (
            <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error}><AlertTriangle className="mt-2 h-4 w-4 shrink-0" aria-hidden="true" />
              <span>{error}</span></ActionFeedback>
          )}

          {step === 'select' && (
            <div className="space-y-6">
              {sourcesLoading ? (
                <div className="flex items-center gap-2 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-600">
                  <LoaderCircle className="h-4 w-4 animate-spin" aria-hidden="true" />
                  Loading this client’s time tracking source…
                </div>
              ) : sources.length === 0 ? (
                <div className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900">
                  <div className="flex items-start gap-2">
                    <Link2 className="mt-2 h-4 w-4 shrink-0" aria-hidden="true" />
                    <p>No active time tracking source is configured for this client. {isAdmin ? 'Enable one in Time Tracking Source settings, then return to this pay period.' : 'Ask an administrator to configure the client’s time tracking integration.'}</p>
                  </div>
                  {isAdmin && <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    className="mt-4"
                    onClick={() => {
                      closeModal();
                      navigate('/time-tracking-sources');
                    }}
                  >
                    Configure time tracking
                  </Button>}
                </div>
              ) : (
                <>
                  {selectedSource && (
                    <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                      <div className="text-sm font-semibold text-neutral-950">{selectedSource.name}</div>
                      <div className="mt-2 text-sm text-neutral-600">
                        {selectedSourceSupportsFinalizedBatch
                          ? 'Cornerstone will retrieve the one finalized time tracking batch that exactly matches this pay period.'
                          : 'This is the active time source configured for the client.'}
                      </div>
                    </div>
                  )}

                  {selectedSourceSupportsFinalizedBatch ? (
                    <div className="grid gap-4 sm:grid-cols-3">
                      <div className="rounded-xl border border-primary-200 bg-primary-50/60 p-4 sm:col-span-2">
                        <div className="flex items-center gap-2 text-sm font-semibold text-primary-900">
                          <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                          Finalized-batch import
                        </div>
                        <p className="mt-2 text-sm leading-6 text-primary-800">
                          {isHistoricalReconciliation
                            ? 'This is a read-only reconciliation. Cornerstone will verify each employee’s regular and overtime hours before it links the records; payroll values, taxes, deductions, and checks will not change.'
                            : 'Review why each entry is outside this payroll. Late approvals and corrections arrive in a later finalized batch.'}
                        </p>
                      </div>
                      <div className="rounded-xl border border-neutral-200 p-4">
                        <div className="text-xs font-semibold text-neutral-600">Pay period</div>
                        <div className="mt-2 text-sm font-medium text-neutral-900">{payPeriod.start_date}</div>
                        <div className="text-sm text-neutral-500">through {payPeriod.end_date}</div>
                      </div>
                    </div>
                  ) : (
                    <>
                      <div className="grid gap-4 sm:grid-cols-2">
                        <label className="block text-xs font-medium text-neutral-600">
                          Start date
                          <input type="date" value={startDate} onChange={(event) => setStartDate(event.target.value)} className={controlClassName('mt-2')} />
                        </label>
                        <label className="block text-xs font-medium text-neutral-600">
                          End date
                          <input type="date" value={endDate} onChange={(event) => setEndDate(event.target.value)} className={controlClassName('mt-2')} />
                        </label>
                      </div>
                      <div className="rounded-xl border border-primary-200 bg-primary-50/60 p-4 text-sm leading-6 text-primary-800">
                        Cornerstone will fetch the surrounding full workweeks, calculate the weekly overtime split, and import only hours inside this pay period.
                      </div>
                    </>
                  )}
                </>
              )}
            </div>
          )}

          {step === 'review' && preview && (
            <div className="space-y-4">
              {isFinalizedBatch && (
                <div className="flex items-start gap-2 text-xs text-primary-900">
                  <ShieldCheck className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span><span className="font-semibold">Verified cutoff:</span> {formatTimestamp(preview.source_cutoff_at)}</span>
                </div>
              )}

              {!isHistoricalReconciliation && (preview.correction_lines || []).filter((line) => !(preview.correction_dispositions || []).some((done) => done.source_user_id === line.source_user_id && done.source_time_entry_id === line.source_time_entry_id && done.line_key === line.line_key)).map((line) => (
                <section key={`${line.source_user_id}:${line.source_time_entry_id}:${line.line_key}`} aria-label="Source accounting correction" className="rounded-xl border border-warning-200 bg-warning-50 p-4">
                  <p className="text-sm font-semibold">Review source correction: {formatHours(line.regular_hours)} REG / {formatHours(line.overtime_hours)} OT</p>
                  <p className="mt-2 text-sm">Use this review for an accounting-only adjustment against a verified paid payroll. To add signed earnings here, review each employee's combined totals, which must remain nonnegative, and acknowledge the negative corrections below. Adding them keeps separate earning lines and does not replace the original payroll or record a payment or recovery.</p>
                  <Button className="mt-3" variant="outline" disabled={loading || correctionBusy} onClick={() => void reviewCorrection(line)}>Review paid payroll correction</Button>
                </section>
              ))}
              {correction && (
                <section aria-label="Confirm accounting correction" className="space-y-3 rounded-xl border border-warning-300 p-4">
                  <p className="font-semibold">{correction.employee_name} · paid check {correction.original_check_number || 'unassigned'}</p>
                  <p className="text-sm">Paid payroll #{correction.original_pay_period_id}, item #{correction.original_payroll_item_id}. Corrective supplemental pay date: {formatDate(correction.pay_date)}.</p>
                  {correction.frozen_origin_payroll_item_id !== undefined && correction.frozen_origin_payroll_item_id !== correction.original_payroll_item_id && <p className="text-sm">The hours were originally recorded in payroll #{correction.frozen_origin_pay_period_id}, item #{correction.frozen_origin_payroll_item_id}. Payment is recorded in the paid payroll above.</p>}
                  <p className="text-sm">Source entry #{correction.source_time_entry_id}{correction.original_source_time_entry_version != null && correction.source_change.source_time_entry_version != null ? ` · version ${correction.original_source_time_entry_version} → ${correction.source_change.source_time_entry_version}` : ''}: {formatHours(correction.source_change.regular_hours)} REG / {formatHours(correction.source_change.overtime_hours)} OT.</p>
                  <dl className="grid grid-cols-2 gap-2 text-sm">
                    <dt>Gross</dt><dd>{formatCurrency(correction.original.gross_pay)} → {formatCurrency(correction.corrected.gross_pay)} ({formatCurrency(correction.deltas.gross_pay)})</dd>
                    <dt>Social Security delta</dt><dd>{formatCurrency(correction.deltas.social_security_tax)}</dd>
                    <dt>Medicare delta</dt><dd>{formatCurrency(correction.deltas.medicare_tax)}</dd>
                    <dt>Income tax delta</dt><dd>{formatCurrency(correction.deltas.withholding_tax)}</dd>
                    <dt>Net</dt><dd>{formatCurrency(correction.original.net_pay)} → {formatCurrency(correction.corrected.net_pay)} ({formatCurrency(correction.deltas.net_pay)})</dd>
                  </dl>
                  <p className="text-sm font-medium">Accounting correction only. The paid check remains. No new payment or recovery is recorded.</p>
                  <label className="block text-xs">Reason<textarea className="mt-2 w-full rounded-lg border p-2" value={correctionReason} onChange={(event) => setCorrectionReason(event.target.value)} /></label>
                  <label className="flex items-start gap-2 text-xs"><input type="checkbox" checked={correctionAcknowledged} onChange={(event) => setCorrectionAcknowledged(event.target.checked)} />I reviewed the signed adjustment and understand no new payment or recovery is recorded.</label>
                  <Button disabled={correctionBusy || !correctionAcknowledged || correctionReason.trim().length < 10} onClick={() => void confirmCorrection()}>Confirm accounting correction</Button>
                </section>
              )}
              {(preview.correction_dispositions || []).map((done) => (
                <section key={done.id} aria-label="Accounting correction delivery" className="space-y-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm">
                  <p className="font-semibold">Recorded in Payroll supplemental #{done.corrective_pay_period_id}, item #{done.corrective_payroll_item_id}: {formatHours(done.total_hours)} hours.</p>
                  {done.original_payroll_item_id !== undefined && <p>Against paid payroll #{done.original_pay_period_id}, item #{done.original_payroll_item_id}.{done.frozen_origin_payroll_item_id !== undefined && done.frozen_origin_payroll_item_id !== done.original_payroll_item_id && ` The hours were originally recorded in payroll #${done.frozen_origin_pay_period_id}, item #${done.frozen_origin_payroll_item_id}.`}</p>}
                  <p>No new payment or recovery recorded. The accounting entry is already posted; refresh or retry only its source confirmation.</p>
                  {done.verification_error ? (
                    <div role="alert" className="rounded-lg border border-warning-200 bg-warning-50 p-2 text-warning-900">
                      <p className="font-semibold">Accounting correction needs review. Current source or payroll proof could not be verified.</p>
                      <p>{done.verification_error}</p>
                      <p>The stored posting and receipt remain available for review. No new payment or recovery is recorded.</p>
                    </div>
                  ) : done.source_receipt?.status === 'confirmed' ? (
                    <p className="font-medium text-success-800">Source confirmation verified · {formatTimestamp(done.source_receipt.confirmed_at)}</p>
                  ) : done.source_receipt?.status === 'error' ? (
                    <div className="rounded-lg border border-warning-200 bg-warning-50 p-2 text-warning-900">
                      <p className="font-semibold">Source confirmation needs attention.</p>
                      <p>{done.source_receipt.error || 'The exact accounting receipt could not be verified.'}</p>
                    </div>
                  ) : <p className="text-neutral-700">Source confirmation pending.{done.source_receipt?.queued_at ? ` Queued ${formatTimestamp(done.source_receipt.queued_at)}.` : ''}</p>}
                  <div className="flex flex-wrap gap-2">
                    {correctionCompanyId && Number.isSafeInteger(done.corrective_pay_period_id) && done.corrective_pay_period_id > 0
                      && Number.isSafeInteger(done.corrective_payroll_item_id) && done.corrective_payroll_item_id > 0 && (
                        <Link className="inline-flex min-h-11 items-center rounded-xl border border-primary-200 px-3 font-semibold text-primary-800 hover:bg-primary-50"
                          to={payrollItemPath(correctionCompanyId, done.corrective_pay_period_id, done.corrective_payroll_item_id, {
                            returnTo: safeInternalReturnPath(payRunPath(correctionCompanyId, payPeriod.id, 'work'), '/app'),
                          })}>View correction</Link>
                      )}
                    <Button variant="outline" size="sm" disabled={loading || correctionBusy} onClick={() => void refreshCorrectionDelivery(done)}>Refresh source confirmation</Button>
                    {done.source_receipt?.can_retry && <Button variant="outline" size="sm" disabled={loading || correctionBusy} onClick={() => void refreshCorrectionDelivery(done, true)}>Retry source confirmation</Button>}
                  </div>
                </section>
              ))}
              <section aria-label="Hours included in this review" className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                <div className="grid grid-cols-2 gap-3">
                  <div>
                    <div className="text-xs font-medium text-neutral-600">Regular hours</div>
                    <div className="mt-1 font-mono text-lg font-semibold text-neutral-950">{formatHours(includedRegularHours)}</div>
                  </div>
                  <div>
                    <div className="text-xs font-medium text-neutral-600">Overtime hours</div>
                    <div className="mt-1 font-mono text-lg font-semibold text-neutral-950">{formatHours(includedOvertimeHours)}</div>
                  </div>
                </div>
                <p className="mt-2 text-xs text-neutral-600">
                  {includedPreviewRows.length} employee rows included · {readyRows} mappings ready
                  {excludedCount > 0 && ` · ${excludedCount} skipped`}
                  {unmappedIncludedCount > 0 && ` · ${unmappedIncludedCount} unmapped`}
                  {warningCount > 0 && ` · ${warningCount} warning${warningCount === 1 ? '' : 's'}`}
                </p>
                {!isFinalizedBatch && <p className="mt-1 text-xs text-neutral-600">OT window: {formatDateRange(preview.fetch_start_date, preview.fetch_end_date)}</p>}
              </section>

              {isFinalizedBatch && excludedEntryCount > 0 && (
                <p className="rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2 text-xs text-neutral-700">
                  <span className="font-semibold">{excludedEntryCount} excluded {excludedEntryCount === 1 ? 'entry' : 'entries'} · {formatHours(excludedHours)} hours outside this payroll.</span> See entry details below.
                </p>
              )}

              {(warningCount > 0 || unmappedIncludedCount > 0 || duplicateMappingCount > 0 || rowsNeedingWageRateMapping.length > 0) && (
                <div className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm leading-6 text-warning-900">
                  {isFinalizedBatch
                    ? 'Resolve the issues shown below before applying. Finalized time tracking rows cannot be skipped. The source’s exclusions are shown separately.'
                    : 'Resolve included employee and earning-type mappings before applying. Ordinary import rows may be skipped when they should not be added to this payroll.'}
                </div>
              )}

              <div className="space-y-4">
                {rows.length === 0 && (
                  <div className="rounded-2xl border border-neutral-200 bg-neutral-50 p-6 text-center">
                    <CheckCircle2 className="mx-auto h-6 w-6 text-success-600" aria-hidden="true" />
                    <div className="mt-2 font-semibold text-neutral-900">No payable employee adjustments</div>
                    <p className="mt-2 text-sm text-neutral-600">
                      {isFinalizedBatch
                        ? 'This finalized batch can still be recorded as applied, preserving its cutoff and exclusions.'
                        : 'This source returned no payable rows for the selected dates. No employee hours need to be applied.'}
                    </p>
                  </div>
                )}

                {rows.map((row) => {
                  const included = includedRows.has(row.source_user_id);
                  const mappedEmployeeId = mappings.get(row.source_user_id) || null;
                  const mapped = Boolean(mappedEmployeeId);
                  const duplicateMapping = mappedEmployeeId != null && duplicateEmployeeIds.has(mappedEmployeeId);
                  const effectiveWarnings = effectiveWarningsFor(row);
                  const activeWageRates = activeWageRatesFor(mappedEmployeeId);
                  const categories = rowCategories(row);
                  const rowRateError = rowHasRequiredRateError(row);
                  const lacksActiveWageRates = Boolean(!isHistoricalReconciliation && requiresCategoryMapping(mappedEmployeeId) && included && mapped &&
                    employeeNeedsRateMapping(mappedEmployeeId) && categories.length > 0 && activeWageRates.length === 0);
                  const needsRateMapping = !isHistoricalReconciliation && included && mapped && employeeNeedsRateMapping(mappedEmployeeId) && categories.length > 0 &&
                    requiresCategoryMapping(mappedEmployeeId);
                  const rowRateMappings = wageRateMappings.get(row.source_user_id) || {};
                  // Contractors earn the contract rate for every hour, so the
                  // source's over-40 split is shown only as a quiet note.
                  const contractorRow = mappedEmployeeId != null && employeeById.get(mappedEmployeeId)?.employment_type === 'contractor';
                  const sourceOvertimeHours = Number(row.overtime_hours || 0);

                  return (
                    <article key={row.source_user_id} className={`rounded-2xl border p-4 sm:p-6 ${!included ? 'border-neutral-200 bg-neutral-50 opacity-70' : effectiveWarnings.length || !mapped || duplicateMapping ? 'border-warning-200 bg-warning-50/40' : 'border-neutral-200 bg-white'}`}>
                      <div className="flex flex-col gap-4 lg:flex-row lg:items-start lg:justify-between">
                        <div className="min-w-0 flex-1">
                          <div className="flex flex-wrap items-center gap-2">
                            {!isFinalizedBatch && (
                              <label className="inline-flex items-center gap-2 text-xs font-semibold text-neutral-600">
                                <input
                                  type="checkbox"
                                  checked={included}
                                  onChange={(event) => setIncludedRows((previous) => {
                                    const next = new Set(previous);
                                    if (event.target.checked) next.add(row.source_user_id); else next.delete(row.source_user_id);
                                    return next;
                                  })}
                                  className="rounded border-neutral-300"
                                />
                                Include
                              </label>
                            )}
                            <h3 className="font-semibold text-neutral-950">{row.source_display_name}</h3>
                            {Object.entries(row.source_kind_counts || {}).map(([kind, count]) => Number(count) > 0 && (
                              <span key={kind} className="rounded-full bg-neutral-100 px-2 text-xs font-semibold text-neutral-700">{count} time {Number(count) === 1 ? 'entry' : 'entries'} · {kind === 'carryover' ? 'Prior-period hours' : kind === 'current' ? 'Current-period hours' : kind.replaceAll('_', ' ')}</span>
                            ))}
                            {priorWorkDates(row) && <p className="basis-full break-words text-xs font-medium text-primary-800">Prior-period work dates: {priorWorkDates(row)}</p>}
                          </div>
                          {row.source_email && <div className="mt-2 text-xs text-neutral-600">{row.source_email}</div>}

                          {contractorRow ? (
                            <>
                              <div className="mt-4 w-fit min-w-32 rounded-lg bg-neutral-50 p-2">
                                <div className="text-xs font-semibold text-neutral-600">Hours</div>
                                <div className="mt-2 font-mono text-sm font-semibold text-neutral-950">{formatHours(contractHours(row))}</div>
                              </div>
                              {sourceOvertimeHours > 0 && (
                                <p className="mt-2 max-w-md text-xs leading-5 text-neutral-600">
                                  {sourceShortName} counted {formatHours(sourceOvertimeHours)} hours over 40 this period. Contractors are paid the contract rate for every hour.
                                </p>
                              )}
                            </>
                          ) : (
                            <div className="mt-4 grid grid-cols-3 gap-2 sm:max-w-md">
                              <div className="rounded-lg bg-neutral-50 p-2">
                                <div className="text-xs font-semibold text-neutral-600">Regular</div>
                                <div className="mt-2 font-mono text-sm text-neutral-900">{formatHours(row.regular_hours)}</div>
                              </div>
                              <div className="rounded-lg bg-neutral-50 p-2">
                                <div className="text-xs font-semibold text-neutral-600">Overtime</div>
                                <div className="mt-2 font-mono text-sm text-neutral-900">{formatHours(row.overtime_hours)}</div>
                              </div>
                              <div className="rounded-lg bg-neutral-50 p-2">
                                <div className="text-xs font-semibold text-neutral-600">Total</div>
                                <div className="mt-2 font-mono text-sm font-semibold text-neutral-950">{formatHours(row.total_hours)}</div>
                              </div>
                            </div>
                          )}
                          {isFinalizedBatch && !isHistoricalReconciliation && !rowRateError && (
                            <div className="mt-2 text-xs font-medium text-neutral-600">
                              Estimated Cornerstone gross adjustment: <span className="font-mono text-neutral-900">{mappedGrossEstimate(row) == null ? 'Select earning types to estimate' : formatCurrency(mappedGrossEstimate(row)!)}</span>
                            </div>
                          )}
                        </div>

                        <label className="block min-w-0 text-xs font-medium text-neutral-600 lg:w-72">
                          Payroll employee
                          <select
                            value={mappedEmployeeId ?? ''}
                            onChange={(event) => {
                              const nextEmployeeId = event.target.value ? Number(event.target.value) : null;
                              setMappings((previous) => new Map(previous).set(row.source_user_id, nextEmployeeId));
                              setWageRateMappings((previous) => {
                                const next = new Map(previous);
                                next.set(row.source_user_id, defaultWageRateMappingFor(row, nextEmployeeId, Boolean(isFinalizedBatch)));
                                return next;
                              });
                            }}
                            disabled={!included}
                            className={controlClassName('mt-2')}
                          >
                            <option value="">Select employee</option>
                            {employees.map((employee) => (
                              <option key={employee.id} value={employee.id}>{[employee.first_name, employee.last_name].filter(Boolean).join(' ')}</option>
                            ))}
                          </select>
                          <span className="mt-2 block text-xs font-normal text-neutral-600">
                            {row.match_method === 'saved_mapping'
                              ? 'Confirmed saved link'
                              : row.suggested_employee_name
                                ? `Suggestion: ${row.suggested_employee_name} · same ${row.suggestion_method || 'identity'} · confirm before importing`
                                : 'No confirmed payroll link'}
                          </span>
                        </label>
                      </div>

                      {categories.length > 0 && (
                        <div className="mt-4 border-t border-neutral-200 pt-4">
                          <div className="text-xs font-semibold text-neutral-600">
                            {isHistoricalReconciliation ? 'Hours by pay type' : 'Hours and pay rates'}
                          </div>
                          <div className="mt-2 grid gap-2 lg:grid-cols-2">
                            {categories.map((category) => {
                              const requiredRateError = requiredRateErrorFor(row, category);
                              const selectedRateId = rowRateMappings[categoryMappingKey(category)] ?? category.employee_wage_rate_id;
                              const selectedRate = activeWageRates.find((rate) => rate.id === selectedRateId);
                              const selectedRateCents = selectedRate
                                ? Math.round(Number(selectedRate.rate || 0) * 100)
                                : category.payroll_rate_cents;

                              return (
                              <div key={categoryMappingKey(category)} className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                                <div className="flex flex-wrap items-start justify-between gap-2">
                                  <div>
                                    <div className="text-sm font-semibold text-neutral-900">{category.name}</div>
                                    <div className="mt-2 text-xs text-neutral-600">
                                      {!isHistoricalReconciliation && !requiredRateError && <>{formatRate(selectedRateCents)} · </>}
                                      {contractorRow
                                        ? <>{formatHours(contractHours(category))} hrs</>
                                        : <>{formatHours(category.regular_hours)} reg / {formatHours(category.overtime_hours)} OT</>}
                                    </div>
                                  </div>
                                  {(category.source_kinds || []).map((kind) => (
                                    <span key={kind} className="rounded-full bg-white px-2 text-xs font-semibold text-neutral-600">{kind === 'carryover' ? 'Prior-period hours' : kind === 'current' ? 'Current-period hours' : 'Correction'}</span>
                                  ))}
                                </div>
                                {Boolean(category.original_work_dates?.length) && <p className="mt-2 break-words text-xs font-medium text-neutral-700">Worked: {[...new Set(category.original_work_dates)].sort().map(date => formatDate(date)).join('; ')}</p>}
                                {requiredRateError && (
                                  <div className="mt-4 space-y-2 rounded-lg border border-warning-200 bg-warning-50 p-2 text-xs text-warning-900">
                                    <p className="font-medium">{requiredRateError}.</p>
                                    <p>Add the required rate to the employee’s pay rates, or ask your administrator to change the category rule for the source listed in Time-clock connections.</p>
                                  </div>
                                )}
                                {!requiredRateError && needsRateMapping && lacksActiveWageRates && (
                                  <p className="mt-4 rounded-lg border border-warning-200 bg-warning-50 p-2 text-xs font-medium text-warning-900">
                                    Add an active wage rate with an amount for this employee before importing.
                                  </p>
                                )}
                                {!requiredRateError && needsRateMapping && !lacksActiveWageRates && (
                                  <label className="mt-4 block text-xs font-medium text-neutral-600">
                                    Payroll earning type
                                    <select
                                      value={rowRateMappings[categoryMappingKey(category)] ?? ''}
                                      onChange={(event) => setWageRateMappings((previous) => {
                                        const next = new Map(previous);
                                        next.set(row.source_user_id, {
                                          ...(next.get(row.source_user_id) || {}),
                                          [categoryMappingKey(category)]: event.target.value ? Number(event.target.value) : null,
                                        });
                                        return next;
                                      })}
                                      className="mt-2 w-full rounded-lg border border-neutral-300 bg-white px-2 py-2 text-xs"
                                    >
                                      <option value="">Select earning type</option>
                                      {activeWageRates.map((rate) => (
                                        <option key={rate.id} value={rate.id}>{rate.label} (${Number(rate.rate || 0).toFixed(2)}/hr)</option>
                                      ))}
                                    </select>
                                  </label>
                                )}
                              </div>
                              );
                            })}
                          </div>
                        </div>
                      )}

                      <div className="mt-4 flex flex-wrap items-center gap-2">
                        {!included ? (
                          <span className="rounded-full bg-neutral-100 px-2 py-2 text-xs font-semibold text-neutral-700">Skipped</span>
                        ) : !mapped ? (
                          <span className="rounded-full bg-warning-100 px-2 py-2 text-xs font-semibold text-warning-900">Employee mapping required</span>
                        ) : duplicateMapping ? (
                          <span className="rounded-full bg-danger-100 px-2 py-2 text-xs font-semibold text-danger-800">Duplicate payroll employee</span>
                        ) : rowRateError ? (
                          <span className="rounded-full bg-warning-100 px-2 py-2 text-xs font-semibold text-warning-900">Required pay rate missing</span>
                        ) : lacksActiveWageRates ? (
                          <span className="rounded-full bg-warning-100 px-2 py-2 text-xs font-semibold text-warning-900">Active wage rate required</span>
                        ) : !rowWageRateMappingsComplete(row) ? (
                          <span className="rounded-full bg-warning-100 px-2 py-2 text-xs font-semibold text-warning-900">Earning type mapping required</span>
                        ) : effectiveWarnings.length > 0 ? (
                          effectiveWarnings.map((warning, index) => (
                            <span key={`${warning.code}-${index}`} className="rounded-full bg-warning-100 px-2 py-2 text-xs font-semibold text-warning-900">{warning.message}</span>
                          ))
                        ) : (
                          <span className="inline-flex items-center gap-2 rounded-full bg-success-100 px-2 py-2 text-xs font-semibold text-success-800">
                            <CheckCircle2 className="h-3.5 w-3.5" aria-hidden="true" /> Mappings ready
                          </span>
                        )}
                      </div>
                    </article>
                  );
                })}
              </div>

              {isFinalizedBatch && exclusions.length > 0 && (
                <section className="rounded-2xl border border-neutral-200 bg-neutral-50 p-4 sm:p-6">
                  <div className="flex items-center gap-2">
                    <Clock3 className="h-4 w-4 text-neutral-600" aria-hidden="true" />
                    <h3 className="font-semibold text-neutral-950">Entries outside this payroll</h3>
                  </div>
                  <div className="mt-4 grid gap-2 lg:grid-cols-2">
                    {exclusions.map((exclusion) => (
                      <div key={`${exclusion.source_time_entry_id}-${exclusion.reason}`} className="rounded-xl border border-neutral-200 bg-white p-4">
                        <div className="flex flex-wrap items-start justify-between gap-2">
                          <div className="min-w-0 break-words">
                            <div className="text-sm font-semibold text-neutral-900">{exclusion.display_name || exclusion.source_user_id}</div>
                            <div className="mt-2 text-xs text-neutral-600">{exclusion.original_work_date} · {exclusion.category?.name || 'Uncategorized'}</div>
                          </div>
                          <span className="rounded-full bg-neutral-100 px-2 text-xs font-semibold text-neutral-700">{exclusion.exclusion_category ? exclusionCategoryLabels[exclusion.exclusion_category] : 'Excluded'}</span>
                        </div>
                        <p className="mt-2 break-words text-xs text-neutral-600">
                          <span>{formatHours(exclusion.held_total_hours)} hours outside this payroll</span> · <span>{formatExclusionReason(exclusion.reason)}</span>
                        </p>
                      </div>
                    ))}
                  </div>
                </section>
              )}

              {isFinalizedBatch && (
                <details className="rounded-xl border border-neutral-200 bg-neutral-50 text-sm">
                  <summary className="cursor-pointer rounded-xl px-4 py-3 font-medium text-neutral-700 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-600">
                    Technical details
                  </summary>
                  <dl className="grid min-w-0 gap-4 border-t border-neutral-200 p-4 sm:grid-cols-2">
                    <div className="min-w-0">
                      <dt className="text-xs font-semibold text-neutral-600">Batch ID</dt>
                      <dd className="mt-1 break-all font-mono text-xs text-neutral-950">{preview.external_batch_id || 'Unavailable'}</dd>
                    </div>
                    <div>
                      <dt className="text-xs font-semibold text-neutral-600">Contract version</dt>
                      <dd className="mt-1 break-all text-neutral-950">{preview.contract_version || 'Unavailable'}</dd>
                    </div>
                    <div>
                      <dt className="text-xs font-semibold text-neutral-600">Cutoff</dt>
                      <dd className="mt-1 text-neutral-950">{formatTimestamp(preview.source_cutoff_at)}</dd>
                    </div>
                    <div>
                      <dt className="text-xs font-semibold text-neutral-600">Finalized</dt>
                      <dd className="mt-1 text-neutral-950">{formatTimestamp(preview.processed_payload.finalized_at)}</dd>
                    </div>
                    <div className="min-w-0 sm:col-span-2">
                      <dt className="text-xs font-semibold text-neutral-600">SHA-256</dt>
                      <dd className="mt-1 break-all font-mono text-xs leading-5 text-neutral-950">{preview.external_batch_checksum || 'Unavailable'}</dd>
                    </div>
                  </dl>
                </details>
              )}

              {isFinalizedBatch && !isHistoricalReconciliation && negativeAdjustmentCount > 0 && (
                <section className="rounded-2xl border border-warning-300 bg-warning-50 p-4 sm:p-6">
                  <div className="flex items-center gap-2 font-semibold text-warning-950">
                    <History className="h-4 w-4" aria-hidden="true" />
                    Negative corrections require review
                  </div>
                  <p className="mt-2 text-sm leading-6 text-warning-900">
                    This batch contains {negativeAdjustmentCount} negative adjustment{negativeAdjustmentCount === 1 ? '' : 's'}. Confirm that the reversals and replacement lines are expected before applying them.
                  </p>
                  <label className="mt-4 flex items-start gap-4 text-xs font-medium text-warning-950">
                    <input type="checkbox" checked={negativeAdjustmentsReviewed} onChange={(event) => setNegativeAdjustmentsReviewed(event.target.checked)} className="mt-2 rounded border-warning-400" />
                    I reviewed the negative corrections and their replacement lines.
                  </label>
                  <label className="mt-4 block text-xs font-medium text-warning-950">
                    Review note
                    <textarea
                      value={negativeAdjustmentNote}
                      onChange={(event) => setNegativeAdjustmentNote(event.target.value)}
                      rows={3}
                      placeholder="Describe what you verified (minimum 10 characters)"
                      className="mt-2 w-full rounded-xl border border-warning-300 bg-white px-4 py-2 text-sm text-neutral-900"
                    />
                  </label>
                </section>
              )}

              {isHistoricalReconciliation && (
                <section className="rounded-2xl border border-primary-200 bg-primary-50/50 p-4 sm:p-6">
                  <div className="flex items-center gap-2 font-semibold text-primary-950">
                    <History className="h-4 w-4" aria-hidden="true" /> Historical reconciliation note
                  </div>
                  <p className="mt-2 text-sm leading-6 text-primary-800">Explain what was compared. Cornerstone will refuse the link if any mapped employee’s regular or overtime hours differ from time tracking.</p>
                  <label htmlFor="reconciliation-note" className="mt-4 block text-xs font-medium text-primary-950">
                    Audit note
                  </label>
                  <textarea
                    id="reconciliation-note"
                    value={reconciliationNote}
                    onChange={(event) => setReconciliationNote(event.target.value)}
                    rows={3}
                    minLength={10}
                    aria-describedby="reconciliation-note-help"
                    aria-invalid={reconciliationNoteTooShort}
                    placeholder="Example: Compared committed Aug 1–15 payroll to finalized time tracking cutoff"
                    className="mt-2 w-full rounded-xl border border-primary-300 bg-white px-4 py-4 text-sm text-neutral-900"
                  />
                  <p id="reconciliation-note-help" className={`mt-2 text-xs ${reconciliationNoteTooShort ? 'text-danger-700' : 'text-primary-700'}`}>
                    {reconciliationNoteTooShort ? 'Enter at least 10 characters before linking the records.' : 'Required: briefly explain what records you compared (minimum 10 characters).'}
                  </p>
                </section>
              )}
            </div>
          )}

          {step === 'done' && (
            <div className="py-10 text-center">
              <CheckCircle2 className="mx-auto h-12 w-12 text-success-600" aria-hidden="true" />
              <h3 className="mt-4 text-lg font-semibold text-neutral-950">
                {!appliedThisSession && alreadyApplied ? 'These time tracking hours are already linked' : isHistoricalReconciliation ? 'Historical payroll linked' : isFinalizedBatch ? 'Time tracking hours added to payroll' : 'Time tracking imported'}
              </h3>
              <p className="mt-2 text-sm text-neutral-600">
                {loading ? 'Loading the saved payroll before review…' : savedImportRefreshFailed ? 'The source import is saved. Payroll review is waiting for a current screen reload.' : !appliedThisSession && alreadyApplied
                  ? `Cornerstone recorded this batch on ${formatTimestamp(preview?.applied_at)}. Its hours were not imported again.`
                  : isHistoricalReconciliation
                  ? `${appliedCount} employee record${appliedCount === 1 ? '' : 's'} reconciled. No payroll amounts were changed.${roundingExceptionCount > 0 ? ` ${roundingExceptionCount} documented legacy rounding exception${roundingExceptionCount === 1 ? ' was' : 's were'} recorded.` : ''}`
                  : appliedCount === 0
                  ? isFinalizedBatch
                    ? 'The empty finalized batch and its audit evidence were recorded without adding employee hours.'
                    : 'No employee rows were applied. This can be valid when every ordinary import row was skipped.'
                  : `${appliedCount} employee row${appliedCount === 1 ? '' : 's'} applied. Run payroll to calculate taxes and deductions.`}
              </p>
              {savedImportRefreshFailed && (
                <div role="alert" className="mx-auto mt-5 max-w-xl rounded-xl border border-warning-300 bg-warning-50 p-4 text-left text-sm text-warning-950">
                  <p className="font-semibold">The import was saved, but payroll could not refresh.</p>
                  <p className="mt-1">Reload the saved payroll before calculating, approving or committing. These source hours are already recorded; do not import them again.</p>
                  <Button className="mt-3 min-h-11" variant="outline" disabled={loading} onClick={() => void reloadSavedImport()}>{loading ? 'Reloading…' : 'Reload saved payroll'}</Button>
                </div>
              )}
              {isFinalizedBatch && (
                <div className="mx-auto mt-5 max-w-xl rounded-xl border border-primary-200 bg-primary-50/60 p-4 text-left text-sm leading-6 text-primary-900">
                  <div className="font-semibold">What happens next</div>
                  <p className="mt-1">
                    {isHistoricalReconciliation
                      ? 'Cornerstone recorded the existing payroll link and is delivering the acknowledgement to time tracking. If delivery is interrupted, it will retry automatically until confirmed. Payment is reported separately only when the check is prepared and then delivered.'
                      : 'Cornerstone queues an import acknowledgement for time tracking. When this payroll is committed, Cornerstone sends a separate committed status. Importing hours does not by itself mean payment was issued.'}
                  </p>
                  {preview?.source_processing_sync_error && <p className="mt-2 text-danger-700">Time tracking status delivery is retrying automatically: {preview.source_processing_sync_error}</p>}
                </div>
              )}
            </div>
          )}
        </div>

        <footer className="flex flex-col-reverse gap-3 border-t border-neutral-200 bg-neutral-50 px-4 py-3 sm:flex-row sm:justify-end sm:px-8">
          {step === 'select' && (
            <>
              <Button variant="outline" onClick={closeModal}>Cancel</Button>
              <Button onClick={handlePreview} disabled={connectedPaused || loading || correctionBusy || !sourceId || sources.length === 0}>{loading ? 'Retrieving…' : selectedSourceSupportsFinalizedBatch ? 'Retrieve Finalized Batch' : 'Fetch Hours'}</Button>
            </>
          )}
          {step === 'review' && (
            <>
              {hasRequiredRateError && (
                <p id={requiredRateErrorId} className="order-last text-xs text-warning-900 sm:order-none sm:mr-auto sm:self-center">
                  An employee is missing a pay rate required by a company category rule. Fix the issue shown above and retrieve the batch again.
                </p>
              )}
              <Button variant="outline" disabled={loading || correctionBusy} onClick={() => { if (!loading && !correctionBusy) { requestGenerationRef.current += 1; setCorrection(null); setCorrectionReason(''); setCorrectionAcknowledged(false); setStep('select'); } }}>Back</Button>
              <Button onClick={handleApply} aria-describedby={hasRequiredRateError ? requiredRateErrorId : undefined} disabled={connectedPaused || loading || correctionBusy || !canApply}>{loading ? 'Saving…' : isHistoricalReconciliation ? 'Verify & Link time tracking Record' : isFinalizedBatch ? 'Add time tracking Hours to Payroll' : 'Apply Import'}</Button>
            </>
          )}
          {step === 'done' && <Button onClick={closeModal}>Close</Button>}
        </footer>
      </div>
    </div>
  );
}
