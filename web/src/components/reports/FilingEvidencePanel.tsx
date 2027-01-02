import { formatGuamDateTime } from '@/lib/utils';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useW2cCorrectionsAvailability } from '@/hooks/useW2cCorrectionsAvailability';
import { adminClientDocumentsApi, reportsApi, type FilingDownload, type PayrollFilingEvent, type PayrollFilingEventType, type PayrollFilingRecord, type PayrollFilingEvidenceType } from '@/services/api';

const LABELS: Record<PayrollFilingEvidenceType, string> = {
  form_500_payment: 'Form 500 deposit',
  w1: 'Guam W-1',
  swica: 'SWICA / SW-2',
  federal_941: 'Federal Form 941',
  w2_gu_w3_ss: 'W-2GU / W-3SS wage submission',
  form_1099_nec: '1099-NEC / 1096 information return',
};

const EVENT_LABELS: Record<PayrollFilingEventType, string> = {
  submitted: 'Record submission',
  resubmitted: 'Record resubmission',
  accepted: 'Record acceptance',
  accepted_with_errors: 'Record accepted with errors',
  rejected: 'Record rejection',
  correction_needed: 'Record correction needed',
};

function messageForStatus(filing: PayrollFilingRecord | null, isPayment: boolean) {
  if (!filing) return isPayment ? 'No payment receipt recorded.' : 'No agency submission recorded.';
  if (filing.status === 'submitted') return isPayment ? 'Payment initiated; confirmation is still pending.' : 'Submitted; waiting for the agency result.';
  if (filing.status === 'accepted') return isPayment ? 'Payment confirmed with retained proof.' : 'Agency acceptance recorded.';
  if (filing.status === 'accepted_with_errors') return isPayment
    ? 'Payment was received with an issue; resolve it and retain the retry confirmation.'
    : 'Accepted with errors; correct the filing and record the resubmission.';
  if (filing.status === 'needs_correction') return isPayment
    ? 'The payment record needs a correction; resolve it and retain the new confirmation.'
    : 'A correction is required; prepare it and retain the new submission receipt.';
  return isPayment ? 'Payment was rejected; resolve it and retain the retry confirmation.' : 'Rejected; correct the filing and record the resubmission.';
}

// "accepted_with_errors" -> "Accepted with errors", for statuses and history.
function statusText(value: string) {
  const words = value.replaceAll('_', ' ');
  return words.charAt(0).toUpperCase() + words.slice(1);
}

function toneForStatus(status?: PayrollFilingRecord['status']) {
  if (status === 'accepted') return 'success' as const;
  if (status === 'rejected' || status === 'accepted_with_errors' || status === 'needs_correction') return 'warning' as const;
  return 'outline' as const;
}

function nextEvents(filing: PayrollFilingRecord | null, hasAmendmentChildren = false): PayrollFilingEventType[] {
  if (!filing) return ['submitted'];
  if ((filing.filing_kind ?? 'original') !== 'original') return [];
  if (filing.superseded_at) return [];
  if (filing.status === 'submitted') return ['accepted', 'accepted_with_errors', 'rejected'];
  if (hasAmendmentChildren) return [];
  if (filing.status === 'accepted_with_errors' || filing.status === 'rejected' || filing.status === 'needs_correction') return ['resubmitted'];
  if (filing.status === 'accepted') return ['correction_needed'];
  return [];
}

function selectActionableFiling(
  attempts: PayrollFilingRecord[],
  fallback: PayrollFilingRecord | null,
): PayrollFilingRecord | null {
  const originalFallback = fallback && (fallback.filing_kind ?? 'original') === 'original' ? fallback : null;
  const originals = attempts.filter((attempt) => (attempt.filing_kind ?? 'original') === 'original');
  if (originals.length === 0) return originalFallback;

  const active = originals.filter((attempt) => !attempt.superseded_at && attempt.status !== 'rejected');
  const nonSuperseded = originals.filter((attempt) => !attempt.superseded_at);
  const pool = active.length > 0 ? active : nonSuperseded.length > 0 ? nonSuperseded : originals;
  return [...pool].sort(
    (a, b) => (b.sequence_number ?? 1) - (a.sequence_number ?? 1) || b.id - a.id,
  )[0] ?? originalFallback;
}

const AGENCY_LABELS: Record<string, string> = {
  ssa: 'Social Security (BSO)',
  drt: 'Guam DRT (GuamTax)',
};

