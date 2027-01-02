import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import { Link, useSearchParams } from 'react-router';
import {
  ArrowUpRight,
  CheckCircle2,
  Clock,
  Download,
  FilePlus2,
  FileText,
  Link2,
  Lock,
  RefreshCw,
  Upload,
  XCircle,
} from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import {
  CawrAndW2cEditor,
  CertificationsSummaryPanel,
  Part2CertificationsEditor,
} from '@/components/form-941x/CertificationsAndCawrPanel';
import { DispositionPanel } from '@/components/form-941x/DispositionPanel';
import { FilingSubmissionPanel } from '@/components/form-941x/FilingSubmissionPanel';
import { PairedGroupBanner, SplitIntoPairedGroupPanel } from '@/components/form-941x/PairedGroupPanel';
import { ScheduleBEditorPanel, ScheduleBSummaryPanel } from '@/components/form-941x/ScheduleBPanel';
import { useCompany } from '@/contexts/CompanyContext';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import {
  form941xApi,
  type ExternalOriginalReferenceInput,
  type Form941xAmendedScheduleBInput,
  type Form941xCapBasis,
  type Form941xCawrCertification,
  type Form941xDetail,
  type Form941xDisposition,
  type Form941xFilingDateBasis,
  type Form941xInput,
  type Form941xInterestFreeExclusion,
  type Form941xLineDefinition,
  type Form941xLineInput,
  type Form941xLineKey,
  type Form941xMeta,
  type Form941xOriginalFilingRecord,
  type Form941xPairedGroupResponse,
  type Form941xPart2Certifications,
  type Form941xPostmarkProof,
  type Form941xPostmarkProofType,
  type Form941xPreview,
  type Form941xProcessType,
  type Form941xRecoveryKind,
  type Form941xStatus,
  type Form941xStatuteEvaluation,
  type Form941xSummary,
} from '@/services/form-941x';

const PROCESS_LABELS: Record<Form941xProcessType, string> = {
  underreported: 'Underreported (Adjustment)',
  overreported_adjustment: 'Overreported (Adjustment)',
  overreported_claim: 'Overreported (Claim)',
};

const STATUS_LABELS: Record<Form941xStatus, string> = {
  draft: 'Draft',
  reviewed: 'Reviewed',
  ready_to_file: 'Ready to file',
  filed: 'Filed',
  voided: 'Voided',
};

const DISPOSITION_LABELS: Record<Form941xDisposition, string> = {
  pending: 'Pending IRS disposition',
  applied_as_filed: 'Applied as filed',
  partially_allowed: 'Partially allowed',
  denied: 'Denied',
  withdrawn_or_resolved: 'Withdrawn or resolved',
  abandoned_unfiled: 'Abandoned (never filed)',
};

const POSTMARK_PROOF_LABELS: Record<Form941xPostmarkProofType, string> = {
  usps_postmark: 'USPS postmark',
  certified_registered_mail: 'Certified or registered mail',
  irs_designated_pds: 'IRS-designated private delivery service',
  electronic_submission_timestamp: 'Electronic submission timestamp',
};

const INTEREST_FREE_EXCLUSION_LABELS: Record<Form941xInterestFreeExclusion, string> = {
  irs_notice_and_demand: 'IRS notice and demand for the tax',
  irs_examination: 'Issue raised in an IRS examination of a prior return period',
  knowing_underreporting: 'Knowing underreporting of the tax',
  irc_7436_worker_classification: 'IRC §7436 worker classification determination',
};

const CAP_BASIS_LABELS: Record<Form941xCapBasis, string> = {
  active_section_6511c_consent: 'Active §6511(c) consent agreement cap',
  section_6511b2_three_year_lookback: '§6511(b)(2) 3-year lookback',
  section_6511b2_two_year_lookback: '§6511(b)(2) 2-year lookback',
  unpaid_abatement_not_applicable: 'Not applicable (unpaid tax abatement)',
  expired: 'Refund statute expired',
  manual_cpa_review: 'Manual CPA review required',
};

const FILING_DATE_BASIS_LABELS: Record<Form941xFilingDateBasis, string> = {
  section_7502_postmark: '§7502 postmark / submission date',
  actual_filing_date: 'Recorded filing date',
  expected_filing_date: 'Expected filing date',
  current_chst_date: 'Today (ChST)',
};

const INTEREST_FREE_CHECK_LABELS: Record<string, string> = {
  open_assessment_period: 'Open assessment period',
  timely_by_discovery_due_date: 'Timely by discovery due date',
  full_payment_by_filing: 'Full tax payment remitted by filing',
  no_statutory_exclusion: 'No statutory interest-free exclusion',
};

const FIT_LINES: Form941xLineKey[] = ['line_6_fit_wages', 'line_7_fit_withheld'];
const LEAVE_LINES: Form941xLineKey[] = ['line_9_qualified_sick_leave', 'line_10_qualified_family_leave'];
// IRS Form 941-X instructions: Lines 9-10 cover leave taken after March 31, 2020 (Q2 2020) through 2023.
const LEAVE_LAST_TAX_YEAR = 2023;
// Form 941-SS was discontinued after Q4 2023.
const FORM_941SS_LAST_TAX_YEAR = 2023;

function leaveLinesApply(taxYear: number, quarter: number) {
  if (taxYear === 2020) return quarter >= 2;
  return taxYear > 2020 && taxYear <= LEAVE_LAST_TAX_YEAR;
}

function parseAmount(value: string | undefined) {
  const text = value?.trim().replace(/,/g, '') ?? '';
  return text && Number.isFinite(Number(text)) ? Number(text) : null;
}

/**
 * IRS Form 941-X instructions: on a mixed split, the employer share covers the
 * entire Column 3 change and the employee share only the part repaid to (or
 * consented to by) employees, between Column 3 and 0.00.
 */
function mixedShareProblems(line: Form941xLineInput, difference: string | undefined) {
  const column3 = parseAmount(difference);
  if (line.share_split !== 'mixed' || column3 === null || column3 === 0) return {};
  const employer = parseAmount(line.employer_share_wage_delta);
  const employee = parseAmount(line.employee_share_wage_delta);
  return {
    employer: employer !== null && employer !== column3
      ? `Must equal Column 3 (${formatForm941xMoney(difference)}): the employer share covers the entire change.`
      : undefined,
    employee: employee !== null && (Math.sign(employee) === -Math.sign(column3) || Math.abs(employee) > Math.abs(column3))
      ? `Must be between ${formatForm941xMoney(difference)} and $0.00.`
      : undefined,
  };
}

function statusVariant(status: Form941xStatus) {
  if (status === 'ready_to_file') return 'success' as const;
  if (status === 'filed') return 'info' as const;
  if (status === 'voided') return 'default' as const;
  return 'outline' as const;
}

const money = formatForm941xMoney;

function isConflict(failure: unknown) {
  return typeof failure === 'object' && failure !== null && (failure as { status?: unknown }).status === 409;
}

function originalLabel(record: Form941xOriginalFilingRecord) {
  return `Form 941 Q${record.quarter} ${record.tax_year} · ${record.confirmation_number} (${record.status.replace(/_/g, ' ')})`;
}

function errorMessage(failure: unknown, fallback: string) {
  return failure instanceof Error && failure.message ? failure.message : fallback;
}

function emptyInput(year: number, quarter: number): Form941xInput {
  return {
    tax_year: year,
    quarter,
    process_type: 'underreported',
    includes_us_fit_withholding: false,
    irc_3509_applicable: false,
    overreporting_recovery_kind: '',
    prior_claim_for_same_overpayment: false,
    irs_adjustment_impermissible_notice: false,
    discovery_date: '',
    expected_filing_date: '',
    overpayment_paid_on: '',
    lookback_eligible_payment_total: '',
    underpayment_paid_on: '',
    underpayment_payment_reference: '',
    interest_free_exclusion_reason: '',
    qualifying_postmark_proof: {},
    has_statute_consent_agreement: false,
    consent_executed_on: '',
    consent_assessment_expires_on: '',
    consent_refund_expires_on: '',
    statute_extension_authority: '',
    statute_extension_recoverable_cap: '',
    amended_schedule_b: {},
    part2_certifications: {},
    cawr_w2_certification: {},
    linked_w2c_batch_id: null,
    part4_explanation: '',
    original_filing_record_id: null,
    line_values: {},
  };
}

function inputFromDetail(detail: Form941xDetail): Form941xInput {
  const lineValues: Partial<Record<Form941xLineKey, Form941xLineInput>> = {};
  (Object.keys(detail.line_values) as Array<Form941xLineKey | 'totals'>).forEach(key => {
    if (key === 'totals') return;
    const line = detail.line_values[key];
    if (!line) return;
    lineValues[key] = {
      corrected: line.corrected,
      previously_reported: line.previously_reported,
      share_split: line.share_split,
      employee_share_wage_delta: line.employee_share_wage_delta,
      employer_share_wage_delta: line.employer_share_wage_delta,
      withholding_error_kind: line.withholding_error_kind,
      additional_medicare_wage_only: line.additional_medicare_wage_only,
    };
  });
  return {
    process_type: detail.process_type,
    includes_us_fit_withholding: detail.includes_us_fit_withholding,
    irc_3509_applicable: detail.irc_3509_applicable,
    overreporting_recovery_kind: detail.overreporting_recovery_kind ?? '',
    unpaid_assessment_reference: detail.unpaid_assessment_reference ?? '',
    prior_claim_for_same_overpayment: detail.prior_claim_for_same_overpayment,
    prior_claim_reference: detail.prior_claim_reference ?? '',
    overpayment_category_key: detail.overpayment_category_key ?? '',
    distinct_overpayment_note: detail.distinct_overpayment_note ?? '',
    irs_adjustment_impermissible_notice: detail.irs_adjustment_impermissible_notice,
    irs_impermissible_notice_reference: detail.irs_impermissible_notice_reference ?? '',
    discovery_date: detail.discovery_date ?? '',
    expected_filing_date: detail.expected_filing_date ?? '',
    overpayment_paid_on: detail.overpayment_paid_on ?? '',
    lookback_eligible_payment_total: detail.lookback_eligible_payment_total ?? '',
    underpayment_paid_on: detail.underpayment_paid_on ?? '',
    underpayment_payment_reference: detail.underpayment_payment_reference ?? '',
    interest_free_exclusion_reason: detail.interest_free_exclusion_reason ?? '',
    qualifying_postmark_proof: detail.qualifying_postmark_proof ?? {},
    has_statute_consent_agreement: detail.has_statute_consent_agreement,
    consent_executed_on: detail.consent_executed_on ?? '',
    consent_assessment_expires_on: detail.consent_assessment_expires_on ?? '',
    consent_refund_expires_on: detail.consent_refund_expires_on ?? '',
    statute_extension_authority: detail.statute_extension_authority ?? '',
    statute_extension_recoverable_cap: detail.statute_extension_recoverable_cap ?? '',
    amended_schedule_b: detail.amended_schedule_b ?? {},
    part2_certifications: detail.part2_certifications ?? {},
    cawr_w2_certification: detail.cawr_w2_certification ?? {},
    linked_w2c_batch_id: detail.linked_w2c_batch_id ?? null,
    part4_explanation: detail.part4_explanation ?? '',
    original_filing_record_id: detail.original_filing_record_id,
    line_values: lineValues,
  };
}

function cleanPostmarkProof(proof: Form941xPostmarkProof | null | undefined): Form941xPostmarkProof | null {
  if (!proof) return null;
  const cleaned: Form941xPostmarkProof = {};
  if (proof.relies_on_section_7502) cleaned.relies_on_section_7502 = true;
  if (proof.proof_type) cleaned.proof_type = proof.proof_type;
  if (proof.postmark_date?.trim()) cleaned.postmark_date = proof.postmark_date.trim();
  if (proof.carrier_or_channel?.trim()) cleaned.carrier_or_channel = proof.carrier_or_channel.trim();
  if (proof.tracking_or_receipt_reference?.trim()) cleaned.tracking_or_receipt_reference = proof.tracking_or_receipt_reference.trim();
  if (proof.non_standard_postmark_dispute) cleaned.non_standard_postmark_dispute = true;
  if (proof.multi_payment_partial_lookback) cleaned.multi_payment_partial_lookback = true;
  return Object.keys(cleaned).length > 0 ? cleaned : null;
}

