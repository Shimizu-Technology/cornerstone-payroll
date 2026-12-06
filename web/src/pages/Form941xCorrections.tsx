import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowUpRight, Download, FilePlus2, Link2, Lock, RefreshCw, ShieldAlert, Upload } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useCompany } from '@/contexts/CompanyContext';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import {
  form941xApi,
  type ExternalOriginalReferenceInput,
  type Form941xDetail,
  type Form941xDisposition,
  type Form941xDispositionInput,
  type Form941xInput,
  type Form941xLineDefinition,
  type Form941xLineInput,
  type Form941xLineKey,
  type Form941xMeta,
  type Form941xOriginalFilingRecord,
  type Form941xPreview,
  type Form941xProcessType,
  type Form941xStatus,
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
    part4_explanation: detail.part4_explanation ?? '',
    original_filing_record_id: detail.original_filing_record_id,
    line_values: lineValues,
  };
}

/** Drop untouched lines so the server only sees lines staff actually entered. */
function payloadFor(input: Form941xInput): Form941xInput {
  const lineValues: Partial<Record<Form941xLineKey, Form941xLineInput>> = {};
  (Object.entries(input.line_values) as Array<[Form941xLineKey, Form941xLineInput]>).forEach(([key, line]) => {
    if (!line.corrected?.trim() && !line.previously_reported?.trim()) return;
    if (!input.includes_us_fit_withholding && FIT_LINES.includes(key)) return;
    lineValues[key] = line;
  });
  return { ...input, line_values: lineValues };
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
        <Header contextLabel="Corrected Filings" title="Form 941-X" description="Select a client to work on Form 941-X corrections." />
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
  const heldQuarters = useMemo(() => rows.filter(row => row.holds_quarter), [rows]);

  return (
    <>
      <Header
        contextLabel="Corrected Filings"
        contextValue={companyName}
        title="Form 941-X"
        description="Guam-adjusted federal Form 941-X corrections with a shared IRS quarter baseline and quarter hold."
        actions={meta?.can_write ? (
          <Button onClick={() => { setCreating(true); setSelectedId(null); }}>
            <FilePlus2 className="mr-1.5 h-4 w-4" aria-hidden="true" />
            New Form 941-X
          </Button>
        ) : undefined}
      />

      <div className="space-y-5 p-4 sm:p-6 lg:p-8" aria-busy={loading}>
        {meta && !meta.switch_on && (
          <Alert tone="warning" data-testid="read-only-banner">
            <div className="flex items-start gap-3">
              <Lock className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
              <p>
                Corrected filings is turned off for this client. Recorded Form 941-X corrections and their proof stay
                readable, and IRS outcomes can still be recorded on filed corrections.
              </p>
            </div>
          </Alert>
        )}
        {meta && (
          <Alert tone="info" className="text-sm">
            <div className="flex items-start gap-3">
              <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
              <p data-testid="guam-w1-guidance">{meta.guam_w1_guidance}</p>
            </div>
          </Alert>
        )}
        {error && <Alert tone="error">{error}</Alert>}

        <div className="grid gap-5 lg:grid-cols-[minmax(0,20rem)_minmax(0,1fr)]">
          <section aria-label="Form 941-X corrections" className="rounded-xl border border-neutral-200 bg-white shadow-2xs">
            <div className="flex items-center justify-between border-b border-neutral-200 px-4 py-3">
              <h2 className="text-sm font-semibold text-neutral-950">Corrections</h2>
              <Button variant="ghost" size="sm" onClick={refresh} disabled={loading} aria-label="Refresh corrections">
                <RefreshCw className="h-4 w-4" aria-hidden="true" />
              </Button>
            </div>
            {heldQuarters.length > 0 && (
              <p className="border-b border-neutral-100 px-4 py-2 text-xs text-neutral-600">
                Held quarters: {heldQuarters.map(row => `Q${row.quarter} ${row.tax_year}`).join(', ')}
              </p>
            )}
            {!loading && rows.length === 0 && (
              <p className="px-4 py-6 text-sm text-neutral-600">No Form 941-X corrections for this client yet.</p>
            )}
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
                      {row.holds_quarter && <Badge variant="warning">Holds quarter</Badge>}
                      {row.manual_cpa_review_required && <Badge variant="danger">CPA review</Badge>}
                    </div>
                  </button>
                </li>
              ))}
            </ul>
          </section>

          <div className="min-w-0">
            {creating && meta && (
              <CorrectionEditor
                meta={meta}
                onCancel={() => setCreating(false)}
                onSaved={detail => { setCreating(false); setSelectedId(detail.id); refresh(); }}
              />
            )}
            {!creating && selectedId && (
              <CorrectionDetail key={selectedId} correctionId={selectedId} onChanged={refresh} />
            )}
            {!creating && !selectedId && (
              <div className="rounded-xl border border-dashed border-neutral-300 p-8 text-center text-sm text-neutral-600">
                Choose a correction to see its lines, proof, and IRS outcome.
              </div>
            )}
          </div>
        </div>
      </div>
    </>
  );
}