function amendmentAgencyLabel(amendment: PayrollFilingRecord) {
  if (amendment.agency && amendment.agency !== 'legacy') return amendment.agency_label || AGENCY_LABELS[amendment.agency] || amendment.agency;
  return 'Legacy';
}

function eventLabel(eventType: PayrollFilingEventType, isPayment: boolean) {
  if (!isPayment) return EVENT_LABELS[eventType];
  return {
    submitted: 'Record payment initiation',
    resubmitted: 'Record payment retry',
    accepted: 'Confirm payment',
    accepted_with_errors: 'Record payment issue',
    rejected: 'Record payment rejection',
    correction_needed: 'Record payment correction',
  }[eventType];
}

function guamDateTimeLocalValue(date = new Date()) {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Pacific/Guam',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(date);
  const value = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  return `${value.year}-${value.month}-${value.day}T${value.hour}:${value.minute}`;
}

function guamDateTimeWithOffset(value: FormDataEntryValue | null) {
  if (typeof value !== 'string' || value === '') return value;
  return `${value}:00+10:00`;
}

function filingDueDate(year: number) {
  const date = new Date(Date.UTC(year + 1, 0, 31));
  while ([0, 6].includes(date.getUTCDay())) date.setUTCDate(date.getUTCDate() + 1);
  return date.toLocaleDateString('en-US', { timeZone: 'UTC', month: 'short', day: 'numeric', year: 'numeric' });
}

type FilingEvidencePanelProps = {
  filingType: PayrollFilingEvidenceType;
  taxYear: number;
  quarter?: number;
  preparationReady: boolean;
  readinessMessage: string;
  companyId?: number;
  agency?: string;
  onFilingStatusChange?: (status: PayrollFilingRecord['status'] | null) => void;
  /** Changes when a final file was just downloaded elsewhere on the page, so the list of final files reloads. */
  filesRefreshKey?: number;
};

export function FilingEvidencePanel(props: FilingEvidencePanelProps) {
  const [agency, setAgency] = useState('ssa');
  // Remount on a new filing scope so a save still in flight for the old one
  // can't land in the new one.
  const scopeKey = [props.companyId ?? 'current', props.filingType, props.taxYear, props.quarter ?? '', props.agency ?? ''].join(':');
  if (!props.quarter && props.taxYear >= 2026 && !props.agency) return <div>
    {props.filingType === 'w2_gu_w3_ss' && <label className="text-sm">Agency<select className="ml-2 min-h-11 rounded border px-2" value={agency} onChange={(event) => setAgency(event.target.value)}><option value="ssa">Social Security (BSO)</option><option value="drt">Guam DRT (GuamTax)</option></select></label>}
    <FilingEvidencePanelContent key={`${scopeKey}:${agency}`} {...props} agency={props.filingType === 'form_1099_nec' ? 'drt' : agency} />
  </div>;
  return <FilingEvidencePanelContent key={scopeKey} {...props} />;
}

function WageCorrectionLink({ companyId, filingId, taxYear, agency }: {
  companyId: number;
  filingId: number;
  taxYear: number;
  agency: string;
}) {
  const auth = useOptionalAuth();
  const available = useW2cCorrectionsAvailability(companyId, !!auth && !auth.isClient && auth.hasCapability('payroll_operations'));
  if (!available) return null;

  const query = new URLSearchParams({
    company_id: String(companyId), tax_year: String(taxYear), filing_id: String(filingId), agency,
  });
  return <ButtonLink to={`/app/w2c-corrections?${query}`} size="sm" variant="outline" className="min-h-11 sm:min-h-9">Open W-2c corrections</ButtonLink>;
}

