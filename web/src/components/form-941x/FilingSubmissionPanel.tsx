import { useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Download, RotateCcw, Send } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { guamBusinessDateFromTimestamp } from '@/lib/payrollBusinessDate';
import { form941xApi, type Form941xDetail } from '@/services/form-941x';

interface FilingSubmissionPanelProps {
  detail: Form941xDetail;
  busyKey?: string | null;
  onDownloadProof?: (documentId: number, filename: string) => void;
  onRecorded: () => void;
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
  const value = Object.fromEntries(parts.map(part => [part.type, part.value]));
  return `${value.year}-${value.month}-${value.day}T${value.hour}:${value.minute}`;
}

function guamDateTimeWithOffset(value: string): string {
  const trimmed = value.trim();
  if (!trimmed) return '';
  if (/(?:[zZ]|[+-]\d{2}:\d{2})$/.test(trimmed)) return trimmed;
  return trimmed.length === 16 ? `${trimmed}:00+10:00` : `${trimmed}+10:00`;
}

function generateIdempotencyKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `f941x-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

export function FilingSubmissionPanel({ detail, busyKey, onDownloadProof, onRecorded }: FilingSubmissionPanelProps): ReactElement | null {
  const submission = detail.filing_submission;
  const [submissionOccurredAt, setSubmissionOccurredAt] = useState<string>(() => guamDateTimeLocalValue());
  const [submissionReference, setSubmissionReference] = useState<string>('');
  const [submissionPreparer, setSubmissionPreparer] = useState<string>(detail.prepared_by_name ?? '');
  const [submissionNotes, setSubmissionNotes] = useState<string>('');
  const [submissionFile, setSubmissionFile] = useState<File | null>(null);
  const submissionFileInputRef = useRef<HTMLInputElement | null>(null);
  const [submissionIdempotencyKey, setSubmissionIdempotencyKey] = useState<string>(() => generateIdempotencyKey());

  const [outcomeOccurredAt, setOutcomeOccurredAt] = useState<string>(() => guamDateTimeLocalValue());
  const [outcomeType, setOutcomeType] = useState<'accepted' | 'accepted_with_errors' | 'rejected'>('accepted');
  const [outcomeReference, setOutcomeReference] = useState<string>('');
  const [outcomePreparer, setOutcomePreparer] = useState<string>(detail.prepared_by_name ?? '');
  const [outcomeNotes, setOutcomeNotes] = useState<string>('');
  const [outcomeFile, setOutcomeFile] = useState<File | null>(null);
  const outcomeFileInputRef = useRef<HTMLInputElement | null>(null);
  const [outcomeIdempotencyKey, setOutcomeIdempotencyKey] = useState<string>(() => generateIdempotencyKey());
  const [mefProcessingRejection, setMefProcessingRejection] = useState<boolean>(false);
  const [mefSubmissionId, setMefSubmissionId] = useState<string>('');
  const [mefRejectCodesText, setMefRejectCodesText] = useState<string>('');

  const [submitting, setSubmitting] = useState<boolean>(false);
  const [reopening, setReopening] = useState<boolean>(false);
  const [error, setError] = useState<string | null>(null);

  if (!submission) return null;

  const linked = submission.amendment_filing_record;
  const canSubmitOrResubmit = submission.can_submit || submission.can_resubmit;
  const canReopen = Boolean(submission.can_reopen_after_rejection);
  const isResubmit = submission.can_resubmit;

  const rotateSubmissionKey = (): void => {
    setSubmissionIdempotencyKey(generateIdempotencyKey());
  };

  const rotateOutcomeKey = (): void => {
    setOutcomeIdempotencyKey(generateIdempotencyKey());
  };

  const submitFiling = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!submissionReference.trim() || !submissionPreparer.trim() || !submissionNotes.trim() || !submissionFile) return;
    setSubmitting(true);
    setError(null);
    try {
      const formData = new FormData();
      formData.append('filing_type', 'federal_941');
      formData.append('filing_kind', 'amendment');
      formData.append('amendment_track', detail.amendment_track);
      formData.append('tax_year', String(detail.tax_year));
      formData.append('quarter', String(detail.quarter));
      formData.append('correction_record_type', 'Form941xCorrection');
      formData.append('correction_record_id', String(detail.id));
      formData.append('event_type', isResubmit ? 'resubmitted' : 'submitted');
      if (isResubmit && linked) {
        formData.append('filing_record_id', String(linked.id));
      }
      if (submission.chain_head_id !== null) {
        formData.append('expected_head_id', String(submission.chain_head_id));
      }
      if (submission.effective_baseline_id !== null) {
        formData.append('expected_effective_baseline_id', String(submission.effective_baseline_id));
      }
      if (detail.correction_group_id) {
        formData.append('correction_group_id', detail.correction_group_id);
      }
      const chstTimestamp = guamDateTimeWithOffset(submissionOccurredAt);
      if (chstTimestamp) {
        formData.append('occurred_at', chstTimestamp);
      }
      formData.append('reference_number', submissionReference.trim());
      formData.append('preparer_name', submissionPreparer.trim());
      formData.append('notes', submissionNotes.trim());
      formData.append('idempotency_key', submissionIdempotencyKey);
      formData.append('file', submissionFile);

      await form941xApi.recordFilingEvent(formData);
      setSubmissionReference('');
      setSubmissionNotes('');
      setSubmissionFile(null);
      if (submissionFileInputRef.current) submissionFileInputRef.current.value = '';
      setSubmissionOccurredAt(guamDateTimeLocalValue());
      setOutcomeOccurredAt(guamDateTimeLocalValue());
      setSubmissionIdempotencyKey(generateIdempotencyKey());
      onRecorded();
    } catch (failure) {
      setError(failure instanceof Error && failure.message ? failure.message : 'Could not record Form 941-X filing submission.');
    } finally {
      setSubmitting(false);
    }
  };

  const parsedMefRejectCodes = mefRejectCodesText
    .split(/[\s,]+/)
    .map(code => code.trim())
    .filter(Boolean);
  const mefRejectionIncomplete = outcomeType === 'rejected'
    && mefProcessingRejection
    && (!mefSubmissionId.trim() || parsedMefRejectCodes.length === 0);

  const submitOutcome = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!linked || !outcomeReference.trim() || !outcomePreparer.trim() || !outcomeFile) return;
    if ((outcomeType === 'accepted_with_errors' || outcomeType === 'rejected') && !outcomeNotes.trim()) return;
    if (mefRejectionIncomplete) return;
    setSubmitting(true);
    setError(null);
    try {
      const formData = new FormData();
      formData.append('filing_type', 'federal_941');
      formData.append('filing_kind', 'amendment');
      formData.append('amendment_track', detail.amendment_track);
      formData.append('tax_year', String(detail.tax_year));
      formData.append('quarter', String(detail.quarter));
      formData.append('filing_record_id', String(linked.id));
      if (submission.chain_head_id !== null) {
        formData.append('expected_head_id', String(submission.chain_head_id));
      }
      if (submission.effective_baseline_id !== null) {
        formData.append('expected_effective_baseline_id', String(submission.effective_baseline_id));
      }
      if (detail.correction_group_id) {
        formData.append('correction_group_id', detail.correction_group_id);
      }
      formData.append('event_type', outcomeType);
      const chstTimestamp = guamDateTimeWithOffset(outcomeOccurredAt);
      if (chstTimestamp) {
        formData.append('occurred_at', chstTimestamp);
      }
      formData.append('reference_number', outcomeReference.trim());
      formData.append('preparer_name', outcomePreparer.trim());
      if (outcomeNotes.trim()) formData.append('notes', outcomeNotes.trim());
      if (outcomeType === 'rejected' && (mefProcessingRejection || mefSubmissionId.trim() || parsedMefRejectCodes.length > 0)) {
        formData.append('mef_processing_rejection', mefProcessingRejection ? 'true' : 'false');
        if (mefSubmissionId.trim()) formData.append('mef_submission_id', mefSubmissionId.trim());
        if (chstTimestamp) formData.append('rejected_at', chstTimestamp);
        parsedMefRejectCodes.forEach(code => formData.append('reject_codes[]', code));
      }
      formData.append('idempotency_key', outcomeIdempotencyKey);
      formData.append('file', outcomeFile);

      await form941xApi.recordFilingEvent(formData);
      setOutcomeReference('');
      setOutcomeNotes('');
      setOutcomeFile(null);
      if (outcomeFileInputRef.current) outcomeFileInputRef.current.value = '';
      setMefProcessingRejection(false);
      setMefSubmissionId('');
      setMefRejectCodesText('');
      setOutcomeOccurredAt(guamDateTimeLocalValue());
      setOutcomeIdempotencyKey(generateIdempotencyKey());
      onRecorded();
    } catch (failure) {
      setError(failure instanceof Error && failure.message ? failure.message : 'Could not record agency filing outcome.');
    } finally {
      setSubmitting(false);
    }
  };

  const reopenAfterRejection = async (): Promise<void> => {
    setReopening(true);
    setError(null);
    try {
      await form941xApi.reopenAfterRejection(detail.id, detail.lock_version);
      onRecorded();
    } catch (failure) {
      setError(failure instanceof Error && failure.message ? failure.message : 'Could not reopen this Form 941-X after rejection.');
    } finally {
      setReopening(false);
    }
  };

  if (!linked && !canSubmitOrResubmit && !submission.can_record_outcome && !canReopen) return null;

  return (
    <section
      aria-label="Form 941-X filing submission"
      data-testid="filing-submission-panel"
      className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3 text-sm"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="text-sm font-semibold text-neutral-950">IRS Filing Submission &amp; Receipt Evidence</h3>
        {linked && (
          <Badge variant={linked.status === 'accepted' ? 'success' : linked.status === 'rejected' ? 'danger' : 'info'}>
            Amendment #{linked.sequence_number} · {linked.status.replace(/_/g, ' ')}
          </Badge>
        )}
      </div>

      {linked && (
        <div className="flex flex-wrap items-center justify-between gap-2">
          <p className="text-xs text-neutral-700">
            Linked filing record: confirmation <span className="font-medium text-neutral-950">{linked.confirmation_number}</span>
            {linked.submitted_at ? ` · submitted ${guamBusinessDateFromTimestamp(linked.submitted_at)}` : ''}.
            Agency receipt outcomes do not release the quarter hold; record the verified IRS disposition below once settled.
          </p>
          {linked.proof_document_id && onDownloadProof && (
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="min-h-11 sm:min-h-9"
              loading={busyKey === `download:${linked.proof_document_id}`}
              disabled={Boolean(busyKey)}
              onClick={() => onDownloadProof(
                linked.proof_document_id!,
                linked.proof_filename || `form_941x_amendment_${linked.sequence_number}_proof.pdf`,
              )}
            >
              <Download className="mr-1 h-3.5 w-3.5" aria-hidden="true" />
              Download proof
            </Button>
          )}
        </div>
      )}

      {canReopen && (
        <div className="flex flex-wrap items-center justify-between gap-2 rounded-md border border-warning-200 bg-warning-50/60 p-3 text-xs">
          <p className="text-warning-900">
            This submission was rejected. Reopen the Form 941-X to edit lines, Schedule B, or certifications, then re-review and mark ready before resubmitting.
          </p>
          <Button
            type="button"
            variant="outline"
            size="sm"
            data-testid="reopen-after-rejection-button"
            loading={reopening}
            onClick={() => void reopenAfterRejection()}
          >
            <RotateCcw className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />
            Reopen to fix &amp; resubmit
          </Button>
        </div>
      )}

      {error && <Alert tone="error" className="text-xs">{error}</Alert>}

      {canSubmitOrResubmit && (
        <form aria-label="Record Form 941-X filing submission" onSubmit={event => void submitFiling(event)} className="space-y-3">
          <p className="text-xs text-neutral-600">
            {isResubmit
              ? 'Resubmit this rejected Form 941-X amendment. Re-verifies statutory deadlines, baseline, and W-2c linkage at the recorded submission date.'
              : 'Record filing submission to atomically bind this Form 941-X to the federal Form 941 amendment filing chain and mark it filed.'}
          </p>
          <div className="grid gap-3 sm:grid-cols-3">
            <Input
              label="Filing date & time (Guam / ChST)"
              type="datetime-local"
              value={submissionOccurredAt}
              onChange={event => {
                setSubmissionOccurredAt(event.target.value);
                rotateSubmissionKey();
              }}
            />
            <Input
              label="Confirmation / receipt number"
              value={submissionReference}
              onChange={event => {
                setSubmissionReference(event.target.value);
                rotateSubmissionKey();
              }}
              placeholder="MEF-941X-001"
            />
            <Input
              label="Preparer name"
              value={submissionPreparer}
              onChange={event => {
                setSubmissionPreparer(event.target.value);
                rotateSubmissionKey();
              }}
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-submission-notes">Filing notes (required)</Label>
            <Textarea
              id="filing-submission-notes"
              rows={2}
              value={submissionNotes}
              onChange={event => {
                setSubmissionNotes(event.target.value);
                rotateSubmissionKey();
              }}
              placeholder="Summarize transmission channel and filing confirmation details."
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-submission-file">Agency submission receipt / proof (required)</Label>
            <input
              ref={submissionFileInputRef}
              id="filing-submission-file"
              type="file"
              className="block w-full text-sm text-neutral-700"
              onChange={event => {
                setSubmissionFile(event.target.files?.[0] ?? null);
                rotateSubmissionKey();
              }}
            />
          </div>
          <div className="flex justify-end">
            <Button
              type="submit"
              loading={submitting}
              disabled={!submissionReference.trim() || !submissionPreparer.trim() || !submissionNotes.trim() || !submissionFile}
            >
              <Send className="mr-1.5 h-4 w-4" aria-hidden="true" />
              {isResubmit ? 'Record resubmission' : 'Record filing submission'}
            </Button>
          </div>
        </form>
      )}

      {submission.can_record_outcome && !canSubmitOrResubmit && (
        <form aria-label="Record agency receipt outcome" onSubmit={event => void submitOutcome(event)} className="space-y-3 border-t border-neutral-200 pt-3">
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
            <Select
              label="Agency receipt outcome"
              value={outcomeType}
              onChange={event => {
                setOutcomeType(event.target.value as 'accepted' | 'accepted_with_errors' | 'rejected');
                rotateOutcomeKey();
              }}
              options={[
                { value: 'accepted', label: 'Accepted' },
                { value: 'accepted_with_errors', label: 'Accepted with errors' },
                { value: 'rejected', label: 'Rejected' },
              ]}
            />
            <Input
              label="Agency response date & time (Guam / ChST)"
              type="datetime-local"
              value={outcomeOccurredAt}
              onChange={event => {
                setOutcomeOccurredAt(event.target.value);
                rotateOutcomeKey();
              }}
            />
            <Input
              label="Response reference number"
              value={outcomeReference}
              onChange={event => {
                setOutcomeReference(event.target.value);
                rotateOutcomeKey();
              }}
            />
            <Input
              label="Recorded by (preparer)"
              value={outcomePreparer}
              onChange={event => {
                setOutcomePreparer(event.target.value);
                rotateOutcomeKey();
              }}
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-outcome-notes">
              Agency response notes {outcomeType === 'accepted' ? '(optional)' : '(required)'}
            </Label>
            <Textarea
              id="filing-outcome-notes"
              rows={2}
              value={outcomeNotes}
              onChange={event => {
                setOutcomeNotes(event.target.value);
                rotateOutcomeKey();
              }}
            />
          </div>
          {outcomeType === 'rejected' && (
            <fieldset
              data-testid="mef-rejection-fields"
              className="space-y-3 rounded-md border border-neutral-200 bg-white p-3"
            >
              <legend className="px-1 text-xs font-semibold text-neutral-800">
                Optional MeF processing-rejection proof (IRS Pub. 4163 §3.19)
              </legend>
              <label className="flex items-start gap-2 text-xs text-neutral-800">
                <input
                  type="checkbox"
                  className="mt-0.5"
                  checked={mefProcessingRejection}
                  onChange={event => {
                    setMefProcessingRejection(event.target.checked);
                    rotateOutcomeKey();
                  }}
                />
                <span>
                  Confirmed unfiled MeF processing rejection (required on every attempt if abandoning unfiled)
                </span>
              </label>
              <div className="grid gap-3 sm:grid-cols-2">
                <Input
                  label="MeF submission ID"
                  value={mefSubmissionId}
                  placeholder="MEF-SUB-001"
                  onChange={event => {
                    setMefSubmissionId(event.target.value);
                    rotateOutcomeKey();
                  }}
                />
                <Input
                  label="MeF reject codes (comma-separated)"
                  value={mefRejectCodesText}
                  placeholder="F941X-001, R0000-500"
                  onChange={event => {
                    setMefRejectCodesText(event.target.value);
                    rotateOutcomeKey();
                  }}
                />
              </div>
            </fieldset>
          )}
          <div className="space-y-1.5">
            <Label htmlFor="filing-outcome-file">Agency response file (required)</Label>
            <input
              ref={outcomeFileInputRef}
              id="filing-outcome-file"
              type="file"
              className="block w-full text-sm text-neutral-700"
              onChange={event => {
                setOutcomeFile(event.target.files?.[0] ?? null);
                rotateOutcomeKey();
              }}
            />
          </div>
          <div className="flex justify-end">
            <Button
              type="submit"
              variant="outline"
              loading={submitting}
              disabled={
                !outcomeReference.trim()
                || !outcomePreparer.trim()
                || !outcomeFile
                || ((outcomeType !== 'accepted') && !outcomeNotes.trim())
                || mefRejectionIncomplete
              }
            >
              Record agency receipt outcome
            </Button>
          </div>
        </form>
      )}
    </section>
  );
}