function cleanAmendedScheduleB(raw: Form941xAmendedScheduleBInput | null | undefined): Form941xAmendedScheduleBInput | null {
  if (!raw) return null;
  const cleaned: Form941xAmendedScheduleBInput = {};
  if (raw.depositor_schedule) cleaned.depositor_schedule = raw.depositor_schedule;
  if (raw.has_assessed_ftd_penalty) cleaned.has_assessed_ftd_penalty = true;
  if (raw.ftd_penalty_caused_by_schedule_b_error) cleaned.ftd_penalty_caused_by_schedule_b_error = true;
  if (raw.prior_ftd_abatement_or_interest_free) cleaned.prior_ftd_abatement_or_interest_free = true;
  if (raw.schedule_b_contested_or_uncertain) cleaned.schedule_b_contested_or_uncertain = true;
  if (raw.original_line_12_total_tax?.trim()) cleaned.original_line_12_total_tax = raw.original_line_12_total_tax.trim();
  if (raw.target_total_liability?.trim()) cleaned.target_total_liability = raw.target_total_liability.trim();
  if (raw.daily_liabilities) {
    const daily: NonNullable<Form941xAmendedScheduleBInput['daily_liabilities']> = {};
    (['month_1', 'month_2', 'month_3'] as const).forEach(monthKey => {
      const monthEntries = raw.daily_liabilities?.[monthKey];
      if (!monthEntries) return;
      const nonBlank: Record<string, string> = {};
      Object.entries(monthEntries).forEach(([day, amount]) => {
        if (amount?.trim()) nonBlank[day] = amount.trim();
      });
      if (Object.keys(nonBlank).length > 0) daily[monthKey] = nonBlank;
    });
    if (Object.keys(daily).length > 0) cleaned.daily_liabilities = daily;
  }
  return Object.keys(cleaned).length > 0 ? cleaned : null;
}

function cleanPart2Certifications(raw: Form941xPart2Certifications | undefined): Form941xPart2Certifications {
  if (!raw) return {};
  const cleaned: Form941xPart2Certifications = {};
  (
    [
      'line_4a_repaid_or_reimbursed',
      'line_4b_employer_share_only',
      'line_4c_not_withheld',
      'line_5a_repaid_or_reimbursed',
      'line_5b_employee_consent_obtained',
      'line_5c_employer_share_only',
      'line_5d_not_withheld',
      'near_expiration_protective_claim',
    ] as const
  ).forEach(key => {
    if (raw[key]) cleaned[key] = true;
  });
  if (cleaned.near_expiration_protective_claim && raw.line_43_protective_claim_explanation?.trim()) {
    cleaned.line_43_protective_claim_explanation = raw.line_43_protective_claim_explanation.trim();
  }
  return cleaned;
}

function cleanCawrCertification(raw: Form941xCawrCertification | undefined): Form941xCawrCertification {
  if (!raw) return {};
  const cleaned: Form941xCawrCertification = {};
  if (raw.line_3_certified) cleaned.line_3_certified = true;
  if (raw.w2_status) cleaned.w2_status = raw.w2_status;
  if (raw.w2c_required === true || raw.w2c_required === false) cleaned.w2c_required = raw.w2c_required;
  if (raw.explanation?.trim()) cleaned.explanation = raw.explanation.trim();
  if (raw.discrepancy_explanation?.trim()) {
    cleaned.discrepancy_explanation = raw.discrepancy_explanation.trim();
    if (raw.reviewed_discrepancy_snapshot && Object.keys(raw.reviewed_discrepancy_snapshot).length > 0) {
      cleaned.reviewed_discrepancy_snapshot = raw.reviewed_discrepancy_snapshot;
    }
  }
  return cleaned;
}

/** Drop untouched lines so the server only sees lines staff actually entered. */
function payloadFor(input: Form941xInput): Form941xInput {
  const lineValues: Partial<Record<Form941xLineKey, Form941xLineInput>> = {};
  (Object.entries(input.line_values) as Array<[Form941xLineKey, Form941xLineInput]>).forEach(([key, line]) => {
    if (!line.corrected?.trim() && !line.previously_reported?.trim()) return;
    if (!input.includes_us_fit_withholding && FIT_LINES.includes(key)) return;
    lineValues[key] = line;
  });
  return {
    ...input,
    qualifying_postmark_proof: cleanPostmarkProof(input.qualifying_postmark_proof),
    amended_schedule_b: cleanAmendedScheduleB(input.amended_schedule_b),
    part2_certifications: cleanPart2Certifications(input.part2_certifications),
    cawr_w2_certification: cleanCawrCertification(input.cawr_w2_certification),
    line_values: lineValues,
  };
}

/** Lines with Column 2 but a blank Column 1. A blank Column 1 is never treated as $0.00. */
function linesMissingColumn1(input: Form941xInput) {
  return (Object.entries(payloadFor(input).line_values) as Array<[Form941xLineKey, Form941xLineInput]>)
    .filter(([, line]) => !line.corrected?.trim())
    .map(([key]) => key);
}

/**
 * Lines with Column 1 but no Column 2 and no verified baseline. A blank
 * Column 2 is never treated as $0.00; staff enter 0.00 explicitly.
 */
function linesMissingColumn2(input: Form941xInput, baselineKnown: Partial<Record<Form941xLineKey, string>>) {
  return (Object.entries(payloadFor(input).line_values) as Array<[Form941xLineKey, Form941xLineInput]>)
    .filter(([key, line]) => !line.previously_reported?.trim() && baselineKnown[key] === undefined)
    .map(([key]) => key);
}

function saveBlob(blob: Blob, filename: string) {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = filename;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  URL.revokeObjectURL(url);
}

function parsePositiveIntParam(raw: string | null): number | null {
  if (!raw || !/^[1-9]\d{0,18}$/.test(raw)) return null;
  const parsed = Number(raw);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
}

export function Form941xCorrections() {
  const { activeCompanyId, activeCompany, companies, loading: companiesLoading, switchCompany } = useCompany();
  const [searchParams, setSearchParams] = useSearchParams();
  const hasCompanyParam = searchParams.has('company_id');
  const hasCorrectionParam = searchParams.has('correction_id');
  const requestedCompanyId = parsePositiveIntParam(searchParams.get('company_id'));
  const requestedCorrectionId = parsePositiveIntParam(searchParams.get('correction_id'));
  const [pendingDeepLink, setPendingDeepLink] = useState<{ companyId: number; correctionId: number } | null>(null);
  const handledDeepLinkRef = useRef<string | null>(null);

  useEffect(() => {
    if (!hasCompanyParam && !hasCorrectionParam) {
      handledDeepLinkRef.current = null;
      return;
    }

    const deepLinkKey = `${searchParams.get('company_id') ?? ''}:${searchParams.get('correction_id') ?? ''}`;
    if (handledDeepLinkRef.current === deepLinkKey) return;

    const clearDeepLinkParams = () => {
      const next = new URLSearchParams(searchParams);
      next.delete('company_id');
      next.delete('correction_id');
      setSearchParams(next, { replace: true });
    };

    if (requestedCompanyId) {
      if (requestedCompanyId === activeCompanyId) {
        handledDeepLinkRef.current = deepLinkKey;
        clearDeepLinkParams();
        return;
      }
      if (companiesLoading) return;
      handledDeepLinkRef.current = deepLinkKey;
      if (companies?.some(company => company.id === requestedCompanyId)) {
        const switched = switchCompany?.(requestedCompanyId);
        if (switched !== false && requestedCorrectionId !== null) {
          setPendingDeepLink({ companyId: requestedCompanyId, correctionId: requestedCorrectionId });
        }
      }
      clearDeepLinkParams();
      return;
    }

    if (hasCompanyParam || activeCompanyId !== null) {
      handledDeepLinkRef.current = deepLinkKey;
      clearDeepLinkParams();
    }
  }, [
    activeCompanyId,
    companies,
    companiesLoading,
    hasCompanyParam,
    hasCorrectionParam,
    requestedCompanyId,
    requestedCorrectionId,
    searchParams,
    setSearchParams,
    switchCompany,
  ]);

  useEffect(() => {
    if (pendingDeepLink && pendingDeepLink.companyId === activeCompanyId) {
      setPendingDeepLink(null);
    }
  }, [activeCompanyId, pendingDeepLink]);

  if (!activeCompanyId) {
    return (
      <>
        <Header title={PAGE_TITLE} description="Pick a client to fix a quarterly return it filed." />
        <div className="p-4 sm:p-6 lg:p-8">
          <Alert tone="info">Choose a client from the company switcher first.</Alert>
        </div>
      </>
    );
  }
  const initialCorrectionId =
    (!requestedCompanyId || requestedCompanyId === activeCompanyId ? requestedCorrectionId : null) ??
    (pendingDeepLink && pendingDeepLink.companyId === activeCompanyId ? pendingDeepLink.correctionId : null);
  return (
    <Form941xWorkspace
      key={activeCompanyId}
      companyName={activeCompany?.name ?? 'Selected client'}
      initialCorrectionId={initialCorrectionId}
    />
  );
}

const PAGE_TITLE = 'Fix a filed 941 (941-X)';

function Form941xWorkspace({ companyName, initialCorrectionId }: {
  companyName: string;
  initialCorrectionId: number | null;
}) {
  const [rows, setRows] = useState<Form941xSummary[]>([]);
  const [meta, setMeta] = useState<Form941xMeta | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [revision, setRevision] = useState(0);
  const [selectedId, setSelectedId] = useState<number | null>(initialCorrectionId);
  const [creating, setCreating] = useState(false);

  useEffect(() => {
    if (initialCorrectionId !== null) {
      setSelectedId(initialCorrectionId);
      setCreating(false);
    }
  }, [initialCorrectionId]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setError(null);
    form941xApi.list(controller.signal).then(
      response => {
        if (controller.signal.aborted) return;
        setRows(response.data);
        setMeta(response.meta);
        setLoading(false);
      },
      failure => {
        if (controller.signal.aborted) return;
        setError(errorMessage(failure, 'Could not load Form 941-X corrections.'));
        setLoading(false);
      },
    );
    return () => controller.abort();
  }, [revision]);

  const refresh = useCallback(() => setRevision(current => current + 1), []);
  const startCorrection = () => { setCreating(true); setSelectedId(null); };
  // One message with the button in it, instead of three empty boxes.
  const nothingYet = meta !== null && !loading && !error && rows.length === 0 && !creating && !selectedId;
  const heldQuarters = useMemo(() => rows.filter(row => row.holds_quarter), [rows]);

  return (
    <>
      <Header
        contextLabel="Client"
        contextValue={companyName}
        title={PAGE_TITLE}
        description="Use this when a federal quarterly return you filed was wrong. Guam income tax is fixed on the W-1 instead."
        actions={meta?.can_write && !nothingYet ? (
          <Button onClick={startCorrection}>
            <FilePlus2 className="mr-1.5 h-4 w-4" aria-hidden="true" />
            Start a correction
          </Button>
        ) : undefined}
      />

      <div className="space-y-5 p-4 sm:p-6 lg:p-8" aria-busy={loading}>
        {meta && !meta.switch_on && (
          <Alert tone="warning" data-testid="read-only-banner">
            <div className="flex items-start gap-3">
              <Lock className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
              <p>
                Corrected filings, notices &amp; commit receipts is turned off for this client. Recorded Form 941-X corrections and their proof stay
                readable, and IRS outcomes can still be recorded on filed corrections.
              </p>
            </div>
          </Alert>
        )}
        {error && <Alert tone="error">{error}</Alert>}

        {nothingYet && (
          <section aria-label="Form 941-X corrections" className="rounded-xl border border-neutral-200 bg-white p-8 text-center">
            <h2 className="font-semibold text-neutral-950">No corrections for this client yet</h2>
            <p className="mx-auto mt-1 max-w-md text-sm text-neutral-600">{meta?.can_write
              ? 'Pick the quarter and type the right numbers. We fill in the form for you to mail.'
              : 'A correction will show here once someone at your firm starts one.'}</p>
            {meta?.can_write && (
              <Button className="mt-4" onClick={startCorrection}>
                <FilePlus2 className="mr-1.5 h-4 w-4" aria-hidden="true" />
                Start a correction
              </Button>
            )}
          </section>
        )}

        {!nothingYet && <div className={rows.length > 0 || loading ? 'grid gap-5 lg:grid-cols-[minmax(0,20rem)_minmax(0,1fr)]' : ''}>
          {(rows.length > 0 || loading) && <section aria-label="Form 941-X corrections" className="rounded-xl border border-neutral-200 bg-white shadow-2xs">
            <div className="flex items-center justify-between border-b border-neutral-200 px-4 py-3">
              <h2 className="text-sm font-semibold text-neutral-950">Corrections</h2>
              <Button variant="ghost" size="sm" className="min-h-11 min-w-11 sm:min-h-9 sm:min-w-9" onClick={refresh} disabled={loading} aria-label="Refresh corrections">
                <RefreshCw className="h-4 w-4" aria-hidden="true" />
              </Button>
            </div>
            {heldQuarters.length > 0 && (
              <p className="border-b border-neutral-100 px-4 py-2 text-xs text-neutral-600">
                Held quarters: {Array.from(new Set(heldQuarters.map(row => `Q${row.quarter} ${row.tax_year}`))).join(', ')}
              </p>
            )}
            {loading && rows.length === 0 && <p role="status" className="px-4 py-6 text-sm text-neutral-600">Loading corrections…</p>}
            <ul className="divide-y divide-neutral-100">
              {rows.map(row => (
                <li key={row.id}>
                  <button
                    type="button"
                    onClick={() => { setSelectedId(row.id); setCreating(false); }}
                    aria-current={selectedId === row.id ? 'true' : undefined}
                    className={`w-full px-4 py-3 text-left transition-colors hover:bg-neutral-50 ${selectedId === row.id ? 'bg-primary-50/60' : ''}`}
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-sm font-semibold text-neutral-950">Q{row.quarter} {row.tax_year} · #{row.sequence_number}</span>
                      <span className="text-sm tabular-nums text-neutral-800">{money(row.total_tax_correction)}</span>
                    </div>
                    <p className="mt-0.5 text-xs text-neutral-600">{PROCESS_LABELS[row.process_type]}</p>
                    <div className="mt-1.5 flex flex-wrap gap-1.5">
                      <Badge variant={statusVariant(row.status)}>{STATUS_LABELS[row.status]}</Badge>
                      {row.paired_941x_correction_id && <Badge variant="info">Paired</Badge>}
                      {row.holds_quarter && <Badge variant="warning">Holds quarter</Badge>}
                      {row.manual_cpa_review_required && <Badge variant="danger">CPA review</Badge>}
                    </div>
                  </button>
                </li>
              ))}
            </ul>
          </section>}

          <div className="min-w-0">
            {creating && meta && (
              <CorrectionEditor
                meta={meta}
                onCancel={() => setCreating(false)}
                onSaved={detail => { setCreating(false); setSelectedId(detail.id); refresh(); }}
                onPairedCreated={group => { setCreating(false); setSelectedId(group.adjustment.id); refresh(); }}
              />
            )}
            {!creating && selectedId && (
              <CorrectionDetail
                key={selectedId}
                correctionId={selectedId}
                onChanged={refresh}
                onSelectCorrection={id => { setSelectedId(id); setCreating(false); }}
              />
            )}
            {!creating && !selectedId && rows.length > 0 && (
              <p className="hidden p-8 text-center text-sm text-neutral-600 lg:block">
                Choose a correction to see its lines, proof and what the IRS decided.
              </p>
            )}
          </div>
        </div>}
      </div>
    </>
  );
}

