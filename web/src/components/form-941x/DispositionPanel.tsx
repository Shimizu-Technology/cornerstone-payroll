import { useState, type ReactElement } from 'react';
import { CheckCircle2, Download, ShieldAlert, XCircle } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import { guamBusinessDate, guamBusinessDateFromTimestamp } from '@/lib/payrollBusinessDate';
import type {
  Form941xDetail,
  Form941xDisposition,
  Form941xDispositionInput,
  Form941xLineKey,
  Form941xSubmissionAttempt,
} from '@/services/form-941x';

const DISPOSITION_LABELS: Record<Form941xDisposition, string> = {
  pending: 'Pending IRS disposition',
  applied_as_filed: 'Applied as filed',
  partially_allowed: 'Partially allowed',
  denied: 'Denied',
  withdrawn_or_resolved: 'Withdrawn or resolved',
  abandoned_unfiled: 'Abandoned (never filed)',
};

type DispositionChoice = Exclude<Form941xDisposition, 'pending'>;

interface DispositionPanelProps {
  detail: Form941xDetail;
  busy: boolean;
  busyKey?: string | null;
  onDownloadProof?: (documentId: number, filename: string) => void;
  onSubmit: (input: Omit<Form941xDispositionInput, 'lock_version'>) => void;
}

function SubmissionAttemptsList({
  attempts,
  busyKey,
  onDownloadProof,
}: {
  attempts: Form941xSubmissionAttempt[];
  busyKey?: string | null;
  onDownloadProof?: (documentId: number, filename: string) => void;
}): ReactElement | null {
  if (attempts.length === 0) return null;

  return (
    <div
      data-testid="submission-attempts-history"
      className="space-y-2 rounded-md border border-neutral-200 bg-white p-3"
    >
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-700">
        Recorded submission attempts ({attempts.length})
      </p>
      <ul className="space-y-1.5 text-xs">
        {attempts.map(attempt => (
          <li
            key={attempt.id}
            data-testid={`submission-attempt-${attempt.id}`}
            className="flex flex-wrap items-center justify-between gap-2 rounded border border-neutral-100 bg-neutral-50/70 px-2.5 py-1.5"
          >
            <div className="flex items-center gap-2">
              {attempt.mef_processing_rejection_confirmed ? (
                <CheckCircle2 className="h-3.5 w-3.5 shrink-0 text-success-600" aria-hidden="true" />
              ) : (
                <XCircle className="h-3.5 w-3.5 shrink-0 text-warning-600" aria-hidden="true" />
              )}
              <span>
                <span className="font-medium text-neutral-900">Attempt #{attempt.sequence_number}</span>
                {' · '}
                {attempt.confirmation_number}
                {attempt.submitted_at ? ` · ${guamBusinessDateFromTimestamp(attempt.submitted_at)}` : ''}
              </span>
            </div>
            <div className="flex flex-wrap items-center gap-1.5">
              <Badge variant={attempt.status === 'accepted' ? 'success' : attempt.status === 'rejected' ? 'danger' : 'info'}>
                {attempt.status.replace(/_/g, ' ')}
              </Badge>
              {attempt.mef_processing_rejection_confirmed ? (
                <Badge variant="outline">
                  Confirmed unfiled MeF rejection
                  {attempt.mef_rejection?.mef_submission_id ? ` (${attempt.mef_rejection.mef_submission_id})` : ''}
                </Badge>
              ) : (
                <Badge variant="warning">No confirmed unfiled MeF rejection</Badge>
              )}
              {attempt.proof_document_id && onDownloadProof && (
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  className="min-h-11 sm:min-h-9"
                  loading={busyKey === `download:${attempt.proof_document_id}`}
                  disabled={Boolean(busyKey)}
                  onClick={() => onDownloadProof(
                    attempt.proof_document_id!,
                    attempt.proof_filename || `form_941x_attempt_${attempt.sequence_number}_proof.pdf`,
                  )}
                >
                  <Download className="mr-1 h-3.5 w-3.5" aria-hidden="true" />
                  Download proof
                </Button>
              )}
            </div>
          </li>
        ))}
      </ul>
    </div>
  );
}

