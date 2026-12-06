import { useState, type FormEvent } from 'react';
import { Send } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { form941xApi, type Form941xDetail } from '@/services/form-941x';

interface FilingSubmissionPanelProps {
  detail: Form941xDetail;
  onRecorded: () => void;
}

function defaultOccurredAt() {
  return `${guamBusinessDate()}T12:00`;
}

function generateIdempotencyKey() {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `f941x-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

export function FilingSubmissionPanel({ detail, onRecorded }: FilingSubmissionPanelProps) {
  const submission = detail.filing_submission;
  const [occurredAt, setOccurredAt] = useState(defaultOccurredAt);
  const [referenceNumber, setReferenceNumber] = useState('');
  const [preparerName, setPreparerName] = useState(detail.prepared_by_name ?? '');
  const [notes, setNotes] = useState('');
  const [file, setFile] = useState<File | null>(null);
  const [outcomeType, setOutcomeType] = useState<'accepted' | 'accepted_with_errors' | 'rejected'>('accepted');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!submission) return null;

  const linked = submission.amendment_filing_record;
  const canSubmitOrResubmit = submission.can_submit || submission.can_resubmit;
  const isResubmit = submission.can_resubmit;

  const submitFiling = async (event: FormEvent) => {
    event.preventDefault();
    if (!referenceNumber.trim() || !preparerName.trim() || !notes.trim() || !file) return;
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
      if (occurredAt) {
        formData.append('occurred_at', new Date(occurredAt).toISOString());
      }
      formData.append('reference_number', referenceNumber.trim());
      formData.append('preparer_name', preparerName.trim());
      formData.append('notes', notes.trim());
      formData.append('idempotency_key', generateIdempotencyKey());
      formData.append('file', file);

      await form941xApi.recordFilingEvent(formData);
      setReferenceNumber('');
      setNotes('');
      setFile(null);
      onRecorded();
    } catch (failure) {
      setError(failure instanceof Error && failure.message ? failure.message : 'Could not record Form 941-X filing submission.');
    } finally {
      setSubmitting(false);
    }
  };

  const submitOutcome = async (event: FormEvent) => {
    event.preventDefault();
    if (!linked || !referenceNumber.trim() || !preparerName.trim() || !file) return;
    if ((outcomeType === 'accepted_with_errors' || outcomeType === 'rejected') && !notes.trim()) return;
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
      formData.append('event_type', outcomeType);
      if (occurredAt) {
        formData.append('occurred_at', new Date(occurredAt).toISOString());
      }
      formData.append('reference_number', referenceNumber.trim());
      formData.append('preparer_name', preparerName.trim());
      if (notes.trim()) formData.append('notes', notes.trim());
      formData.append('idempotency_key', generateIdempotencyKey());
      formData.append('file', file);

      await form941xApi.recordFilingEvent(formData);
      setReferenceNumber('');
      setNotes('');
      setFile(null);
      onRecorded();
    } catch (failure) {
      setError(failure instanceof Error && failure.message ? failure.message : 'Could not record agency filing outcome.');
    } finally {
      setSubmitting(false);
    }
  };

  if (!linked && !canSubmitOrResubmit && !submission.can_record_outcome) return null;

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
        <p className="text-xs text-neutral-700">
          Linked filing record: confirmation <span className="font-medium text-neutral-950">{linked.confirmation_number}</span>
          {linked.submitted_at ? ` · submitted ${linked.submitted_at.slice(0, 10)}` : ''}.
          Agency receipt outcomes do not release the quarter hold; record the verified IRS disposition below once settled.
        </p>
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
              label="Filing date & time"
              type="datetime-local"
              value={occurredAt}
              onChange={event => setOccurredAt(event.target.value)}
            />
            <Input
              label="Confirmation / receipt number"
              value={referenceNumber}
              onChange={event => setReferenceNumber(event.target.value)}
              placeholder="MEF-941X-001"
            />
            <Input
              label="Preparer name"
              value={preparerName}
              onChange={event => setPreparerName(event.target.value)}
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-submission-notes">Filing notes (required)</Label>
            <Textarea
              id="filing-submission-notes"
              rows={2}
              value={notes}
              onChange={event => setNotes(event.target.value)}
              placeholder="Summarize transmission channel and filing confirmation details."
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-submission-file">Agency submission receipt / proof (required)</Label>
            <input
              id="filing-submission-file"
              type="file"
              className="block w-full text-sm text-neutral-700"
              onChange={event => setFile(event.target.files?.[0] ?? null)}
            />
          </div>
          <div className="flex justify-end">
            <Button
              type="submit"
              loading={submitting}
              disabled={!referenceNumber.trim() || !preparerName.trim() || !notes.trim() || !file}
            >
              <Send className="mr-1.5 h-4 w-4" aria-hidden="true" />
              {isResubmit ? 'Record resubmission' : 'Record filing submission'}
            </Button>
          </div>
        </form>
      )}

      {submission.can_record_outcome && !canSubmitOrResubmit && (
        <form aria-label="Record agency receipt outcome" onSubmit={event => void submitOutcome(event)} className="space-y-3 border-t border-neutral-200 pt-3">
          <div className="grid gap-3 sm:grid-cols-3">
            <Select
              label="Agency receipt outcome"
              value={outcomeType}
              onChange={event => setOutcomeType(event.target.value as 'accepted' | 'accepted_with_errors' | 'rejected')}
              options={[
                { value: 'accepted', label: 'Accepted' },
                { value: 'accepted_with_errors', label: 'Accepted with errors' },
                { value: 'rejected', label: 'Rejected' },
              ]}
            />
            <Input
              label="Response reference number"
              value={referenceNumber}
              onChange={event => setReferenceNumber(event.target.value)}
            />
            <Input
              label="Recorded by (preparer)"
              value={preparerName}
              onChange={event => setPreparerName(event.target.value)}
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-outcome-notes">
              Agency response notes {outcomeType === 'accepted' ? '(optional)' : '(required)'}
            </Label>
            <Textarea
              id="filing-outcome-notes"
              rows={2}
              value={notes}
              onChange={event => setNotes(event.target.value)}
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="filing-outcome-file">Agency response file (required)</Label>
            <input
              id="filing-outcome-file"
              type="file"
              className="block w-full text-sm text-neutral-700"
              onChange={event => setFile(event.target.files?.[0] ?? null)}
            />
          </div>
          <div className="flex justify-end">
            <Button
              type="submit"
              variant="outline"
              loading={submitting}
              disabled={!referenceNumber.trim() || !preparerName.trim() || !file || ((outcomeType !== 'accepted') && !notes.trim())}
            >
              Record agency receipt outcome
            </Button>
          </div>
        </form>
      )}
    </section>
  );
}