interface EditorProps {
  meta: Form941xMeta;
  existing?: Form941xDetail;
  onCancel: () => void;
  onSaved: (detail: Form941xDetail) => void;
  onPairedCreated?: (group: Form941xPairedGroupResponse) => void;
}

function CorrectionEditor({ meta, existing, onCancel, onSaved, onPairedCreated }: EditorProps) {
  const today = meta.as_of_chst ? new Date(`${meta.as_of_chst}T00:00:00`) : new Date();
  const defaultQuarter = Math.max(1, Math.floor(today.getMonth() / 3));
  const defaultOriginals = !existing
    ? meta.original_filing_records.filter(
      record => record.tax_year === today.getFullYear() && record.quarter === defaultQuarter,
    )
    : [];
  const [input, setInput] = useState<Form941xInput>(() => {
    if (existing) return inputFromDetail(existing);
    const base = emptyInput(today.getFullYear(), defaultQuarter);
    return defaultOriginals.length === 1
      ? { ...base, original_filing_record_id: defaultOriginals[0].id }
      : base;
  });
  const [preview, setPreview] = useState<Form941xPreview | null>(null);
  const [previewError, setPreviewError] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [splittingPaired, setSplittingPaired] = useState(false);
  const [pairedClaimRecoveryKind, setPairedClaimRecoveryKind] = useState<Form941xRecoveryKind>('paid_refund_or_credit');
  const [suggesting, setSuggesting] = useState(false);
  const [suggestNote, setSuggestNote] = useState<string | null>(null);
  // Bumped on every period change so a slow suggestion for the old quarter is ignored.
  const suggestionRequestRef = useRef(0);
  // Column 1 values applied from the payroll suggestion that staff have not edited since.
  const suggestedLinesRef = useRef<Partial<Record<Form941xLineKey, string>>>({});
  const hasDefaultInAppOriginal = defaultOriginals.length > 0;
  const [sourceMode, setSourceMode] = useState<'in_app' | 'external'>(
    existing
      ? (existing.original_filing_record_id ? 'in_app' : 'external')
      : (hasDefaultInAppOriginal ? 'in_app' : 'external'),
  );

  const taxYear = existing?.tax_year ?? input.tax_year ?? today.getFullYear();
  const quarter = existing?.quarter ?? input.quarter ?? 1;
  const overreported = input.process_type !== 'underreported';
  // The source chosen in the editor governs: an in-app original is always a Form 941.
  const form941ss = !(sourceMode === 'in_app' && input.original_filing_record_id)
    && (existing?.effective_original_form_variant ?? existing?.external_original_reference?.original_form_variant) === '941_ss';
  const payload = useMemo(() => payloadFor({ ...input, tax_year: taxYear, quarter }), [input, taxYear, quarter]);
  const existingId = existing?.id;

  useEffect(() => {
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      form941xApi.preview(payload, controller.signal, existingId).then(
        response => { if (!controller.signal.aborted) { setPreview(response.data); setPreviewError(null); } },
        failure => { if (!controller.signal.aborted) setPreviewError(errorMessage(failure, 'Could not compute the summary.')); },
      );
    }, 350);
    return () => { controller.abort(); window.clearTimeout(timer); };
  }, [payload, existingId]);

  const visibleLines = meta.line_definitions.filter(definition => {
    if (FIT_LINES.includes(definition.key)) return input.includes_us_fit_withholding;
    if (LEAVE_LINES.includes(definition.key)) return leaveLinesApply(taxYear, quarter);
    return true;
  });

  const setField = <K extends keyof Form941xInput>(key: K, value: Form941xInput[K]) => {
    if (key === 'tax_year' || key === 'quarter') {
      suggestionRequestRef.current += 1;
      setSuggesting(false);
      setSuggestNote(null);
      // Unedited payroll suggestions belong to the old period; staff-typed values stay.
      const suggested = suggestedLinesRef.current;
      suggestedLinesRef.current = {};
      setInput(current => {
        const lineValues = { ...current.line_values };
        (Object.entries(suggested) as Array<[Form941xLineKey, string]>).forEach(([lineKey, suggestedValue]) => {
          if (lineValues[lineKey]?.corrected === suggestedValue) lineValues[lineKey] = { ...lineValues[lineKey], corrected: '' };
        });
        const nextTaxYear = key === 'tax_year' ? Number(value) : (current.tax_year ?? today.getFullYear());
        const nextQuarter = key === 'quarter' ? Number(value) : (current.quarter ?? 1);
        const matchingOriginals = meta.original_filing_records.filter(
          record => record.tax_year === nextTaxYear && record.quarter === nextQuarter,
        );
        return {
          ...current,
          [key]: value,
          original_filing_record_id: sourceMode === 'in_app' && matchingOriginals.length === 1 ? matchingOriginals[0].id : null,
          ...(key === 'tax_year' ? { linked_w2c_batch_id: null } : {}),
          line_values: lineValues,
        };
      });
      return;
    }
    if (key === 'process_type') {
      setInput(current => ({ ...current, process_type: value as Form941xProcessType, part2_certifications: {} }));
      return;
    }
    setInput(current => ({ ...current, [key]: value }));
  };

  const chooseSource = (mode: 'in_app' | 'external') => {
    setSourceMode(mode);
    if (mode === 'external') {
      setField('original_filing_record_id', null);
      return;
    }
    const matchingOriginals = meta.original_filing_records.filter(
      record => record.tax_year === taxYear && record.quarter === quarter,
    );
    if (!input.original_filing_record_id && matchingOriginals.length === 1) {
      setField('original_filing_record_id', matchingOriginals[0].id);
    }
  };

  const setPostmarkField = <K extends keyof Form941xPostmarkProof>(key: K, value: Form941xPostmarkProof[K]) => {
    setInput(current => ({
      ...current,
      qualifying_postmark_proof: { ...(current.qualifying_postmark_proof ?? {}), [key]: value },
    }));
  };

  const setLine = (key: Form941xLineKey, patch: Partial<Form941xLineInput>) => {
    if ('corrected' in patch) delete suggestedLinesRef.current[key];
    setInput(current => ({
      ...current,
      line_values: { ...current.line_values, [key]: { ...current.line_values[key], ...patch } },
    }));
  };

  const suggest = async () => {
    const request = ++suggestionRequestRef.current;
    setSuggesting(true);
    setError(null);
    try {
      const response = await form941xApi.suggestCorrected(taxYear, quarter);
      if (request !== suggestionRequestRef.current) return;
      const suggested = response.data.corrected;
      suggestedLinesRef.current = { ...suggestedLinesRef.current, ...suggested };
      setInput(current => {
        const lineValues = { ...current.line_values };
        (Object.entries(suggested) as Array<[Form941xLineKey, string]>).forEach(([key, value]) => {
          lineValues[key] = { ...lineValues[key], corrected: value };
        });
        return { ...current, line_values: lineValues };
      });
      setSuggestNote(response.data.note);
    } catch (failure) {
      if (request === suggestionRequestRef.current) setError(errorMessage(failure, 'Could not read payroll totals for this quarter.'));
    } finally {
      if (request === suggestionRequestRef.current) setSuggesting(false);
    }
  };

  const save = async (event: FormEvent) => {
    event.preventDefault();
    setSaving(true);
    setError(null);
    try {
      const body = recoveryNotApplicable ? { ...payload, overreporting_recovery_kind: '' as const } : payload;
      const response = existing
        ? await form941xApi.update(existing.id, { ...body, lock_version: existing.lock_version })
        : await form941xApi.create(body);
      onSaved(response.data);
    } catch (failure) {
      setError(errorMessage(failure, 'Could not save this Form 941-X.'));
    } finally {
      setSaving(false);
    }
  };

  const createOrSplitPairedGroup = async () => {
    setSplittingPaired(true);
    setError(null);
    try {
      const sharedPayload: Partial<Omit<Form941xInput, 'process_type'>> = { ...payload };
      delete (sharedPayload as Partial<Form941xInput>).process_type;
      const response = existing
        ? await form941xApi.splitIntoPairedGroup(existing.id, {
          ...sharedPayload,
          lock_version: existing.lock_version,
          claim_attributes: {
            overreporting_recovery_kind: pairedClaimRecoveryKind,
          },
        })
        : await form941xApi.createPairedGroup({
          ...sharedPayload,
          tax_year: taxYear,
          quarter,
          claim_attributes: {
            overreporting_recovery_kind: pairedClaimRecoveryKind,
          },
        });
      if (onPairedCreated) {
        onPairedCreated(response.data);
      } else {
        onSaved(response.data.adjustment);
      }
    } catch (failure) {
      setError(errorMessage(failure, 'Could not create the paired Adjustment + Claim correction group.'));
    } finally {
      setSplittingPaired(false);
    }
  };

  const baselineKnown = preview?.baseline_previously_reported ?? {};
  const total = preview?.total_tax_correction ?? '0.00';
  const missingColumn2 = linesMissingColumn2(input, baselineKnown);
  const missingColumn1 = linesMissingColumn1(input);
  const mixedShareBlocked = visibleLines.some(definition => {
    const line = input.line_values[definition.key];
    const problems = line ? mixedShareProblems(line, preview?.line_values[definition.key]?.difference) : {};
    return !!(problems.employer || problems.employee);
  });
  const processBars = preview?.process_bars ?? {};
  const currentBars = processBars[input.process_type] ?? [];
  const changedLines = Object.entries(preview?.line_values ?? {})
    .filter(([key, line]) => key !== 'totals' && Number((line as { difference?: string }).difference ?? 0) !== 0);
  // A $0.00 Adjustment (wage-only or rounding) recovers no tax, so no recovery kind applies.
  const recoveryNotApplicable = input.process_type === 'overreported_adjustment' && changedLines.length > 0 && Number(total) === 0;
  const quarterOriginals = meta.original_filing_records.filter(record => record.tax_year === taxYear && record.quarter === quarter);
  const switchingToInApp = !!existing?.evidence.external_original && !!input.original_filing_record_id;
  const guamToday = meta.as_of_chst || guamBusinessDate();
  const postmarkProof = input.qualifying_postmark_proof ?? {};
  const showPaidOverpaymentInputs = overreported && !recoveryNotApplicable && input.overreporting_recovery_kind !== 'unpaid_abatement';
  const showPostmarkInputs = Boolean(
    postmarkProof.relies_on_section_7502
    || preview?.statute_evaluation?.section_7502_proof_required
    || postmarkProof.proof_type
    || postmarkProof.postmark_date
    || postmarkProof.carrier_or_channel
    || postmarkProof.tracking_or_receipt_reference
    || postmarkProof.non_standard_postmark_dispute,
  );

  return (
    <form onSubmit={event => void save(event)} className="space-y-5 rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs sm:p-5">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold text-neutral-950">{existing ? `Edit ${existing.label}` : 'New correction'}</h2>
          {!existing && <p className="mt-0.5 text-sm text-neutral-600">Pick the quarter. Type the right numbers. We fill in the form for you to mail.</p>}
          <p className="text-sm text-neutral-600">Column 3 and Column 4 update as you type. Column 2 comes from the verified IRS baseline once one exists.</p>
        </div>
      </div>

      <div className="grid gap-4 sm:grid-cols-3">
        <Input
          label="Tax year"
          type="number"
          inputMode="numeric"
          value={String(taxYear)}
          disabled={!!existing}
          onChange={event => setField('tax_year', Number(event.target.value))}
        />
        <Select
          label="Quarter"
          value={String(quarter)}
          disabled={!!existing}
          onChange={event => setField('quarter', Number(event.target.value))}
          options={[1, 2, 3, 4].map(value => ({ value: String(value), label: `Q${value}` }))}
        />
        <Select
          label="Process"
          value={input.process_type}
          disabled={Boolean(existing?.amendment_filing_record_id || existing?.paired_941x_correction_id)}
          onChange={event => setField('process_type', event.target.value as Form941xProcessType)}
        >
          {(Object.keys(PROCESS_LABELS) as Form941xProcessType[]).map(value => (
            <option key={value} value={value} disabled={value !== input.process_type && (processBars[value]?.length ?? 0) > 0}>
              {PROCESS_LABELS[value]}
            </option>
          ))}
        </Select>
      </div>
      {currentBars.length > 0 && (
        <Alert tone="error" className="text-sm" data-testid="process-bar">
          <p className="font-semibold">{PROCESS_LABELS[input.process_type]} is not available for this correction.</p>
          <ul className="mt-1 list-disc space-y-0.5 pl-5">{currentBars.map(bar => <li key={bar}>{bar}</li>)}</ul>
        </Alert>
      )}
      {input.process_type === 'overreported_claim' && (
        <p className="text-xs text-neutral-600" data-testid="claim-guidance">
          A Claim (Part 1 Line 2) asks for a refund or abatement, so Line 27 must be negative. File wage-only changes
          with a $0.00 Line 27, such as a prior-year Line 13 wage-only correction, as an Adjustment.
        </p>
      )}

      <fieldset className="space-y-3 rounded-lg border border-neutral-200 p-3">
        <legend className="px-1 text-sm font-semibold text-neutral-950">Original Form 941</legend>
        <div className="flex flex-wrap gap-4 text-sm">
          <label className="flex items-center gap-2">
            <input type="radio" name="original-source" checked={sourceMode === 'in_app'} onChange={() => chooseSource('in_app')} />
            Filed in this app
          </label>
          <label className="flex items-center gap-2">
            <input type="radio" name="original-source" checked={sourceMode === 'external'} onChange={() => chooseSource('external')} />
            External prior provider
          </label>
        </div>
        {sourceMode === 'in_app' ? (
          quarterOriginals.length > 0 ? (
            <Select
              label="Accepted Form 941 original"
              value={input.original_filing_record_id ? String(input.original_filing_record_id) : ''}
              placeholder="Choose the accepted original"
              onChange={event => setField('original_filing_record_id', event.target.value ? Number(event.target.value) : null)}
              options={quarterOriginals.map(record => ({ value: String(record.id), label: originalLabel(record) }))}
            />
          ) : (
            <p className="text-sm text-neutral-600">
              No accepted in-app Form 941 original for Q{quarter} {taxYear}. Choose External prior provider and attach the filed return.
            </p>
          )
        ) : (
          <p className="text-xs text-neutral-600">Attach the external original return under Proof after saving.</p>
        )}
        {switchingToInApp && (
          <Alert tone="info" className="text-sm" data-testid="switch-original-notice">
            Saving links the in-app original instead of the external return. The external file stays retained and
            downloadable from replaced proof, and Column 2 must be verified again.
          </Alert>
        )}
      </fieldset>

      <div className="grid gap-3 sm:grid-cols-2">
        <label className="flex items-start gap-2 rounded-lg border border-neutral-200 p-3 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={input.includes_us_fit_withholding}
            disabled={form941ss && !input.includes_us_fit_withholding}
            onChange={event => setField('includes_us_fit_withholding', event.target.checked)}
          />
          <span>
            <span className="font-medium text-neutral-900">Include Lines 6–7 (U.S. income tax withholding)</span>
            <span className="block text-xs text-neutral-600" data-testid="guam-w1-guidance">
              {form941ss
                ? 'Lines 6–7 do not apply to a Form 941-SS original.'
                : meta.guam_w1_guidance}
            </span>
          </span>
        </label>
        <label className="flex items-start gap-2 rounded-lg border border-neutral-200 p-3 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={input.irc_3509_applicable}
            onChange={event => setField('irc_3509_applicable', event.target.checked)}
          />
          <span>
            <span className="font-medium text-neutral-900">IRC section 3509 rates apply</span>
            <span className="block text-xs text-neutral-600">Routes the correction to manual CPA review.</span>
          </span>
        </label>
      </div>
      {input.includes_us_fit_withholding && (
        <Alert tone="warning" className="text-sm">{meta.guam_w1_guidance}</Alert>
      )}

      <section aria-label="Corrected lines" className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h3 className="text-sm font-semibold text-neutral-950">Lines</h3>
          <Button type="button" variant="outline" size="sm" onClick={() => void suggest()} loading={suggesting}>
            Suggest Column 1 (Corrected) from payroll
          </Button>
        </div>
        {suggestNote && <p className="text-xs text-neutral-600">{suggestNote}</p>}
        <div className="space-y-3">
          {visibleLines.map(definition => (
            <LineEditor
              key={definition.key}
              definition={definition}
              line={input.line_values[definition.key] ?? {}}
              computed={preview?.line_values[definition.key]}
              baselineValue={baselineKnown[definition.key]}
              irc3509={input.irc_3509_applicable}
              missingColumn2={missingColumn2.includes(definition.key)}
              missingColumn1={missingColumn1.includes(definition.key)}
              onChange={patch => setLine(definition.key, patch)}
            />
          ))}
        </div>
      </section>

      {overreported && (
        <section aria-label="Overreported tax" className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/60 p-3">
          <h3 className="text-sm font-semibold text-neutral-950">Overreported tax</h3>
          <div className="grid gap-3 sm:grid-cols-2">
            {recoveryNotApplicable ? (
              <Select label="Recovery" value="" disabled data-testid="recovery-not-applicable">
                <option value="">Not applicable ($0.00 tax correction)</option>
              </Select>
            ) : (
              <Select
                label="Recovery"
                value={input.overreporting_recovery_kind ?? ''}
                onChange={event => setField('overreporting_recovery_kind', event.target.value as Form941xInput['overreporting_recovery_kind'])}
                placeholder="Choose paid recovery or unpaid abatement"
                options={[
                  { value: 'paid_refund_or_credit', label: 'Paid tax: refund or credit' },
                  // Abatement of unpaid assessed tax is a Claim (Part 1 Line 2) only.
                  ...(input.process_type === 'overreported_claim' ? [{ value: 'unpaid_abatement', label: 'Unpaid tax: abatement (Claim)' }] : []),
                  { value: 'mixed_or_uncertain', label: 'Mixed or uncertain (CPA review)' },
                ]}
              />
            )}
            {input.overreporting_recovery_kind === 'unpaid_abatement' && (
              <Input
                label="Unpaid assessment reference"
                value={input.unpaid_assessment_reference ?? ''}
                onChange={event => setField('unpaid_assessment_reference', event.target.value)}
              />
            )}
            <Input
              label="Overpayment category"
              helperText="Use different categories for distinct overpayments in the same quarter. Saved as a key: SS Wages becomes ss_wages."
              value={input.overpayment_category_key ?? ''}
              onChange={event => setField('overpayment_category_key', event.target.value)}
            />
          </div>
          {input.process_type === 'overreported_adjustment' && input.overreporting_recovery_kind === 'unpaid_abatement' && (
            <Alert tone="warning" className="text-sm" data-testid="abatement-guidance">
              Abating unpaid assessed tax uses the Claim process (Part 1 Line 2). Choose Overreported (Claim), or choose
              paid recovery for an Adjustment.
            </Alert>
          )}
          {input.process_type === 'overreported_adjustment' && (
            <div className="space-y-1.5">
              <Label htmlFor="distinct-overpayment-note">Why this overpayment is distinct from earlier Claims</Label>
              <Textarea
                id="distinct-overpayment-note"
                rows={2}
                value={input.distinct_overpayment_note ?? ''}
                onChange={event => setField('distinct_overpayment_note', event.target.value)}
              />
              <p className="text-xs text-neutral-600">Needed before review when a Claim for this quarter uses a different category.</p>
            </div>
          )}
          {input.process_type === 'overreported_adjustment' && (
            <div className="grid gap-3 sm:grid-cols-2">
              <label className="flex items-start gap-2 text-sm">
                <input
                  type="checkbox"
                  className="mt-0.5"
                  checked={input.prior_claim_for_same_overpayment}
                  onChange={event => setField('prior_claim_for_same_overpayment', event.target.checked)}
                />
                <span>A Claim was already filed for this same overpayment</span>
              </label>
              <label className="flex items-start gap-2 text-sm">
                <input
                  type="checkbox"
                  className="mt-0.5"
                  checked={input.irs_adjustment_impermissible_notice}
                  onChange={event => setField('irs_adjustment_impermissible_notice', event.target.checked)}
                />
                <span>The IRS said the Adjustment process is not permitted</span>
              </label>
              {input.prior_claim_for_same_overpayment && (
                <Input label="Prior Claim reference" value={input.prior_claim_reference ?? ''} onChange={event => setField('prior_claim_reference', event.target.value)} />
              )}
              {input.irs_adjustment_impermissible_notice && (
                <Input label="IRS notice reference" value={input.irs_impermissible_notice_reference ?? ''} onChange={event => setField('irs_impermissible_notice_reference', event.target.value)} />
              )}
            </div>
          )}
        </section>
      )}

      <fieldset className="space-y-4 rounded-lg border border-neutral-200 p-3">
        <legend className="px-1 text-sm font-semibold text-neutral-950">Filing dates, payments &amp; interest-free checks</legend>
        <div className="grid gap-3 sm:grid-cols-2">
          <Input
            label="Discovery date"
            type="date"
            max={guamToday}
            value={input.discovery_date ?? ''}
            helperText={!overreported ? 'Sets the interest-free discovery due date (quarter-end + 1 month, §7503-shifted).' : undefined}
            onChange={event => setField('discovery_date', event.target.value)}
          />
          <Input
            label="Expected filing date"
            type="date"
            value={input.expected_filing_date ?? ''}
            helperText="Leave blank to evaluate statutory clocks as of today (Guam time)."
            onChange={event => setField('expected_filing_date', event.target.value)}
          />
        </div>

        {showPaidOverpaymentInputs && (
          <div className="space-y-3 border-t border-neutral-100 pt-3">
            <div className="grid gap-3 sm:grid-cols-2">
              <Input
                label="Overpaid tax payment date"
                type="date"
                max={guamToday}
                value={input.overpayment_paid_on ?? ''}
                helperText="Early payments are deemed paid April 15 of the following year (§6513(c))."
                onChange={event => setField('overpayment_paid_on', event.target.value)}
              />
              <Input
                label="Lookback-eligible payment total"
                inputMode="decimal"
                value={input.lookback_eligible_payment_total ?? ''}
                helperText="Required for paid-tax recovery: verified tax paid inside the §6511(b)(2) lookback window."
                onChange={event => setField('lookback_eligible_payment_total', event.target.value)}
              />
            </div>
            <label className="flex items-start gap-2 text-sm">
              <input
                type="checkbox"
                className="mt-0.5"
                checked={postmarkProof.multi_payment_partial_lookback === true}
                onChange={event => setPostmarkField('multi_payment_partial_lookback', event.target.checked)}
              />
              <span>
                <span className="font-medium text-neutral-900">Payments straddle the lookback start date</span>
                <span className="block text-xs text-neutral-600">Routes multi-payment lookback allocation to manual CPA review.</span>
              </span>
            </label>
          </div>
        )}

        {!overreported && (
          <div className="grid gap-3 border-t border-neutral-100 pt-3 sm:grid-cols-3">
            <Input
              label="Underreported tax payment date"
              type="date"
              max={guamToday}
              value={input.underpayment_paid_on ?? ''}
              helperText="Must be paid on or before filing (never satisfied by a paired Claim credit)."
              onChange={event => setField('underpayment_paid_on', event.target.value)}
            />
            <Input
              label="Underpayment payment reference"
              value={input.underpayment_payment_reference ?? ''}
              helperText="For example, the EFTPS acknowledgment number."
              onChange={event => setField('underpayment_payment_reference', event.target.value)}
            />
            <Select
              label="Interest-free exclusion"
              value={input.interest_free_exclusion_reason ?? ''}
              onChange={event => setField('interest_free_exclusion_reason', event.target.value as Form941xInput['interest_free_exclusion_reason'])}
              options={[
                { value: '', label: 'None' },
                ...(Object.keys(INTEREST_FREE_EXCLUSION_LABELS) as Form941xInterestFreeExclusion[]).map(key => ({
                  value: key,
                  label: INTEREST_FREE_EXCLUSION_LABELS[key],
                })),
              ]}
            />
          </div>
        )}
      </fieldset>

      <fieldset className="space-y-3 rounded-lg border border-neutral-200 p-3">
        <legend className="px-1 text-sm font-semibold text-neutral-950">Section 7502 timely-mailing proof</legend>
        <label className="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={postmarkProof.relies_on_section_7502 === true}
            onChange={event => setPostmarkField('relies_on_section_7502', event.target.checked)}
          />
          <span>
            <span className="font-medium text-neutral-900">Timeliness relies on mailing or submission date (§7502)</span>
            <span className="block text-xs text-neutral-600">
              Required whenever a statutory deadline (ordinary or §7503-shifted holiday boundary) relies on timely mailing.
            </span>
          </span>
        </label>
        {showPostmarkInputs && (
          <div className="space-y-3 border-t border-neutral-100 pt-3">
            <div className="grid gap-3 sm:grid-cols-2">
              <Select
                label="Section 7502 proof type"
                value={postmarkProof.proof_type ?? ''}
                placeholder="Choose proof type"
                onChange={event => setPostmarkField('proof_type', event.target.value as Form941xPostmarkProofType | '')}
                options={(Object.keys(POSTMARK_PROOF_LABELS) as Form941xPostmarkProofType[]).map(key => ({
                  value: key,
                  label: POSTMARK_PROOF_LABELS[key],
                }))}
              />
              <Input
                label="Postmark or submission date"
                type="date"
                max={guamToday}
                value={postmarkProof.postmark_date ?? ''}
                onChange={event => setPostmarkField('postmark_date', event.target.value)}
              />
              <Input
                label="Carrier or channel"
                value={postmarkProof.carrier_or_channel ?? ''}
                placeholder="USPS Certified Mail, IRS MeF, FedEx PDS"
                onChange={event => setPostmarkField('carrier_or_channel', event.target.value)}
              />
              <Input
                label="Tracking or receipt reference"
                value={postmarkProof.tracking_or_receipt_reference ?? ''}
                onChange={event => setPostmarkField('tracking_or_receipt_reference', event.target.value)}
              />
            </div>
            <label className="flex items-start gap-2 text-sm">
              <input
                type="checkbox"
                className="mt-0.5"
                checked={postmarkProof.non_standard_postmark_dispute === true}
                onChange={event => setPostmarkField('non_standard_postmark_dispute', event.target.checked)}
              />
              <span>Non-standard or disputed postmark (routes to manual CPA review)</span>
            </label>
          </div>
        )}
      </fieldset>

      <fieldset className="space-y-3 rounded-lg border border-neutral-200 p-3">
        <legend className="px-1 text-sm font-semibold text-neutral-950">Section 6511(c) statute extension consent</legend>
        <label className="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={input.has_statute_consent_agreement === true}
            onChange={event => setField('has_statute_consent_agreement', event.target.checked)}
          />
          <span>
            <span className="font-medium text-neutral-900">Signed §6511(c) consent agreement extends the statute</span>
            <span className="block text-xs text-neutral-600">
              Governs the recoverable cap strictly inside its execution-to-expiration window; requires retained signed proof.
            </span>
          </span>
        </label>
        {input.has_statute_consent_agreement && (
          <div className="space-y-3 border-t border-neutral-100 pt-3">
            <div className="grid gap-3 sm:grid-cols-3">
              <Input
                label="Consent execution date"
                type="date"
                max={guamToday}
                value={input.consent_executed_on ?? ''}
                onChange={event => setField('consent_executed_on', event.target.value)}
              />
              <Input
                label="Agreed assessment expiration"
                type="date"
                value={input.consent_assessment_expires_on ?? ''}
                onChange={event => setField('consent_assessment_expires_on', event.target.value)}
              />
              <Input
                label="Consent refund claim expiration"
                type="date"
                value={input.consent_refund_expires_on ?? ''}
                helperText="Normally 6 months past agreed assessment expiry."
                onChange={event => setField('consent_refund_expires_on', event.target.value)}
              />
            </div>
            <div className="grid gap-3 sm:grid-cols-2">
              <Input
                label="Extension authority"
                value={input.statute_extension_authority ?? ''}
                placeholder="Signed Form SS-10 consent"
                onChange={event => setField('statute_extension_authority', event.target.value)}
              />
              <Input
                label="Verified recoverable cap under consent"
                inputMode="decimal"
                value={input.statute_extension_recoverable_cap ?? ''}
                helperText="Governs inside the active window; leave blank to route for CPA sign-off."
                onChange={event => setField('statute_extension_recoverable_cap', event.target.value)}
              />
            </div>
            <p className="text-xs text-neutral-600" data-testid="consent-proof-status">
              {existing?.evidence.statute_extension
                ? `Signed consent document attached: ${existing.evidence.statute_extension.title} (${existing.evidence.statute_extension.file_name}).`
                : 'Attach or link the signed consent agreement under Proof on the correction detail view after saving.'}
            </p>
          </div>
        )}
      </fieldset>

      <ScheduleBEditorPanel
        taxYear={taxYear}
        quarter={quarter}
        totalTaxCorrection={total}
        value={input.amended_schedule_b ?? {}}
        evaluation={preview?.schedule_b_evaluation ?? existing?.schedule_b_evaluation}
        suggestedDepositorSchedule={meta.depositor_schedules_by_year?.[String(taxYear)]}
        onChange={next => setField('amended_schedule_b', next)}
      />

      <Part2CertificationsEditor
        processType={input.process_type}
        value={input.part2_certifications ?? {}}
        includesEmployeeShare={preview?.includes_employee_share ?? existing?.includes_employee_share}
        withinProtectiveClaimWindow={preview?.within_protective_claim_window ?? existing?.within_protective_claim_window}
        onChange={next => setField('part2_certifications', next)}
      />

      <CawrAndW2cEditor
        taxYear={taxYear}
        linkedW2cBatchId={input.linked_w2c_batch_id ?? null}
        w2cBatches={meta.w2c_batches ?? []}
        value={input.cawr_w2_certification ?? {}}
        comparison={
          [preview?.cawr_comparison, existing?.cawr_comparison].find(
            candidate => candidate && candidate.linked_batch.id === input.linked_w2c_batch_id,
          ) ?? null
        }
        onLinkedBatchChange={batchId => setField('linked_w2c_batch_id', batchId)}
        onChange={next => setField('cawr_w2_certification', next)}
      />

      <div className="space-y-1.5">
        <Label htmlFor="part4-explanation">Part 4 explanation (required before review)</Label>
        <Textarea
          id="part4-explanation"
          value={input.part4_explanation ?? ''}
          onChange={event => setField('part4_explanation', event.target.value)}
          rows={3}
        />
      </div>

      <section aria-label="Live summary" className="space-y-3 rounded-lg border border-neutral-200 p-3">
        <div className="flex items-baseline justify-between">
          <h3 className="text-sm font-semibold text-neutral-950">Line 23 / Line 27 total</h3>
          <span data-testid="live-total" className="text-lg font-semibold tabular-nums text-neutral-950">{money(total)}</span>
        </div>
        {previewError && <p className="text-sm text-danger-700">{previewError}</p>}
        {preview?.statute_evaluation && (
          <StatuteEvaluationPanel evaluation={preview.statute_evaluation} processType={input.process_type} compact />
        )}
        {preview?.mixed_errors_detected && (!existing || existing.permissions.can_split_into_paired_group) && (
          <Alert tone="info" className="space-y-3 text-sm" data-testid="mixed-errors-split-callout">
            <p className="font-semibold">
              Mixed underreported and overreported errors detected — split into a paired Adjustment + Claim group.
            </p>
            <p className="text-xs text-neutral-700">
              IRS rules require filing separate Adjustment (underreported) and Claim (overreported) Form 941-X returns
              for mixed-sign errors in the same quarter. Create both siblings atomically below.
            </p>
            <div className="flex flex-wrap items-end gap-3">
              <div className="min-w-[14rem] flex-1">
                <Select
                  label="Claim sibling recovery kind"
                  value={pairedClaimRecoveryKind}
                  onChange={event => setPairedClaimRecoveryKind(event.target.value as Form941xRecoveryKind)}
                  options={[
                    { value: 'paid_refund_or_credit', label: 'Paid tax: refund or credit' },
                    { value: 'unpaid_abatement', label: 'Unpaid tax: abatement (Claim)' },
                    { value: 'mixed_or_uncertain', label: 'Mixed or uncertain (CPA review)' },
                  ]}
                />
              </div>
              <Button
                type="button"
                loading={splittingPaired}
                disabled={missingColumn2.length > 0 || missingColumn1.length > 0 || mixedShareBlocked}
                data-testid={existing ? 'editor-split-paired-group-button' : 'create-paired-group-button'}
                onClick={() => void createOrSplitPairedGroup()}
              >
                {existing ? 'Split into paired Adjustment + Claim group' : 'Create paired Adjustment + Claim group'}
              </Button>
            </div>
          </Alert>
        )}
        <MessageList tone="error" title="Fix before saving" items={(preview?.errors ?? []).filter(item => !currentBars.includes(item))} />
        <MessageList tone="warning" title="Needed before review" items={preview?.readiness_blockers ?? []} />
        <MessageList tone="warning" title="Manual CPA review" items={preview?.cpa_review_reasons ?? []} />
        <MessageList tone="info" title="Notes" items={(preview?.warnings ?? []).filter(item => item !== meta.guam_w1_guidance)} />
      </section>

      {error && <Alert tone="error">{error}</Alert>}
      <div className="flex flex-wrap justify-end gap-2">
        <Button type="button" variant="outline" onClick={onCancel} disabled={saving}>Cancel</Button>
        <Button type="submit" loading={saving} disabled={missingColumn2.length > 0 || missingColumn1.length > 0 || mixedShareBlocked || currentBars.length > 0}>{existing ? 'Save changes' : 'Create Form 941-X'}</Button>
      </div>
    </form>
  );
}