interface EditorProps {
  meta: Form941xMeta;
  existing?: Form941xDetail;
  onCancel: () => void;
  onSaved: (detail: Form941xDetail) => void;
}

function CorrectionEditor({ meta, existing, onCancel, onSaved }: EditorProps) {
  const today = meta.as_of_chst ? new Date(`${meta.as_of_chst}T00:00:00`) : new Date();
  const defaultQuarter = Math.max(1, Math.floor(today.getMonth() / 3));
  const [input, setInput] = useState<Form941xInput>(() => (
    existing ? inputFromDetail(existing) : emptyInput(today.getFullYear(), defaultQuarter)
  ));
  const [preview, setPreview] = useState<Form941xPreview | null>(null);
  const [previewError, setPreviewError] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [suggesting, setSuggesting] = useState(false);
  const [suggestNote, setSuggestNote] = useState<string | null>(null);
  // Bumped on every period change so a slow suggestion for the old quarter is ignored.
  const suggestionRequestRef = useRef(0);
  // Column 1 values applied from the payroll suggestion that staff have not edited since.
  const suggestedLinesRef = useRef<Partial<Record<Form941xLineKey, string>>>({});
  const [sourceMode, setSourceMode] = useState<'in_app' | 'external'>(
    existing?.original_filing_record_id ? 'in_app' : 'external',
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
        return { ...current, [key]: value, original_filing_record_id: null, line_values: lineValues };
      });
      return;
    }
    setInput(current => ({ ...current, [key]: value }));
  };

  const chooseSource = (mode: 'in_app' | 'external') => {
    setSourceMode(mode);
    if (mode === 'external') setField('original_filing_record_id', null);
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

  return (
    <form onSubmit={event => void save(event)} className="space-y-5 rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs sm:p-5">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold text-neutral-950">{existing ? `Edit ${existing.label}` : 'New Form 941-X'}</h2>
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
            <span className="block text-xs text-neutral-600">
              {form941ss
                ? 'Lines 6–7 do not apply to a Form 941-SS original.'
                : 'Leave off for Guam employers. Guam withholding is corrected on the W-1 / Form 500 track.'}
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

      <div className="grid gap-3 sm:grid-cols-[12rem_minmax(0,1fr)]">
        <Input label="Discovery date" type="date" value={input.discovery_date ?? ''} onChange={event => setField('discovery_date', event.target.value)} />
        <div className="space-y-1.5">
          <Label htmlFor="part4-explanation">Part 4 explanation</Label>
          <Textarea
            id="part4-explanation"
            value={input.part4_explanation ?? ''}
            onChange={event => setField('part4_explanation', event.target.value)}
            rows={3}
          />
        </div>
      </div>

      <section aria-label="Live summary" className="space-y-2 rounded-lg border border-neutral-200 p-3">
        <div className="flex items-baseline justify-between">
          <h3 className="text-sm font-semibold text-neutral-950">Line 23 / Line 27 total</h3>
          <span data-testid="live-total" className="text-lg font-semibold tabular-nums text-neutral-950">{money(total)}</span>
        </div>
        {previewError && <p className="text-sm text-danger-700">{previewError}</p>}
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

function CorrectionDetail({ correctionId, onChanged }: { correctionId: number; onChanged: () => void }) {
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
        {detail.reviewed_by_name && <p>Reviewed by {detail.reviewed_by_name}</p>}
        {detail.part4_explanation && <p className="sm:col-span-2">Part 4: {detail.part4_explanation}</p>}
      </div>

      {detail.readiness_blockers.length > 0 && detail.irs_disposition === 'pending' && detail.status !== 'filed' && (
        <MessageList tone="warning" title="Before review" items={detail.readiness_blockers} />
      )}

      <div className="flex flex-wrap gap-2">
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

      {permissions.can_void && (
        <VoidForm busy={busy === 'void'} onVoid={reason => void run('void', () => form941xApi.void(detail.id, detail.lock_version, reason))} />
      )}
      {detail.status === 'filed' && detail.irs_disposition === 'pending' && !permissions.can_void && (
        <p className="text-sm text-neutral-700">
          This Form 941-X was filed, so it cannot be voided here. Record the verified IRS outcome to release the quarter.
        </p>
      )}
      {permissions.can_record_disposition && (
        <DispositionForm
          detail={detail}
          busy={busy === 'disposition'}
          onSubmit={input => void run('disposition', () => form941xApi.recordDisposition(detail.id, { ...input, lock_version: detail.lock_version }))}
        />
      )}
      {detail.irs_disposition !== 'pending' && (
        <p className="text-sm text-neutral-700">
          IRS outcome: {DISPOSITION_LABELS[detail.irs_disposition]}
          {detail.irs_disposition_recorded_by_name ? ` · recorded by ${detail.irs_disposition_recorded_by_name}` : ''}
        </p>
      )}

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

type DispositionChoice = Exclude<Form941xDisposition, 'pending'>;

function DispositionForm({ detail, busy, onSubmit }: {
  detail: Form941xDetail;
  busy: boolean;
  onSubmit: (input: Omit<Form941xDispositionInput, 'lock_version'>) => void;
}) {
  const [choice, setChoice] = useState<DispositionChoice>('applied_as_filed');
  const [reference, setReference] = useState('');
  const [note, setNote] = useState('');
  const [dispositionDate, setDispositionDate] = useState('');
  const [confirmed, setConfirmed] = useState(false);
  const [deltas, setDeltas] = useState<Partial<Record<Form941xLineKey, string>>>({});
  const lineKeys = (Object.keys(detail.line_values) as Array<Form941xLineKey | 'totals'>).filter((key): key is Form941xLineKey => key !== 'totals');
  // Every outcome needs proof: the reference, plus the notice date or how staff verified it.
  const missingProof: string[] = [];
  if (!reference.trim()) missingProof.push(choice === 'abandoned_unfiled' ? 'the MeF rejection ID or other proof reference' : 'the IRS notice, transcript, or letter reference');
  if (choice === 'abandoned_unfiled') {
    if (!confirmed) missingProof.push('confirmation that the form was never filed');
    if (!note.trim()) missingProof.push('how you verified it was never filed');
  } else if (!dispositionDate && !note.trim()) {
    missingProof.push('the IRS notice date or how you verified the outcome');
  }
  if (choice === 'partially_allowed' && !lineKeys.some(key => deltas[key]?.trim())) missingProof.push('the IRS-allowed change for at least one line');

  return (
    <form
      aria-label="Record IRS disposition"
      className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/60 p-3"
      onSubmit={event => {
        event.preventDefault();
        if (missingProof.length > 0) return;
        onSubmit({
          irs_disposition: choice,
          irs_disposition_metadata: {
            reference: reference.trim() || undefined,
            note: note.trim() || undefined,
            notice_date: dispositionDate || undefined,
          },
          unfiled_confirmation: choice === 'abandoned_unfiled' ? confirmed : undefined,
          verified_applied_deltas: choice === 'partially_allowed' ? deltas : undefined,
        });
      }}
    >
      <h3 className="text-sm font-semibold text-neutral-950">Record verified IRS outcome</h3>
      <div className="grid gap-3 sm:grid-cols-2">
        <Select
          label="Outcome"
          value={choice}
          onChange={event => setChoice(event.target.value as DispositionChoice)}
          options={(Object.keys(DISPOSITION_LABELS) as Form941xDisposition[])
            .filter((value): value is DispositionChoice => value !== 'pending')
            .map(value => ({ value, label: DISPOSITION_LABELS[value] }))}
        />
        <Input label="IRS notice, transcript, or proof reference" value={reference} onChange={event => setReference(event.target.value)} />
        <Input label="IRS notice or transcript date" type="date" max={guamBusinessDate()} value={dispositionDate} onChange={event => setDispositionDate(event.target.value)} />
      </div>
      {choice === 'partially_allowed' && (
        <div className="grid gap-3 sm:grid-cols-2">
          {lineKeys.map(key => (
            <Input
              key={key}
              label={`Line ${detail.line_values[key]!.line_number}: IRS-allowed change`}
              inputMode="decimal"
              value={deltas[key] ?? ''}
              onChange={event => setDeltas(current => ({ ...current, [key]: event.target.value }))}
            />
          ))}
        </div>
      )}
      {choice === 'abandoned_unfiled' && (
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-0.5" checked={confirmed} onChange={event => setConfirmed(event.target.checked)} />
          <span>I confirmed this form was never filed, or MeF rejected it as unfiled.</span>
        </label>
      )}
      <div className="space-y-1.5">
        <Label htmlFor="disposition-note">How you verified it</Label>
        <Textarea id="disposition-note" rows={2} value={note} onChange={event => setNote(event.target.value)} />
      </div>
      {missingProof.length > 0 && (
        <p className="text-xs text-neutral-600" data-testid="disposition-proof-needed">Still needed: {missingProof.join('; ')}.</p>
      )}
      <div className="flex justify-end">
        <Button type="submit" loading={busy} disabled={missingProof.length > 0}>Record outcome</Button>
      </div>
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
  return (
    <section aria-label="Proof documents" className="space-y-4 rounded-lg border border-neutral-200 p-3">
      <h3 className="text-sm font-semibold text-neutral-950">Proof</h3>
      <div className="grid gap-4 md:grid-cols-2">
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

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (!file) return;
    setUploading(true);
    setError(null);
    try {
      const response = await form941xApi.attachEvidence(detail.id, field, file, detail.lock_version, field === 'external_original'
        ? { externalOriginalReference: { original_filed_on: filedOn, original_form_variant: variant, confirmation_number: confirmation, provider_label: provider } }
        : { statuteExtensionAuthority: authority });
      setFile(null);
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
          <Button variant="ghost" size="sm" loading={busy === `download:${current.id}`} onClick={() => onDownload(current.id, current.file_name)}>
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
          <div className="space-y-1.5">
            <Label htmlFor={`${field}-file`}>{current ? 'Replace file' : 'Upload file'}</Label>
            <input
              id={`${field}-file`}
              type="file"
              className="block w-full text-sm text-neutral-700"
              onChange={event => setFile(event.target.files?.[0] ?? null)}
            />
          </div>
          {error && <p className="text-sm text-danger-700">{error}</p>}
          <Button type="submit" variant="outline" size="sm" loading={uploading} disabled={!file || fitBlocks941ss}>
            <Upload className="mr-1 h-4 w-4" aria-hidden="true" />
            {current ? 'Replace proof' : 'Attach proof'}
          </Button>
        </form>
      )}
    </div>
  );
}