function EventTimelineList({
  events,
  onDownload,
  className = 'mt-4 space-y-2 border-t border-neutral-200 pt-3',
}: {
  events: PayrollFilingEvent[];
  onDownload: (documentId: number, fallbackName: string) => void;
  className?: string;
}) {
  if (events.length === 0) return null;

  return (
    <ol className={className}>
      {[...events].reverse().map((entry) => (
        <li key={entry.id} className="flex flex-wrap items-start justify-between gap-2 text-xs">
          <div className="min-w-0">
            <p className="font-semibold text-neutral-800">{statusText(entry.event_type)} · {entry.reference_number}</p>
            <p className="mt-0.5 text-neutral-500">{formatGuamDateTime(entry.occurred_at, { second: undefined })} by {entry.recorded_by}</p>
            {entry.notes && <p className="mt-1 max-w-2xl text-neutral-600">{entry.notes}</p>}
          </div>
          {entry.file_digest && <p className="text-neutral-600">Uploaded file reference: {entry.file_digest.slice(0, 12)}</p>}
          {entry.evidence_document && (
            <Button
              type="button"
              size="sm"
              variant="ghost"
              className="min-h-11 sm:min-h-9"
              onClick={() => onDownload(entry.evidence_document!.id, entry.evidence_document!.file_name)}
            >
              Download proof
            </Button>
          )}
        </li>
      ))}
    </ol>
  );
}