interface LineEditorProps {
  definition: Form941xLineDefinition;
  line: Form941xLineInput;
  computed?: { difference: string; tax_correction: string };
  baselineValue?: string;
  irc3509: boolean;
  missingColumn2: boolean;
  missingColumn1: boolean;
  onChange: (patch: Partial<Form941xLineInput>) => void;
}

function LineEditor({ definition, line, computed, baselineValue, irc3509, missingColumn2, missingColumn1, onChange }: LineEditorProps) {
  const id = `line-${definition.key}`;
  const baselineLocked = baselineValue !== undefined;
  const shareProblems = mixedShareProblems(line, computed?.difference);
  // IRS Form 941-X instructions: an underreported increase corrects both shares.
  const oneShareAllowed = irc3509 || !(Number(computed?.difference ?? 0) > 0);
  return (
    <fieldset className="rounded-lg border border-neutral-200 p-3">
      <legend className="px-1 text-sm font-medium text-neutral-900">Line {definition.number}: {definition.label}</legend>
      <div className="grid gap-3 sm:grid-cols-4">
        <Input
          id={`${id}-corrected`}
          label="Column 1 · Corrected"
          inputMode="decimal"
          value={line.corrected ?? ''}
          error={missingColumn1 ? 'Enter the corrected amount, or 0.00 if it is zero.' : undefined}
          onChange={event => onChange({ corrected: event.target.value })}
        />
        <Input
          id={`${id}-previous`}
          label="Column 2 · Previously reported"
          inputMode="decimal"
          value={baselineLocked ? baselineValue : line.previously_reported ?? ''}
          disabled={baselineLocked}
          error={missingColumn2 ? 'Enter the filed amount, or 0.00 if the filed return left this line blank.' : undefined}
          helperText={baselineLocked ? 'From the verified IRS baseline' : 'Enter 0.00 if the filed return left this line blank.'}
          onChange={event => onChange({ previously_reported: event.target.value })}
        />
        <div className="space-y-1.5">
          <p className="block text-xs font-medium text-neutral-600">Column 3 · Difference</p>
          <p className="min-h-10 py-2 text-sm tabular-nums text-neutral-900">{computed ? money(computed.difference) : '—'}</p>
        </div>
        <div className="space-y-1.5">
          <p className="block text-xs font-medium text-neutral-600">Column 4 · Tax correction</p>
          <p className="min-h-10 py-2 text-sm font-semibold tabular-nums text-neutral-950">{computed ? money(computed.tax_correction) : '—'}</p>
        </div>
      </div>

      {definition.kind === 'fica' && (
        <div className="mt-3 grid gap-3 sm:grid-cols-3">
          <Select
            label="Share split"
            value={line.share_split ?? 'both_shares'}
            onChange={event => onChange({ share_split: event.target.value as Form941xLineInput['share_split'] })}
          >
            <option value="both_shares">Both shares</option>
            <option value="employer_only" disabled={!oneShareAllowed}>Employer only</option>
            <option value="mixed" disabled={!oneShareAllowed}>Mixed</option>
          </Select>
          {!oneShareAllowed && (
            <p className="text-xs text-neutral-600 sm:col-span-2 sm:pt-6" data-testid="share-split-increase">
              An underreported increase corrects both shares. Employer only and Mixed apply only to overreported decreases.
            </p>
          )}
          {line.share_split === 'mixed' && (
            <>
              <Input
                label="Employee-share wage change"
                inputMode="decimal"
                value={line.employee_share_wage_delta ?? ''}
                error={shareProblems.employee}
                helperText="Between Column 3 and 0.00: only the part repaid to employees or that they consented to have refunded or credited."
                onChange={event => onChange({ employee_share_wage_delta: event.target.value })}
              />
              <Input
                label="Employer-share wage change"
                inputMode="decimal"
                value={line.employer_share_wage_delta ?? ''}
                error={shareProblems.employer}
                helperText="Equal to Column 3: the employer share covers the entire decrease."
                onChange={event => onChange({ employer_share_wage_delta: event.target.value })}
              />
            </>
          )}
        </div>
      )}

      {(definition.key === 'line_7_fit_withheld' || definition.key === 'line_13_additional_medicare_wages') && (
        <div className="mt-3 grid gap-3 sm:grid-cols-2">
          <Select
            label="What kind of error?"
            value={line.withholding_error_kind ?? 'actually_withheld'}
            onChange={event => onChange({ withholding_error_kind: event.target.value as Form941xLineInput['withholding_error_kind'] })}
            options={[
              { value: 'actually_withheld', label: 'Tax was actually withheld from employees' },
              { value: 'administrative_error', label: 'Administrative error (reported, not withheld)' },
            ]}
          />
          {definition.key === 'line_13_additional_medicare_wages' && (
            <label className="flex items-start gap-2 pt-6 text-sm">
              <input
                type="checkbox"
                className="mt-0.5"
                checked={line.additional_medicare_wage_only === true}
                onChange={event => onChange({ additional_medicare_wage_only: event.target.checked })}
              />
              <span>Prior-year wage-only change ($0.00 tax)</span>
            </label>
          )}
        </div>
      )}
    </fieldset>
  );
}