export function DispositionPanel({ detail, busy, busyKey, onDownloadProof, onSubmit }: DispositionPanelProps): ReactElement | null {
  const [choice, setChoice] = useState<DispositionChoice>('applied_as_filed');
  const [reference, setReference] = useState('');
  const [note, setNote] = useState('');
  const [dispositionDate, setDispositionDate] = useState('');
  const [confirmed, setConfirmed] = useState(false);
  const [deltas, setDeltas] = useState<Partial<Record<Form941xLineKey, string>>>({});

  const attempts = detail.submission_attempts ?? [];
  const abandonedEligibility = detail.abandoned_unfiled_eligibility;
  const abandonedBlocked = choice === 'abandoned_unfiled' && abandonedEligibility !== undefined && !abandonedEligibility.eligible;

  const lineKeys = (Object.keys(detail.line_values) as Array<Form941xLineKey | 'totals'>)
    .filter((key): key is Form941xLineKey => key !== 'totals');

  const missingProof: string[] = [];
  if (!reference.trim()) {
    missingProof.push(
      choice === 'abandoned_unfiled'
        ? 'the MeF rejection ID or other proof reference'
        : 'the IRS notice, transcript, or letter reference',
    );
  }
  if (choice === 'abandoned_unfiled') {
    if (!confirmed) missingProof.push('confirmation that the form was never filed');
    if (!note.trim()) missingProof.push('how you verified it was never filed');
  } else if (!dispositionDate && !note.trim()) {
    missingProof.push('the IRS notice date or how you verified the outcome');
  }
  if (choice === 'partially_allowed' && !lineKeys.some(key => deltas[key]?.trim())) {
    missingProof.push('the IRS-allowed change for at least one line');
  }

  const canRecord = detail.permissions.can_record_disposition;

  if (!canRecord && detail.irs_disposition === 'pending' && attempts.length === 0) {
    return null;
  }

  return (
    <div className="space-y-3" data-testid="disposition-panel">
      {attempts.length > 0 && (
        <SubmissionAttemptsList
          attempts={attempts}
          busyKey={busyKey}
          onDownloadProof={onDownloadProof}
        />
      )}

      {canRecord && (
        <form
          aria-label="Record IRS disposition"
          className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/60 p-3"
          onSubmit={event => {
            event.preventDefault();
            if (missingProof.length > 0 || abandonedBlocked) return;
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
            <Input
              label="IRS notice, transcript, or proof reference"
              value={reference}
              onChange={event => setReference(event.target.value)}
            />
            <Input
              label="IRS notice or transcript date"
              type="date"
              max={guamBusinessDate()}
              value={dispositionDate}
              onChange={event => setDispositionDate(event.target.value)}
            />
          </div>

          {choice === 'partially_allowed' && (
            <div className="grid gap-3 sm:grid-cols-2">
              {lineKeys.map(key => {
                const isOverreported = detail.process_type !== 'underreported';
                return (
                  <Input
                    key={key}
                    label={`Line ${detail.line_values[key]!.line_number}: IRS-allowed change`}
                    inputMode="decimal"
                    placeholder={isOverreported ? '-1000.00' : '1000.00'}
                    value={deltas[key] ?? ''}
                    helperText={
                      `Filed Column 3 difference: ${formatForm941xMoney(detail.line_values[key]!.difference)}`
                      + (isOverreported
                        ? ' · Enter a negative amount (e.g. -1000.00) or 0.00.'
                        : ' · Enter a positive amount (e.g. 1000.00) or 0.00.')
                    }
                    onChange={event => setDeltas(current => ({ ...current, [key]: event.target.value }))}
                  />
                );
              })}
            </div>
          )}

          {choice === 'abandoned_unfiled' && (
            <div className="space-y-2">
              {abandonedBlocked && (
                <Alert tone="error" className="text-xs" data-testid="abandoned-unfiled-blocked-warning">
                  <div className="flex items-start gap-2">
                    <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
                    <p>
                      {abandonedEligibility?.reason
                        ?? 'An earlier submission attempt lacks a confirmed unfiled MeF processing rejection. Use Withdrawn or resolved with verified IRS withdrawal/resolution proof instead.'}
                    </p>
                  </div>
                </Alert>
              )}
              <label className="flex items-start gap-2 text-sm">
                <input
                  type="checkbox"
                  className="mt-0.5"
                  checked={confirmed}
                  disabled={abandonedBlocked}
                  onChange={event => setConfirmed(event.target.checked)}
                />
                <span>I confirmed this form was never filed, or MeF rejected it as unfiled.</span>
              </label>
            </div>
          )}

          <div className="space-y-1.5">
            <Label htmlFor="disposition-note">How you verified it</Label>
            <Textarea id="disposition-note" rows={2} value={note} onChange={event => setNote(event.target.value)} />
          </div>

          {missingProof.length > 0 && !abandonedBlocked && (
            <p className="text-xs text-neutral-600" data-testid="disposition-proof-needed">
              Still needed: {missingProof.join('; ')}.
            </p>
          )}
          <div className="flex justify-end">
            <Button type="submit" loading={busy} disabled={missingProof.length > 0 || abandonedBlocked}>
              Record outcome
            </Button>
          </div>
        </form>
      )}

      {detail.irs_disposition !== 'pending' && (
        <div className="rounded-lg border border-neutral-200 bg-neutral-50/60 p-3 text-sm text-neutral-700">
          <p>
            IRS outcome: <span className="font-medium text-neutral-950">{DISPOSITION_LABELS[detail.irs_disposition]}</span>
            {detail.irs_disposition_recorded_by_name ? ` · recorded by ${detail.irs_disposition_recorded_by_name}` : ''}
          </p>
          {detail.verified_applied_deltas && Object.keys(detail.verified_applied_deltas).length > 0 && (
            <p className="mt-1 text-xs text-neutral-600">
              Verified IRS-applied deltas:{' '}
              {Object.entries(detail.verified_applied_deltas)
                .map(([key, val]) => `${key}: ${formatForm941xMoney(val)}`)
                .join(', ')}
            </p>
          )}
        </div>
      )}
    </div>
  );
}