function FilingEvidencePanelContent({
  filingType,
  taxYear,
  quarter,
  preparationReady,
  readinessMessage,
  companyId,
  agency,
  onFilingStatusChange,
  filesRefreshKey = 0,
}: {
  filingType: PayrollFilingEvidenceType;
  taxYear: number;
  quarter?: number;
  preparationReady: boolean;
  readinessMessage: string;
  /** Pin every request to this client instead of the app's current one. */
  companyId?: number;
  agency?: string;
  onFilingStatusChange?: (status: PayrollFilingRecord['status'] | null) => void;
  filesRefreshKey?: number;
}) {
  const [loadAttempt, setLoadAttempt] = useState(0);
  const [downloadId, setDownloadId] = useState('');
  // True once someone picks a file by hand: a reload keeps that pick, unless they press Refresh files.
  const pickedDownloadRef = useRef(false);
  const [downloads, setDownloads] = useState<FilingDownload[]>([]);
  const currentDownload = downloads.find((file) => file.current);
  const [legacy, setLegacy] = useState<PayrollFilingRecord | null>(null);
  const formId = useId();
  const referenceInput = useRef<HTMLInputElement>(null);
  const [filing, setFiling] = useState<PayrollFilingRecord | null>(null);
  const [filings, setFilings] = useState<PayrollFilingRecord[]>([]);
  const [amendments, setAmendments] = useState<PayrollFilingRecord[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [eventType, setEventType] = useState<PayrollFilingEventType | null>(null);
  const [formTargetFilingId, setFormTargetFilingId] = useState<number | null>(null);
  const [formSession, setFormSession] = useState(0);
  const [saving, setSaving] = useState(false);
  const loadGenerationRef = useRef(0);
  const appliedLoadsRef = useRef(0);
  const idempotencyKeyRef = useRef<string | null>(null);
  const mountedRef = useRef(true);
  const scopeKey = `${companyId ?? ''}:${filingType}:${agency ?? ''}:${taxYear}:${quarter ?? ''}`;
  const scopeKeyRef = useRef(scopeKey);
  scopeKeyRef.current = scopeKey;
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);
  const onFilingStatusChangeRef = useRef(onFilingStatusChange);
  useEffect(() => {
    onFilingStatusChangeRef.current = onFilingStatusChange;
  }, [onFilingStatusChange]);
  const isPayment = filingType === 'form_500_payment';

  useEffect(() => {
    let active = true;
    const generation = ++loadGenerationRef.current;
    const isCurrent = () => active && generation === loadGenerationRef.current;
    setLoading(true);
    setError(null);
    void reportsApi.payrollFilingRecord(filingType, taxYear, quarter, companyId, agency)
      .then((response) => {
        if (isCurrent()) {
          appliedLoadsRef.current += 1;
          const nextFilings = (response.filings ?? (response.filing ? [response.filing] : []))
            .filter((attempt) => (attempt.filing_kind ?? 'original') === 'original');
          const nextActionable = selectActionableFiling(nextFilings, response.filing);
          setFilings(nextFilings);
          setAmendments(response.amendments ?? []);
          setFiling(nextActionable);
          onFilingStatusChangeRef.current?.(nextActionable?.status ?? null);
          setDownloads(response.downloads || []);
          setDownloadId((chosen) => pickedDownloadRef.current && response.downloads?.some((file) => String(file.id) === chosen)
            ? chosen : String(response.downloads?.find((file) => file.current)?.id || ''));
          setLegacy(response.legacy_filing || null);
        }
      })
      .catch((err) => { if (isCurrent()) setError(err instanceof Error ? err.message : 'Unable to load filing evidence'); })
      .finally(() => { if (isCurrent()) setLoading(false); });
    return () => { active = false; };
  }, [loadAttempt, filesRefreshKey, agency, companyId, filingType, quarter, setError, taxYear]);

  const activeFiling = selectActionableFiling(filings, filing);
  const correctionAgency = activeFiling?.agency ?? agency ?? 'legacy';
  const needsWageCorrection = companyId && filingType === 'w2_gu_w3_ss' && activeFiling?.status === 'needs_correction'
    && !activeFiling.superseded_at
    && (correctionAgency === 'ssa' || correctionAgency === 'drt' || taxYear < 2026);
  const formTargetChanged = Boolean(eventType) && formTargetFilingId !== (activeFiling?.id ?? null);

  function openForm(type: PayrollFilingEventType) {
    idempotencyKeyRef.current = null;
    pickedDownloadRef.current = false;
    setError(null);
    setDownloadId(String(downloads.find((file) => file.current)?.id || ''));
    setFormTargetFilingId(activeFiling?.id ?? null);
    setEventType(type);
    setFormSession((value) => value + 1);
  }

  function closeForm() {
    idempotencyKeyRef.current = null;
    pickedDownloadRef.current = false;
    setError(null);
    setDownloadId(String(downloads.find((file) => file.current)?.id || ''));
    setFormTargetFilingId(null);
    setEventType(null);
  }

  async function submitEvent(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!eventType || saving || formStale) return;

    const form = event.currentTarget;
    const data = new FormData(form);
    const receipt = data.get('file');
    if (!quarter && receipt instanceof File && receipt.size === 0) data.delete('file');
    const occurredAt = guamDateTimeWithOffset(data.get('occurred_at'));
    if (occurredAt) data.set('occurred_at', occurredAt);
    data.append('filing_type', filingType);
    if (agency) data.append('agency', agency);
    data.append('tax_year', String(taxYear));
    if (quarter) data.append('quarter', String(quarter));
    if (formTargetFilingId != null) data.append('filing_record_id', String(formTargetFilingId));
    data.append('event_type', eventType);
    const idempotencyKey = idempotencyKeyRef.current || crypto.randomUUID();
    idempotencyKeyRef.current = idempotencyKey;
    data.append('idempotency_key', idempotencyKey);
    setSaving(true);
    setError(null);
    const saveStartedGeneration = loadGenerationRef.current;
    const saveStartedAppliedLoads = appliedLoadsRef.current;
    const saveStartedScopeKey = scopeKeyRef.current;
    try {
      const response = await reportsApi.recordPayrollFilingEvent(data, companyId);
      if (!mountedRef.current || scopeKeyRef.current !== saveStartedScopeKey) {
        return;
      }
      if (loadGenerationRef.current !== saveStartedGeneration || appliedLoadsRef.current !== saveStartedAppliedLoads) {
        // A refresh started or landed while this save was in flight, so the
        // panel may already show newer records than this response. Reload
        // instead of overwriting them.
        closeForm();
        form.reset();
        setLoadAttempt((value) => value + 1);
        return;
      }
      // A refresh may have read the old filing before this save completed.
      loadGenerationRef.current += 1;
      setLoading(false);
      const nextFilings = (response.filings ?? (response.filing ? [response.filing] : []))
        .filter((attempt) => (attempt.filing_kind ?? 'original') === 'original');
      const nextActionable = selectActionableFiling(nextFilings, response.filing);
      setFilings(nextFilings);
      if (response.amendments) setAmendments(response.amendments);
      setFiling(nextActionable);
      onFilingStatusChangeRef.current?.(nextActionable?.status ?? null);
      closeForm();
      form.reset();
    } catch (err) {
      if (mountedRef.current && scopeKeyRef.current === saveStartedScopeKey) {
        setError(err instanceof Error ? err.message : 'Unable to save filing evidence');
      }
    } finally {
      if (mountedRef.current && scopeKeyRef.current === saveStartedScopeKey) {
        setSaving(false);
      }
    }
  }

  async function downloadEvidence(documentId: number, fallbackName: string) {
    try {
      setError(null);
      const response = await adminClientDocumentsApi.download(documentId, companyId);
      const url = URL.createObjectURL(response.blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = response.filename || fallbackName;
      link.click();
      URL.revokeObjectURL(url);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to download evidence');
    }
  }

  // The API reads every agency's amendments; the loaded list only covers the
  // agency on screen, so it is a fallback for older responses.
  const hasAmendmentChildren = activeFiling?.has_amendment_children ?? Boolean(
    activeFiling && amendments.some((amendment) => amendment.supersedes_filing_record_id === activeFiling.id),
  );
  const availableEvents = nextEvents(activeFiling, hasAmendmentChildren);
  const formEventUnavailable = eventType !== null && !availableEvents.includes(eventType);
  const formStale = formTargetChanged || formEventUnavailable;
  const tone = toneForStatus(activeFiling?.status);
  const annual = !quarter && taxYear >= 2026;
  const needsSigner = !annual && !isPayment && eventType && ['submitted', 'resubmitted'].includes(eventType);
  const needsNotes = eventType === 'accepted_with_errors' || eventType === 'rejected' || eventType === 'correction_needed';
  const annualResult = annual && ['accepted', 'accepted_with_errors', 'rejected'].includes(eventType ?? '');
  const uploadReference = activeFiling && [...activeFiling.events].reverse()
    .find((entry) => entry.event_type === 'submitted' || entry.event_type === 'resubmitted')?.reference_number;
  const receiptReference = annualResult ? uploadReference || activeFiling?.confirmation_number : '';
  const correctionReference = !isPayment && eventType === 'correction_needed'
    ? uploadReference || (activeFiling?.lineage_preserved ? activeFiling.confirmation_number : '') : '';
  const hasMultipleAttempts = filings.length > 1;
  const orderedAttempts = [...filings].sort(
    (a, b) => (b.sequence_number ?? 1) - (a.sequence_number ?? 1) || b.id - a.id,
  );
  const orderedAmendments = [...amendments].sort(
    (a, b) => (b.sequence_number ?? 1) - (a.sequence_number ?? 1) || b.id - a.id,
  );
  const showAmendmentAgency = filingType === 'w2_gu_w3_ss' || new Set(amendments.map((amendment) => amendment.agency ?? '')).size > 1;
  const currentAttemptNumber = activeFiling?.sequence_number ?? (filings.length || 1);
  const preservesLineageOnResubmit = eventType === 'resubmitted' && Boolean(activeFiling?.lineage_preserved || hasMultipleAttempts);

  return (
    <div className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-4">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <p className="text-sm font-semibold text-neutral-950">{agency && AGENCY_LABELS[agency] ? `${filingType === 'form_1099_nec' ? '1099s' : 'W-2s'} to ${AGENCY_LABELS[agency]}` : `${LABELS[filingType]} evidence`}</p>
          {/* A year-end filing not sent yet says so once, with its due date, below. */}
          <p aria-live="polite" className={annual && !loading && !activeFiling ? 'sr-only' : 'mt-1 text-xs leading-5 text-neutral-600'}>{loading ? 'Loading receipts…' : messageForStatus(activeFiling, isPayment)}</p>
        </div>
        <div className="flex flex-wrap items-center gap-1.5">
          {hasMultipleAttempts && activeFiling && (
            <Badge variant="outline">Attempt #{currentAttemptNumber}</Badge>
          )}
          {(activeFiling || !annual) && <Badge variant={tone}>{activeFiling ? statusText(activeFiling.status) : 'Not submitted'}</Badge>}
        </div>
      </div>

      {annual && <p className="mt-2 text-xs">{activeFiling ? `${statusText(activeFiling.status)} ${formatGuamDateTime(activeFiling.resolved_at || activeFiling.submitted_at, { second: undefined })} · confirmation ${activeFiling.confirmation_number}` : currentDownload ? `Final file downloaded ${formatGuamDateTime(currentDownload.created_at, { second: undefined })} — record the submission` : downloads.length ? `The downloaded file is out of date — download the final file again in Print and file` : `Not filed yet — due ${filingDueDate(taxYear)}`}</p>}
      {!annual && activeFiling?.lineage_preserved && !hasMultipleAttempts && (
        <p className="mt-2 text-xs text-neutral-600">
          Confirmation {activeFiling.confirmation_number} · Submitted {formatGuamDateTime(activeFiling.submitted_at, { second: undefined })}
        </p>
      )}
      {legacy && agency === 'ssa' && <details className="mt-3 text-xs"><summary>Earlier W-2 history — agency not recorded</summary><p>This history does not confirm either portal submission.</p>{legacy.events.map((entry) => <div key={entry.id} className="mt-2 flex flex-wrap items-center justify-between gap-2"><p>{statusText(entry.event_type)} · {entry.reference_number} · {formatGuamDateTime(entry.occurred_at, { second: undefined })} by {entry.recorded_by}{entry.notes && ` · ${entry.notes}`}</p>{entry.evidence_document && <Button type="button" size="md" variant="outline" onClick={() => void downloadEvidence(entry.evidence_document!.id, entry.evidence_document!.file_name)}>Download proof</Button>}</div>)}</details>}
      {activeFiling?.source_changed && (
        <div className="mt-3 rounded-lg border border-warning-300 bg-warning-50 px-3 py-2 text-xs text-warning-900">
          Filing data changed after this was filed; a correction may be needed.
        </div>
      )}

      {!preparationReady && !activeFiling && (
        <p className="mt-3 rounded-lg border border-warning-200 bg-warning-50 px-3 py-2 text-xs text-warning-900">{readinessMessage}</p>
      )}

      {!loading && (availableEvents.length > 0 || needsWageCorrection) && (
        <div className="mt-3 flex flex-wrap gap-2 empty:hidden">
          {needsWageCorrection && <WageCorrectionLink companyId={companyId} filingId={activeFiling.id} taxYear={taxYear} agency={correctionAgency} />}
          {availableEvents.map((type) => (
            <Button
              key={type}
              type="button"
              size="sm"
              variant={type === 'accepted' ? 'default' : 'outline'}
              className="min-h-11 sm:min-h-9"
              disabled={(!activeFiling && !preparationReady) || saving || formTargetChanged}
              onClick={() => openForm(type)}
            >
              {eventLabel(type, isPayment)}
            </Button>
          ))}
        </div>
      )}

      {eventType && (
        <form key={formSession} id={formId} onSubmit={submitEvent} className="mt-4 space-y-3 rounded-xl border border-neutral-300 bg-white p-4">
          <div>
            <p className="text-sm font-semibold text-neutral-950">{eventLabel(eventType, isPayment)}</p>
            <p className="mt-1 text-xs text-neutral-500">{annual ? 'Add a portal receipt or agency response if available (optional).' : 'Attach the portal receipt or agency response.'}</p>
            {preservesLineageOnResubmit && !formStale && (
              <p className="mt-1 text-xs text-neutral-600">
                Records Attempt #{currentAttemptNumber + 1} as a replacement original while preserving Attempt #{currentAttemptNumber} immutably.
              </p>
            )}
          </div>
          {formTargetChanged && (
            <div role="status" className="rounded-lg border border-warning-300 bg-warning-50 px-3 py-2 text-xs text-warning-900">
              A newer filing attempt was loaded after you opened this form. Close and reopen the form to record against the latest filing attempt.
            </div>
          )}
          {!formTargetChanged && formEventUnavailable && (
            <div role="status" className="rounded-lg border border-warning-300 bg-warning-50 px-3 py-2 text-xs text-warning-900">
              This filing changed after you opened this form, and this action is no longer available. Close the form to continue.
            </div>
          )}
          {annual && ['submitted', 'resubmitted'].includes(eventType) && <div>
            <label className="block text-xs font-semibold">Final file uploaded
              <select name="download_audit_id" required value={downloadId} onChange={(event) => { pickedDownloadRef.current = true; setDownloadId(event.target.value); }} className="mt-1 min-h-11 w-full rounded-md border px-2 text-sm">
                <option value="">Choose a final file</option>
                {downloads.map((file) => <option key={file.id} value={file.id}>{formatGuamDateTime(file.created_at, { second: undefined })} · {file.actor_name} · {file.file_digest.slice(0, 12)}{file.current ? '' : ' · out of date'}</option>)}
              </select>
            </label>
            {downloads.length === 0 && <p className="mt-2 text-xs">Download the final {filingType === 'w2_gu_w3_ss' ? 'W-2' : '1099'} e-file in Print and file first.</p>}
            <Button type="button" size="sm" variant="outline" className="min-h-11 sm:min-h-9" disabled={saving || loading} onClick={() => { pickedDownloadRef.current = false; setLoadAttempt((value) => value + 1); }}>Refresh files</Button>
          </div>}
          <div className="grid gap-3 sm:grid-cols-2">
            <div>
              <label className="block text-xs font-semibold text-neutral-600">
                {isPayment ? 'Payment confirmation number' : correctionReference ? 'Agency reference or accepted filing receipt number' : 'Agency reference number'}
                <input ref={referenceInput} name="reference_number" required defaultValue={receiptReference} className="mt-1 h-11 w-full rounded-md border border-neutral-300 px-3 text-sm text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-1" />
              </label>
              {receiptReference && <p className="mt-1 text-xs text-neutral-600">Filled from the upload receipt. Change it if the agency gave you a different number for the result.</p>}
              {correctionReference && <Button type="button" size="sm" variant="ghost" className="mt-1 min-h-11 sm:min-h-9" disabled={saving || formStale}
                onClick={() => {
                  if (referenceInput.current) {
                    referenceInput.current.value = correctionReference;
                    referenceInput.current.focus();
                  }
                }}>Use the accepted filing’s receipt number</Button>}
            </div>
            <Input label="Event date and time (Guam)" name="occurred_at" type="datetime-local" required defaultValue={guamDateTimeLocalValue()} />
            <label className="text-xs font-semibold text-neutral-600">
              Prepared / recorded by
              <input name="preparer_name" required className="mt-1 h-11 w-full rounded-md border border-neutral-300 px-3 text-sm text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-1" />
            </label>
            {needsSigner && (
              <label className="text-xs font-semibold text-neutral-600">
                Authorized signer
                <input name="signer_name" required className="mt-1 h-11 w-full rounded-md border border-neutral-300 px-3 text-sm text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-1" />
              </label>
            )}
            {needsSigner && (
              <label className="text-xs font-semibold text-neutral-600">
                Signer title (optional)
                <input name="signer_title" className="mt-1 h-11 w-full rounded-md border border-neutral-300 px-3 text-sm text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-1" />
              </label>
            )}
            <label className="text-xs font-semibold text-neutral-600 sm:col-span-2">
              Receipt or agency response {annual ? '(optional)' : ''}
              <input name="file" type="file" required={!annual} accept=".pdf,.png,.jpg,.jpeg,.webp,.txt,.csv,.doc,.docx,.xls,.xlsx" className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 py-2 text-sm text-neutral-700 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-1 file:mr-3 file:rounded-md file:border-0 file:bg-neutral-100 file:px-3 file:py-1 file:text-xs file:font-semibold" />
            </label>
            <label className="text-xs font-semibold text-neutral-600 sm:col-span-2">
              Notes {needsNotes ? '(required)' : '(optional)'}
              <textarea name="notes" required={needsNotes} className="mt-1 min-h-24 w-full rounded-md border border-neutral-300 px-3 py-2 text-sm text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-1" placeholder={needsNotes ? 'Describe the errors, rejection, and next action.' : 'Add context that will help the next reviewer.'} />
            </label>
          </div>
          <div className="flex flex-wrap gap-2">
            <Button type="submit" size="sm" className="min-h-11 sm:min-h-9" disabled={saving || formStale}>{saving ? 'Saving evidence…' : 'Save evidence'}</Button>
            <Button
              type="button"
              size="sm"
              variant="outline"
              className="min-h-11 sm:min-h-9"
              disabled={saving}
              onClick={closeForm}
            >
              Cancel
            </Button>
          </div>
        </form>
      )}

      {error && <><ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />{!eventType && <Button type="button" variant="outline" onClick={() => setLoadAttempt((value) => value + 1)}>Try again</Button>}</>}

      {hasMultipleAttempts ? (
        <section aria-label="Filing attempt history" className="mt-4 space-y-3 border-t border-neutral-200 pt-3">
          <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">
            Filing history ({orderedAttempts.length} attempts)
          </p>
          <ol className="space-y-3">
            {orderedAttempts.map((attempt) => {
              const attemptNumber = attempt.sequence_number ?? 1;
              const isSuperseded = Boolean(attempt.superseded_at);
              const isCurrent = attempt.id === activeFiling?.id && !isSuperseded;
              return (
                <li
                  key={attempt.id}
                  className={
                    isSuperseded
                      ? 'rounded-lg border border-neutral-200 bg-neutral-100/70 p-3'
                      : 'rounded-lg border border-neutral-300 bg-white p-3'
                  }
                >
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div className="min-w-0">
                      <p className="text-xs font-semibold text-neutral-900">
                        Attempt #{attemptNumber}
                      </p>
                      <p className="mt-0.5 text-xs text-neutral-600">
                        Confirmation {attempt.confirmation_number} · Submitted {formatGuamDateTime(attempt.submitted_at, { second: undefined })}
                        {attempt.resolved_at && ` · Resolved ${formatGuamDateTime(attempt.resolved_at, { second: undefined })}`}
                        {attempt.superseded_at && ` · Superseded ${formatGuamDateTime(attempt.superseded_at, { second: undefined })}`}
                      </p>
                    </div>
                    <div className="flex flex-wrap items-center gap-1.5">
                      {isCurrent && <Badge variant="outline">Current</Badge>}
                      {isSuperseded && <Badge variant="outline">Superseded</Badge>}
                      <Badge variant={toneForStatus(attempt.status)}>{statusText(attempt.status)}</Badge>
                    </div>
                  </div>
                  <EventTimelineList
                    events={attempt.events}
                    onDownload={(documentId, fallbackName) => void downloadEvidence(documentId, fallbackName)}
                    className="mt-2.5 space-y-2 border-t border-neutral-200/80 pt-2.5"
                  />
                </li>
              );
            })}
          </ol>
        </section>
      ) : (
        activeFiling && activeFiling.events.length > 0 && (
          <EventTimelineList
            events={activeFiling.events}
            onDownload={(documentId, fallbackName) => void downloadEvidence(documentId, fallbackName)}
          />
        )
      )}

      {orderedAmendments.length > 0 && (
        <section aria-label="Amendment history" className="mt-4 space-y-3 border-t border-neutral-200 pt-3">
          <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">
            Amendment history ({orderedAmendments.length} {orderedAmendments.length === 1 ? 'amendment' : 'amendments'})
          </p>
          <ol className="space-y-3">
            {orderedAmendments.map((amendment) => {
              const amendmentNumber = amendment.sequence_number ?? 1;
              const trackLabel = amendment.amendment_track === 'adjustment'
                ? 'Adjustment'
                : amendment.amendment_track === 'claim'
                  ? 'Claim'
                  : null;
              const agencyLabel = showAmendmentAgency ? amendmentAgencyLabel(amendment) : null;
              return (
                <li
                  key={amendment.id}
                  className="rounded-lg border border-neutral-300 bg-white p-3"
                >
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div className="min-w-0">
                      <p className="text-xs font-semibold text-neutral-900">
                        {agencyLabel ? `${agencyLabel} · ` : ''}Amendment #{amendmentNumber}{trackLabel ? ` · ${trackLabel}` : ''}
                      </p>
                      <p className="mt-0.5 text-xs text-neutral-600">
                        Confirmation {amendment.confirmation_number} · Submitted {formatGuamDateTime(amendment.submitted_at, { second: undefined })}
                        {amendment.resolved_at && ` · Resolved ${formatGuamDateTime(amendment.resolved_at, { second: undefined })}`}
                      </p>
                      {amendment.external_original_reference && (
                        <p className="mt-0.5 text-xs text-neutral-500">
                          External original: {String(amendment.external_original_reference.provider_label ?? 'Prior provider')}
                          {amendment.external_original_reference.confirmation_number ? ` · ${String(amendment.external_original_reference.confirmation_number)}` : ''}
                        </p>
                      )}
                    </div>
                    <div className="flex flex-wrap items-center gap-1.5">
                      {trackLabel && <Badge variant="outline">{trackLabel}</Badge>}
                      {amendment.external_original_reference && <Badge variant="outline">External original</Badge>}
                      <Badge variant={toneForStatus(amendment.status)}>{statusText(amendment.status)}</Badge>
                    </div>
                  </div>
                  {amendment.external_original_document && (
                    <div className="mt-2">
                      <Button
                        type="button"
                        size="sm"
                        variant="ghost"
                        className="min-h-11 sm:min-h-9"
                        onClick={() => void downloadEvidence(amendment.external_original_document!.id, amendment.external_original_document!.file_name)}
                      >
                        Download external original proof
                      </Button>
                    </div>
                  )}
                  <EventTimelineList
                    events={amendment.events}
                    onDownload={(documentId, fallbackName) => void downloadEvidence(documentId, fallbackName)}
                    className="mt-2.5 space-y-2 border-t border-neutral-200/80 pt-2.5"
                  />
                </li>
              );
            })}
          </ol>
        </section>
      )}
    </div>
  );
}