function MessageList({ tone, title, items }: { tone: 'error' | 'warning' | 'info'; title: string; items: string[] }) {
  if (items.length === 0) return null;
  return (
    <Alert tone={tone} className="text-sm">
      <p className="font-semibold">{title}</p>
      <ul className="mt-1 list-disc space-y-0.5 pl-5">
        {items.map(item => <li key={item}>{item}</li>)}
      </ul>
    </Alert>
  );
}

function remainingDaysLabel(days: number | null) {
  if (days === null) return null;
  if (days < 0) {
    const past = Math.abs(days);
    return `Expired ${past} ${past === 1 ? 'day' : 'days'} ago`;
  }
  if (days === 0) return '0 days remaining (final day)';
  return `${days} ${days === 1 ? 'day' : 'days'} remaining`;
}

function StatuteEvaluationPanel({
  evaluation,
  processType,
  compact = false,
}: {
  evaluation: Form941xStatuteEvaluation;
  processType: Form941xProcessType;
  compact?: boolean;
}) {
  const daysText = remainingDaysLabel(evaluation.remaining_refund_days);
  const showRefundCap = evaluation.paid_recovery || evaluation.unpaid_abatement_exempt;
  const showInterestFree = processType === 'underreported' && evaluation.interest_free_checks.length > 0;
  const hasConsentDates = Boolean(evaluation.consent_assessment_expires_on || evaluation.consent_refund_expires_on);

  return (
    <section
      aria-label="Statutory deadlines, refundable cap, and interest-free status"
      data-testid="statute-evaluation-panel"
      className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3 text-sm"
    >
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div>
          <h3 className="flex items-center gap-1.5 text-sm font-semibold text-neutral-950">
            <Clock className="h-4 w-4 text-neutral-600" aria-hidden="true" />
            Statutory Deadlines, Refundable Cap &amp; Interest-Free
          </h3>
          <p className="mt-0.5 text-xs text-neutral-600">
            Measured on <span className="font-medium tabular-nums text-neutral-800">{evaluation.effective_filing_date}</span>{' '}
            ({FILING_DATE_BASIS_LABELS[evaluation.filing_date_basis]})
          </p>
        </div>
        <div className="flex flex-wrap gap-1.5">
          {evaluation.unpaid_abatement_exempt && (
            <Badge variant="outline">Unpaid abatement (exempt from §6511)</Badge>
          )}
          {evaluation.paid_recovery && evaluation.refund_statute_expired && (
            <Badge variant="danger">Refund statute expired</Badge>
          )}
          {evaluation.paid_recovery && !evaluation.refund_statute_expired && evaluation.adjustment_blocked_90_day && (
            <Badge variant="warning">90-day Adjustment block · Claim required</Badge>
          )}
          {evaluation.paid_recovery && !evaluation.refund_statute_expired && !evaluation.adjustment_blocked_90_day && (
            <Badge variant="success">Within refund window</Badge>
          )}
          {evaluation.holiday_lookback_applied && (
            <Badge variant="info">Rev. Rul. 66-118 holiday lookback</Badge>
          )}
          {evaluation.consent_active && (
            <Badge variant="info">§6511(c) consent active</Badge>
          )}
          {showInterestFree && (
            <Badge variant={evaluation.interest_free_eligible ? 'success' : 'warning'}>
              {evaluation.interest_free_eligible ? 'Interest-free eligible' : 'Not interest-free'}
            </Badge>
          )}
        </div>
      </div>

      <dl className="grid gap-3 rounded-md border border-neutral-200 bg-white p-3 sm:grid-cols-2 lg:grid-cols-4">
        <div>
          <dt className="text-xs font-medium text-neutral-600">Controlling refund statute</dt>
          <dd className="mt-0.5 font-semibold tabular-nums text-neutral-950" data-testid="controlling-refund-expiry">
            {evaluation.unpaid_abatement_exempt
              ? 'Not applicable'
              : evaluation.refund_statute_expires_on ?? '—'}
          </dd>
          {daysText && (
            <p className={`text-xs ${evaluation.refund_statute_expired ? 'text-danger-700' : evaluation.adjustment_blocked_90_day ? 'text-warning-700' : 'text-neutral-600'}`} data-testid="remaining-refund-days">
              {daysText}
            </p>
          )}
        </div>
        <div>
          <dt className="text-xs font-medium text-neutral-600">Controlling assessment statute</dt>
          <dd className="mt-0.5 font-semibold tabular-nums text-neutral-950" data-testid="controlling-assessment-expiry">
            {evaluation.assessment_statute_expires_on}
          </dd>
          <p className="text-xs text-neutral-600">
            3-year clock: <span className="tabular-nums">{evaluation.three_year_expires_on}</span>
          </p>
        </div>
        <div>
          <dt className="text-xs font-medium text-neutral-600">§6513(c) deemed / original filed</dt>
          <dd className="mt-0.5 tabular-nums text-neutral-900">{evaluation.deemed_filing_date}</dd>
          <p className="text-xs text-neutral-600">
            Original filed: <span className="tabular-nums">{evaluation.original_filed_on ?? 'Not linked'}</span>
          </p>
        </div>
        <div>
          <dt className="text-xs font-medium text-neutral-600">2-year payment / §6511(c) consent</dt>
          <dd className="mt-0.5 tabular-nums text-neutral-900">
            {evaluation.two_year_payment_expires_on ?? '—'}
          </dd>
          {hasConsentDates ? (
            <p className="text-xs text-neutral-600">
              Consent: <span className="tabular-nums">{evaluation.consent_refund_expires_on ?? '—'}</span>
              {' '}({evaluation.consent_active ? 'active' : evaluation.consent_verified ? 'inactive / expired' : 'unverified'})
            </p>
          ) : (
            <p className="text-xs text-neutral-600">No active §6511(c) consent</p>
          )}
        </div>
      </dl>

      {showRefundCap && (
        <div className="rounded-md border border-neutral-200 bg-white p-3" data-testid="refundable-cap-summary">
          <div className="flex flex-wrap items-baseline justify-between gap-2">
            <div>
              <p className="text-xs font-medium text-neutral-600">Governing refundable cap basis</p>
              <p className="font-medium text-neutral-950">
                {evaluation.governing_cap_basis ? CAP_BASIS_LABELS[evaluation.governing_cap_basis] : '—'}
              </p>
              {evaluation.lookback_start_date && (
                <p className="text-xs text-neutral-600">
                  Lookback window starts <span className="tabular-nums font-medium">{evaluation.lookback_start_date}</span>
                </p>
              )}
            </div>
            {!evaluation.unpaid_abatement_exempt && (
              <div className="text-right">
                <p className="text-xs font-medium text-neutral-600">Recoverable cap vs. requested</p>
                <p className="font-semibold tabular-nums text-neutral-950" data-testid="recoverable-cap-amount">
                  {evaluation.recoverable_cap !== null
                    ? money(evaluation.recoverable_cap)
                    : <span className="text-warning-700">Unverified (required)</span>}
                  {evaluation.requested_refund !== null && (
                    <span className="ml-1.5 text-xs font-normal text-neutral-600">
                      (requested {money(evaluation.requested_refund)})
                    </span>
                  )}
                </p>
              </div>
            )}
          </div>
          {evaluation.holiday_lookback_applied && (
            <p className="mt-2 rounded bg-primary-50/70 px-2.5 py-1.5 text-xs text-primary-900" data-testid="rev-rul-66-118-note">
              Rev. Rul. 66-118 applied: filing on the §7503-shifted deadline keeps the payment anchoring the clock inside the lookback window.
            </p>
          )}
          {evaluation.paid_recovery && evaluation.recoverable_cap === null && (
            <p className="mt-2 text-xs font-medium text-warning-700" data-testid="cap-unverified-note">
              {evaluation.governing_cap_basis === 'active_section_6511c_consent'
                ? 'Recoverable cap is unverified: enter the verified cap under the §6511(c) consent or route to manual CPA review.'
                : evaluation.governing_cap_basis === 'manual_cpa_review'
                  ? 'Recoverable cap is unverified: mixed or uncertain recovery requires manual CPA review.'
                  : 'Recoverable cap is unverified: enter the verified lookback-eligible tax payment total paid within the §6511(b)(2) lookback window before review.'}
            </p>
          )}
          {evaluation.cap_exceeded && (
            <p className="mt-2 text-xs font-medium text-danger-700" data-testid="cap-exceeded-note">
              Requested recovery exceeds the governing refundable cap. Reduce Line 27 to the cap or route to manual CPA review.
            </p>
          )}
        </div>
      )}

      {showInterestFree && (
        <div className="space-y-2 rounded-md border border-neutral-200 bg-white p-3" data-testid="interest-free-checklist">
          <div className="flex flex-wrap items-baseline justify-between gap-2">
            <p className="text-xs font-semibold uppercase tracking-wide text-neutral-700">
              Interest-free underreporting checks (26 CFR §31.6205-1)
            </p>
            <p className="text-xs text-neutral-600">
              Discovery due date: <span className="font-medium tabular-nums text-neutral-900">{evaluation.discovery_due_date ?? 'Not set'}</span>
            </p>
          </div>
          <ul className="space-y-1.5">
            {evaluation.interest_free_checks.map(item => (
              <li key={item.key} className="flex items-start gap-2 text-xs">
                {item.status === 'pass' ? (
                  <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-success-600" aria-hidden="true" />
                ) : (
                  <XCircle className="mt-0.5 h-4 w-4 shrink-0 text-danger-600" aria-hidden="true" />
                )}
                <div className="min-w-0">
                  <span className="font-medium text-neutral-900">
                    {INTEREST_FREE_CHECK_LABELS[item.key] ?? item.key}:
                  </span>{' '}
                  <span className="text-neutral-700">{item.message}</span>
                </div>
              </li>
            ))}
          </ul>
        </div>
      )}

      {evaluation.section_7502_proof_required && (
        <p className={`text-xs ${evaluation.section_7502_proof_valid ? 'text-success-700' : 'text-danger-700'}`} data-testid="section-7502-status">
          Section 7502 timely-mailing proof: {evaluation.section_7502_proof_valid ? 'Complete' : 'Required — add proof type, date, carrier/channel, and tracking/receipt reference.'}
        </p>
      )}

      {evaluation.adjustment_blocking_reasons.length > 0 && (
        <Alert tone={evaluation.refund_statute_expired ? 'error' : 'warning'} className="text-xs" data-testid="adjustment-block-reasons">
          <p className="font-semibold">Why the Adjustment process is blocked</p>
          <ul className="mt-1 list-disc space-y-0.5 pl-5">
            {evaluation.adjustment_blocking_reasons.map(reason => <li key={reason}>{reason}</li>)}
          </ul>
        </Alert>
      )}

      {!compact && evaluation.manual_cpa_review_required && (
        <Alert tone="warning" className="text-xs" data-testid="statute-cpa-review">
          <p className="font-semibold">Statutory manual CPA review required</p>
          <ul className="mt-1 list-disc space-y-0.5 pl-5">
            {evaluation.manual_cpa_review_reasons.map(reason => <li key={reason}>{reason}</li>)}
          </ul>
        </Alert>
      )}
    </section>
  );
}

function CorrectionDetail({
  correctionId,
  onChanged,
  onSelectCorrection,
}: {
  correctionId: number;
  onChanged: () => void;
  onSelectCorrection: (id: number) => void;
}) {
  const [detail, setDetail] = useState<Form941xDetail | null>(null);
  const [meta, setMeta] = useState<Form941xMeta | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  // Kept across the reload that follows a failed action, until staff edit or retry.
  const [actionError, setActionError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [editing, setEditing] = useState(false);
  const [revision, setRevision] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(null);
    form941xApi.show(correctionId, controller.signal).then(
      response => { if (!controller.signal.aborted) { setDetail(response.data); setMeta(response.meta); } },
      failure => { if (!controller.signal.aborted) setLoadError(errorMessage(failure, 'Could not load this Form 941-X.')); },
    );
    return () => controller.abort();
  }, [correctionId, revision]);

  const applyResult = (next: Form941xDetail) => {
    setDetail(next);
    onChanged();
  };

  const run = async (label: string, action: () => Promise<{ data: Form941xDetail }>) => {
    setBusy(label);
    setActionError(null);
    try {
      applyResult((await action()).data);
    } catch (failure) {
      setActionError(errorMessage(failure, 'That action did not finish.'));
      setRevision(current => current + 1);
    } finally {
      setBusy(null);
    }
  };

  const download = async (documentId: number, fallback: string) => {
    if (!detail) return;
    setBusy(`download:${documentId}`);
    setActionError(null);
    try {
      const { blob, filename } = await form941xApi.downloadDocument(detail.id, documentId);
      saveBlob(blob, filename || fallback);
    } catch (failure) {
      setActionError(errorMessage(failure, 'Could not download this file.'));
    } finally {
      setBusy(null);
    }
  };

  const downloadWorksheetPdf = async () => {
    if (!detail) return;
    setBusy('worksheet_pdf');
    setActionError(null);
    try {
      const { blob, filename } = await form941xApi.downloadWorksheetPdf(detail.id);
      saveBlob(blob, filename || `form_941x_worksheet_${detail.tax_year}_q${detail.quarter}_${detail.sequence_number}.pdf`);
    } catch (failure) {
      setActionError(errorMessage(failure, 'Could not generate the Form 941-X worksheet PDF.'));
    } finally {
      setBusy(null);
    }
  };

  if (!detail || !meta) {
    return loadError ? <Alert tone="error">{loadError}</Alert> : <p className="text-sm text-neutral-600">Loading…</p>;
  }

  if (editing) {
    return (
      <CorrectionEditor
        meta={meta}
        existing={detail}
        onCancel={() => setEditing(false)}
        onSaved={next => { setEditing(false); applyResult(next); }}
        onPairedCreated={group => {
          setEditing(false);
          applyResult(group.adjustment.id === detail.id ? group.adjustment : group.claim);
        }}
      />
    );
  }

  const lines = (Object.keys(detail.line_values) as Array<Form941xLineKey | 'totals'>)
    .filter((key): key is Form941xLineKey => key !== 'totals')
    .map(key => [key, detail.line_values[key]!] as const)
    .sort((a, b) => a[1].line_number - b[1].line_number);
  const { permissions } = detail;
  // What Verify Column 2 would freeze right now, which can differ from the
  // saved amount once another correction for the quarter settled.
  const liveColumn2 = permissions.can_verify_baseline ? detail.baseline.pending_verification_lines ?? {} : {};
  const changedColumn2 = lines.filter(([key, line]) => liveColumn2[key] !== undefined && liveColumn2[key] !== line.previously_reported);

  return (
    <article className="space-y-5 rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs sm:p-5" aria-label={detail.label}>
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold text-neutral-950">{detail.label}</h2>
          <p className="text-sm text-neutral-600">{PROCESS_LABELS[detail.process_type]}</p>
          <div className="mt-2 flex flex-wrap gap-1.5">
            <Badge variant={statusVariant(detail.status)}>{STATUS_LABELS[detail.status]}</Badge>
            <Badge variant={detail.irs_disposition === 'pending' ? 'warning' : 'outline'}>{DISPOSITION_LABELS[detail.irs_disposition]}</Badge>
          </div>
          {detail.linked_agency_notices && detail.linked_agency_notices.length > 0 && (
            <div className="mt-2 flex flex-wrap items-center gap-2" data-testid="form-941x-linked-agency-notices">
              <span className="text-xs font-medium text-neutral-600">Linked agency notices:</span>
              {detail.linked_agency_notices.map(notice => (
                <Link
                  key={notice.id}
                  to={`/app/agency-notices?notice_id=${notice.id}`}
                  className="inline-flex items-center gap-1 rounded-full border border-primary-200 bg-primary-50 px-2.5 py-0.5 text-xs font-medium text-primary-800 hover:bg-primary-100"
                >
                  <Link2 className="h-3 w-3 shrink-0" aria-hidden="true" />
                  {notice.agency_label ?? notice.agency.toUpperCase()} {notice.notice_code} — {notice.title}
                  <ArrowUpRight className="h-3 w-3 shrink-0" aria-hidden="true" />
                </Link>
              ))}
            </div>
          )}
        </div>
        <div className="text-right">
          <p className="text-xs font-medium text-neutral-600">Line 27 total</p>
          <p className="text-xl font-semibold tabular-nums text-neutral-950">{money(detail.total_tax_correction)}</p>
        </div>
      </div>

      {detail.manual_cpa_review_required && (
        <Alert tone="warning" data-testid="cpa-review-banner">
          <p className="font-semibold">Manual CPA review required. This correction cannot be marked ready to file here.</p>
          <ul className="mt-1 list-disc pl-5">{detail.manual_cpa_review_reasons.map(reason => <li key={reason}>{reason}</li>)}</ul>
        </Alert>
      )}
      <PairedGroupBanner detail={detail} onSelectCorrection={onSelectCorrection} />
      {detail.baseline.stale && (
        <Alert tone="warning">Another Form 941-X for this quarter settled with the IRS after Column 2 was verified. Verify Column 2 again.</Alert>
      )}
      {changedColumn2.length > 0 && (
        <Alert tone="warning" data-testid="column2-changed">
          <p className="font-semibold">Column 2 changed since this draft was saved.</p>
          <p>
            Another Form 941-X for this quarter settled with the IRS. Verify Column 2 freezes the amounts shown below
            and recalculates Columns 3 and 4:
          </p>
          <ul className="mt-1 list-disc pl-5">
            {changedColumn2.map(([key, line]) => (
              <li key={key}>Line {line.line_number}: {money(liveColumn2[key])} (was {money(line.previously_reported)})</li>
            ))}
          </ul>
        </Alert>
      )}
      {loadError && <Alert tone="error">{loadError}</Alert>}
      {actionError && <Alert tone="error" data-testid="action-error">{actionError}</Alert>}

      <div className="overflow-x-auto">
        <table className="w-full min-w-[36rem] text-sm">
          <caption className="sr-only">Form 941-X lines</caption>
          <thead>
            <tr className="border-b border-neutral-200 text-left text-xs text-neutral-600">
              <th scope="col" className="py-2 pr-3 font-medium">Line</th>
              <th scope="col" className="py-2 pr-3 text-right font-medium">Corrected</th>
              <th scope="col" className="py-2 pr-3 text-right font-medium">Previously reported</th>
              <th scope="col" className="py-2 pr-3 text-right font-medium">Difference</th>
              <th scope="col" className="py-2 text-right font-medium">Tax correction</th>
            </tr>
          </thead>
          <tbody>
            {lines.map(([key, line]) => (
              <tr key={key} className="border-b border-neutral-100">
                <th scope="row" className="py-2 pr-3 text-left font-normal text-neutral-900">
                  {line.line_number}. {line.label}
                  {line.share_split && line.share_split !== 'both_shares' && (
                    <span className="block text-xs text-neutral-500">{line.share_split === 'mixed' ? 'Mixed shares' : 'Employer share only'}</span>
                  )}
                </th>
                <td className="py-2 pr-3 text-right tabular-nums">{money(line.corrected)}</td>
                <td className="py-2 pr-3 text-right tabular-nums" data-testid={`column2-${key}`}>
                  {liveColumn2[key] !== undefined && liveColumn2[key] !== line.previously_reported ? (
                    <>
                      {money(liveColumn2[key])}
                      <span className="block text-xs text-neutral-500">saved {money(line.previously_reported)}</span>
                    </>
                  ) : money(line.previously_reported)}
                </td>
                <td className="py-2 pr-3 text-right tabular-nums">{money(line.difference)}</td>
                <td className="py-2 text-right font-medium tabular-nums">{money(line.tax_correction)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <div className="grid gap-1 text-sm text-neutral-700 sm:grid-cols-2">
        <p>
          Original: {detail.original_filing_record_id
            ? (() => {
              const record = meta.original_filing_records.find(item => item.id === detail.original_filing_record_id);
              return record ? `filed in this app (${originalLabel(record)})` : 'filed in this app';
            })()
            : detail.evidence.external_original ? 'external prior provider' : 'not linked yet'}
        </p>
        <p>Column 2: {detail.baseline.verified ? `verified${detail.baseline.verified_by_name ? ` by ${detail.baseline.verified_by_name}` : ''}` : 'not verified yet'}</p>
        {detail.discovery_date && <p>Discovery date: <span className="tabular-nums">{detail.discovery_date}</span></p>}
        {detail.expected_filing_date && <p>Expected filing date: <span className="tabular-nums">{detail.expected_filing_date}</span></p>}
        {detail.overpayment_paid_on && <p>Overpaid tax paid on: <span className="tabular-nums">{detail.overpayment_paid_on}</span></p>}
        {detail.lookback_eligible_payment_total && <p>Lookback-eligible payments: <span className="tabular-nums">{money(detail.lookback_eligible_payment_total)}</span></p>}
        {detail.underpayment_paid_on && (
          <p>
            Underpayment paid: <span className="tabular-nums">{detail.underpayment_paid_on}</span>
            {detail.underpayment_payment_reference ? ` · ${detail.underpayment_payment_reference}` : ''}
          </p>
        )}
        {detail.has_statute_consent_agreement && (
          <p className="sm:col-span-2">
            §6511(c) consent: {detail.statute_extension_authority ?? 'authority pending'}
            {detail.consent_executed_on ? ` · executed ${detail.consent_executed_on}` : ''}
            {detail.statute_extension_recoverable_cap ? ` · cap ${money(detail.statute_extension_recoverable_cap)}` : ''}
          </p>
        )}
        {detail.reviewed_by_name && <p>Reviewed by {detail.reviewed_by_name}</p>}
        {detail.part4_explanation && <p className="sm:col-span-2">Part 4: {detail.part4_explanation}</p>}
      </div>

      {detail.statute_evaluation && (
        <StatuteEvaluationPanel evaluation={detail.statute_evaluation} processType={detail.process_type} />
      )}

      {detail.schedule_b_evaluation && (
        <ScheduleBSummaryPanel evaluation={detail.schedule_b_evaluation} />
      )}

      <CertificationsSummaryPanel detail={detail} />

      {detail.readiness_blockers.length > 0 && detail.irs_disposition === 'pending' && detail.status !== 'filed' && (
        <MessageList tone="warning" title="Before review" items={detail.readiness_blockers} />
      )}

      <div className="flex flex-wrap gap-2">
        <Button
          variant="outline"
          data-testid="download-worksheet-pdf"
          loading={busy === 'worksheet_pdf'}
          onClick={() => void downloadWorksheetPdf()}
        >
          <FileText className="mr-1.5 h-4 w-4" aria-hidden="true" />
          Download Worksheet PDF
        </Button>
        {permissions.can_edit && <Button variant="outline" onClick={() => { setActionError(null); setEditing(true); }}>Edit</Button>}
        {permissions.can_verify_baseline && (
          <Button variant="outline" loading={busy === 'verify'} onClick={() => void run('verify', () => form941xApi.verifyBaseline(detail.id, detail.lock_version, detail.baseline.fingerprint))}>
            Verify Column 2
          </Button>
        )}
        {permissions.can_review && (
          <Button variant="outline" loading={busy === 'review'} onClick={() => void run('review', () => form941xApi.transition(detail.id, 'review', detail.lock_version))}>
            Mark reviewed
          </Button>
        )}
        {permissions.can_mark_ready && (
          <Button loading={busy === 'ready'} onClick={() => void run('ready', () => form941xApi.transition(detail.id, 'mark_ready', detail.lock_version))}>
            Mark ready to file
          </Button>
        )}
      </div>

      <SplitIntoPairedGroupPanel
        detail={detail}
        lineDefinitions={meta.line_definitions}
        onSplitComplete={group => {
          applyResult(group.adjustment.id === detail.id ? group.adjustment : group.claim);
        }}
      />

      <FilingSubmissionPanel
        detail={detail}
        busyKey={busy}
        onDownloadProof={(id, name) => void download(id, name)}
        onRecorded={() => {
          setRevision(current => current + 1);
          onChanged();
        }}
      />

      {permissions.can_void && (
        <VoidForm busy={busy === 'void'} onVoid={reason => void run('void', () => form941xApi.void(detail.id, detail.lock_version, reason))} />
      )}
      {detail.status === 'filed' && detail.irs_disposition === 'pending' && !permissions.can_void && (
        <p className="text-sm text-neutral-700">
          This Form 941-X was filed, so it cannot be voided here. Record the verified IRS outcome to release the quarter.
        </p>
      )}
      <DispositionPanel
        detail={detail}
        busy={busy === 'disposition'}
        busyKey={busy}
        onDownloadProof={(id, name) => void download(id, name)}
        onSubmit={input => void run('disposition', () => form941xApi.recordDisposition(detail.id, { ...input, lock_version: detail.lock_version }))}
      />

      <EvidenceSection
        detail={detail}
        busy={busy}
        onDownload={(id, name) => void download(id, name)}
        onAttached={applyResult}
        onStale={message => { setActionError(message); setRevision(current => current + 1); }}
      />
    </article>
  );
}

function VoidForm({ busy, onVoid }: { busy: boolean; onVoid: (reason: string) => void }) {
  const [reason, setReason] = useState('');
  return (
    <form
      className="flex flex-wrap items-end gap-2 rounded-lg border border-neutral-200 p-3"
      onSubmit={event => { event.preventDefault(); if (reason.trim()) onVoid(reason.trim()); }}
    >
      <div className="min-w-[14rem] flex-1">
        <Input label="Void (never filed): reason" value={reason} onChange={event => setReason(event.target.value)} />
      </div>
      <Button type="submit" variant="danger" loading={busy} disabled={!reason.trim()}>Void draft</Button>
    </form>
  );
}

function EvidenceSection({ detail, busy, onDownload, onAttached, onStale }: {
  detail: Form941xDetail;
  busy: string | null;
  onDownload: (documentId: number, fallback: string) => void;
  onAttached: (detail: Form941xDetail) => void;
  onStale: (message: string) => void;
}) {
  const replaced = detail.evidence.history.filter(entry => entry.previous_document);
  const showExternalOriginalSlot = !detail.original_filing_record_id || Boolean(detail.evidence.external_original);
  return (
    <section aria-label="Proof documents" className="space-y-4 rounded-lg border border-neutral-200 p-3">
      <h3 className="text-sm font-semibold text-neutral-950">Proof</h3>
      <div className={showExternalOriginalSlot ? 'grid gap-4 md:grid-cols-2' : 'grid gap-4'}>
        {showExternalOriginalSlot && (
          <EvidenceSlot
            key={`external_original-${detail.lock_version}`}
            title="External original return"
            field="external_original"
            detail={detail}
            busy={busy}
            onDownload={onDownload}
            onAttached={onAttached}
            onStale={onStale}
          />
        )}
        <EvidenceSlot
          key={`statute_extension-${detail.lock_version}`}
          title="Statute extension proof"
          field="statute_extension"
          detail={detail}
          busy={busy}
          onDownload={onDownload}
          onAttached={onAttached}
          onStale={onStale}
        />
      </div>
      {replaced.length > 0 && (
        <div>
          <h4 className="text-xs font-semibold uppercase tracking-wide text-neutral-600">Replaced proof (kept)</h4>
          <ul className="mt-1 space-y-1">
            {replaced.map(entry => (
              <li key={`${entry.field}-${entry.previous_document_id}-${entry.linked_at}`} className="flex flex-wrap items-center justify-between gap-2 text-sm">
                <span className="min-w-0 truncate">{entry.previous_document!.title}</span>
                <Button
                  variant="ghost"
                  size="sm"
                  loading={busy === `download:${entry.previous_document!.id}`}
                  onClick={() => onDownload(entry.previous_document!.id, entry.previous_document!.file_name)}
                >
                  <Download className="mr-1 h-4 w-4" aria-hidden="true" />
                  Download
                </Button>
              </li>
            ))}
          </ul>
        </div>
      )}
    </section>
  );
}

function EvidenceSlot({ title, field, detail, busy, onDownload, onAttached, onStale }: {
  title: string;
  field: 'external_original' | 'statute_extension';
  detail: Form941xDetail;
  busy: string | null;
  onDownload: (documentId: number, fallback: string) => void;
  onAttached: (detail: Form941xDetail) => void;
  onStale: (message: string) => void;
}) {
  const current = detail.evidence[field];
  const reference = detail.external_original_reference;
  const [file, setFile] = useState<File | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const [attachMode, setAttachMode] = useState<'upload' | 'link'>('upload');
  const [clientDocumentId, setClientDocumentId] = useState('');
  const [filedOn, setFiledOn] = useState(reference?.original_filed_on ?? '');
  const [variant, setVariant] = useState<ExternalOriginalReferenceInput['original_form_variant']>(
    detail.tax_year <= FORM_941SS_LAST_TAX_YEAR
      ? (reference?.original_form_variant as ExternalOriginalReferenceInput['original_form_variant']) ?? '941'
      : '941',
  );
  const [confirmation, setConfirmation] = useState(reference?.confirmation_number ?? '');
  const [provider, setProvider] = useState(reference?.provider_label ?? '');
  const [authority, setAuthority] = useState(detail.statute_extension_authority ?? '');
  const [uploading, setUploading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const fitBlocks941ss = field === 'external_original' && variant === '941_ss' && detail.includes_us_fit_withholding;
  const parsedDocId = /^\d+$/.test(clientDocumentId.trim()) && Number(clientDocumentId.trim()) > 0 ? Number(clientDocumentId.trim()) : null;
  const readyToAttach = attachMode === 'upload' ? Boolean(file) : Boolean(parsedDocId);

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (!readyToAttach) return;
    setUploading(true);
    setError(null);
    try {
      const response = await form941xApi.attachEvidence(
        detail.id,
        field,
        attachMode === 'upload' ? file : null,
        detail.lock_version,
        field === 'external_original'
          ? {
            clientDocumentId: attachMode === 'link' ? (parsedDocId ?? undefined) : undefined,
            externalOriginalReference: { original_filed_on: filedOn, original_form_variant: variant, confirmation_number: confirmation, provider_label: provider },
          }
          : {
            clientDocumentId: attachMode === 'link' ? (parsedDocId ?? undefined) : undefined,
            statuteExtensionAuthority: authority,
          },
      );
      setFile(null);
      if (fileInputRef.current) fileInputRef.current.value = '';
      setClientDocumentId('');
      onAttached(response.data);
    } catch (failure) {
      if (isConflict(failure)) {
        // The reload remounts this slot with the latest proof fields, so the parent keeps the message.
        onStale('Someone else changed this Form 941-X while you were attaching proof. The latest version is loaded; check it, then attach the file again.');
      } else {
        setError(errorMessage(failure, 'Could not attach this proof.'));
      }
    } finally {
      setUploading(false);
    }
  };

  return (
    <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50/60 p-3">
      <p className="text-sm font-medium text-neutral-900">{title}</p>
      {current ? (
        <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
          <span className="min-w-0 truncate">{current.title}</span>
          <Button variant="ghost" size="sm" className="min-h-11 sm:min-h-9" loading={busy === `download:${current.id}`} onClick={() => onDownload(current.id, current.file_name)}>
            <Download className="mr-1 h-4 w-4" aria-hidden="true" />
            Download
          </Button>
        </div>
      ) : (
        <p className="text-sm text-neutral-600">No file yet.</p>
      )}
      {field === 'external_original' && reference?.original_filed_on && (
        <p className="text-xs text-neutral-600">Filed {reference.original_filed_on} · Form {reference.original_form_variant === '941_ss' ? '941-SS' : '941'}</p>
      )}
      {detail.permissions.can_attach_evidence && (
        <form onSubmit={event => void submit(event)} className="space-y-2">
          {field === 'external_original' ? (
            <div className="grid gap-2 sm:grid-cols-2">
              <Input label="Original filed on" type="date" value={filedOn} onChange={event => setFiledOn(event.target.value)} />
              <Select
                label="Original form"
                value={variant}
                onChange={event => setVariant(event.target.value as ExternalOriginalReferenceInput['original_form_variant'])}
                options={[
                  { value: '941', label: 'Form 941' },
                  ...(detail.tax_year <= FORM_941SS_LAST_TAX_YEAR ? [{ value: '941_ss', label: 'Form 941-SS' }] : []),
                ]}
              />
              {fitBlocks941ss && (
                <p className="text-xs text-danger-700 sm:col-span-2" data-testid="941ss-fit-conflict">
                  Lines 6–7 do not apply to a Form 941-SS original. Edit the correction to turn off U.S. income tax withholding first.
                </p>
              )}
              <Input label="Confirmation number" value={confirmation} onChange={event => setConfirmation(event.target.value)} />
              <Input label="Filed by (provider)" value={provider} onChange={event => setProvider(event.target.value)} />
            </div>
          ) : (
            <Input label="Extension authority" value={authority} onChange={event => setAuthority(event.target.value)} />
          )}
          {field === 'statute_extension' && (
            <div className="flex flex-wrap gap-4 text-xs text-neutral-700">
              <label className="flex items-center gap-1.5">
                <input
                  type="radio"
                  name={`${field}-attach-mode`}
                  checked={attachMode === 'upload'}
                  onChange={() => { setAttachMode('upload'); setFile(null); }}
                />
                Upload new file
              </label>
              <label className="flex items-center gap-1.5">
                <input
                  type="radio"
                  name={`${field}-attach-mode`}
                  checked={attachMode === 'link'}
                  onChange={() => { setAttachMode('link'); setFile(null); }}
                />
                Link existing document ID
              </label>
            </div>
          )}
          {attachMode === 'upload' ? (
            <div className="space-y-1.5">
              <Label htmlFor={`${field}-file`}>{current ? 'Replace file' : 'Upload file'}</Label>
              <input
                ref={fileInputRef}
                id={`${field}-file`}
                type="file"
                className="block w-full text-sm text-neutral-700"
                onChange={event => setFile(event.target.files?.[0] ?? null)}
              />
            </div>
          ) : (
            <Input
              id={`${field}-document-id`}
              label="Existing client document ID"
              inputMode="numeric"
              value={clientDocumentId}
              helperText="Same-company active, non-archived document; linking retains it as evidence."
              onChange={event => setClientDocumentId(event.target.value)}
            />
          )}
          {error && <p className="text-sm text-danger-700">{error}</p>}
          <Button type="submit" variant="outline" size="sm" className="min-h-11 sm:min-h-9" loading={uploading} disabled={!readyToAttach || fitBlocks941ss}>
            <Upload className="mr-1 h-4 w-4" aria-hidden="true" />
            {attachMode === 'link' ? 'Link proof' : current ? 'Replace proof' : 'Attach proof'}
          </Button>
        </form>
      )}
    </div>
  );
}
