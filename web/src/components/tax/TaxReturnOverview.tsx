import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { ArrowRightLeft, ClipboardCheck, Mail, PenLine } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import {
  billOf, centsToDollarsInput, errorCode, FILED_STATUSES, formatCents, guamDueLabel, isInReviewStage, JURISDICTION_LABELS, OUTCOME_LABELS,
  parseDollarsToCents, RETURN_FILING_STATUS_LABELS, SIGNATURE_STATUS_LABELS, signatureComplete, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import {
  taxPracticeApi, type TaxClientEmailPreview, type TaxOutcomeStatus, type TaxPersonReference, type TaxReturnDetail,
  type TaxReturnFilingStatus, type TaxSignatureStatus, type TaxWorkflowStage,
} from '@/services/tax-practice';
import { CheckboxRow, DetailItem } from './TaxFormParts';
import { PersonSelect } from './TaxPickers';
import { useTaxPractice } from './TaxPracticeContext';
import { useReturnDraft } from './useReturnDraft';
import { useSingleFlight } from './useSingleFlight';

const SIGNATURE_REFUSAL = 'signature_required_before_filing';
const card = 'rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5';

interface PanelProps {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
}

const SIGNATURE_FIELD_ID = 'tax-signature-status';

/** Takes staff straight to the "Taxpayer's signature" setting further down the page. */
function SignatureSettingLink(): ReactElement {
  return (
    <a
      href={`#${SIGNATURE_FIELD_ID}`}
      className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0"
      onClick={(event) => {
        const field = document.getElementById(SIGNATURE_FIELD_ID);
        if (!field) return;
        event.preventDefault();
        field.scrollIntoView?.({ block: 'center' });
        field.focus({ preventScroll: true });
      }}
    >
      Go to the Taxpayer’s signature setting
    </a>
  );
}

function SignatureNeeded({ status, onMark, busy }: { status?: TaxSignatureStatus; onMark: (status: 'signed' | 'waived') => void; busy: boolean }): ReactElement {
  return (
    <Alert tone="warning" className="space-y-3">
      <p>
        <strong className="font-semibold">The taxpayer’s signature comes first.</strong>{' '}
        This step can only happen once the signature is marked <em>Signed</em>, or <em>Waived</em> when it isn’t needed.
        Right now it’s {SIGNATURE_STATUS_LABELS[status ?? 'not_needed'].toLowerCase()}. Nothing was changed.
      </p>
      <div className="flex flex-col gap-2 sm:flex-row">
        <Button type="button" variant="outline" disabled={busy} onClick={() => onMark('signed')}>Mark as signed</Button>
        <Button type="button" variant="ghost" disabled={busy} onClick={() => onMark('waived')}>Mark as waived</Button>
      </div>
      <SignatureSettingLink />
    </Alert>
  );
}

export interface EmailPreviewState { stageId: number; preview?: TaxClientEmailPreview; failed?: boolean }

/** Before a move to a stage that emails the client: what goes out, and a way to skip this one. */
export function ClientEmailNotice({ state, emailClient, onChange, disabled }: {
  state?: EmailPreviewState; emailClient: boolean; onChange: (value: boolean) => void; disabled: boolean;
}): ReactElement {
  const box = 'mt-3 rounded-xl border px-3.5 py-3 text-sm';
  if (!state || (!state.preview && !state.failed)) {
    return <p className="mt-3 text-sm text-neutral-600" role="status">Checking whether the client will be emailed…</p>;
  }
  const preview = state.preview;
  if (preview && !preview.will_email) {
    return (
      <p className={`${box} border-neutral-200 bg-neutral-50 text-neutral-700`} data-testid="client-email-notice" role="status">
        <Mail aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-[-3px] text-neutral-500" />
        The client won’t be emailed: {preview.skip_label ?? 'email is off for this client'}.
      </p>
    );
  }
  return (
    <div className={`${box} border-primary-200 bg-primary-50/50 text-neutral-800`} data-testid="client-email-notice">
      <p className="font-medium text-neutral-950" role="status">
        <Mail aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-[-3px] text-primary-700" />
        {!emailClient ? 'The client won’t be emailed about this move.'
          : preview?.subject ? <>The client will be emailed: <span className="break-words">‘{preview.subject}’</span></> : 'This stage emails the client.'}
      </p>
      <CheckboxRow
        label="Email the client"
        hint={`It goes out in ${preview?.hold_minutes ?? 5} minutes. If you move the return again before then, only the latest email goes.`}
        checked={emailClient}
        disabled={disabled}
        onChange={onChange}
      />
    </div>
  );
}

/** Where the return is in the practice's workflow, and moving it on. */
interface StagePanelProps extends PanelProps {
  stages: TaxWorkflowStage[];
  people?: TaxPersonReference[];
  /** The stage list couldn't load: say so instead of claiming there's no other stage. */
  stagesFailed?: boolean;
  onRetryStages?: () => void;
}

export function TaxReturnStagePanel({ taxReturn, stages, people = [], stagesFailed = false, onRetryStages, onSaved }: StagePanelProps): ReactElement {
  const context = useTaxPractice();
  const [target, setTarget] = useState('');
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [signatureRefused, setSignatureRefused] = useState(false);
  const [notice, setNotice] = useState<string>();
  const [pickingReviewer, setPickingReviewer] = useState(false);
  const [pendingReviewerId, setPendingReviewerId] = useState('');
  const choices = stages.filter((stage) => stage.is_active && stage.id !== taxReturn.stage?.id);
  const targetStage = stages.find((stage) => String(stage.id) === target);
  const needsSignature = Boolean(targetStage?.requires_signature_before_entry && !signatureComplete(taxReturn.signature_status));
  const inReviewStage = stages.find((stage) => stage.is_active && isInReviewStage(stage));
  const canSendForReview = Boolean(inReviewStage && taxReturn.stage?.id !== inReviewStage.id && !taxReturn.stage?.is_terminal);
  const [emailPreview, setEmailPreview] = useState<EmailPreviewState>();
  const [emailClient, setEmailClient] = useState(true);
  const emailingStageId = targetStage?.notify_client ? targetStage.id : undefined;
  const currentPreview = emailPreview?.stageId === emailingStageId ? emailPreview : undefined;
  const willEmail = Boolean(emailingStageId && (currentPreview?.preview?.will_email || currentPreview?.failed));

  useEffect(() => {
    setEmailClient(true);
    if (!emailingStageId) return;
    const controller = new AbortController();
    setEmailPreview({ stageId: emailingStageId });
    taxPracticeApi.previewClientEmail(taxReturn.id, emailingStageId, controller.signal)
      .then((preview) => {
        if (controller.signal.aborted) return;
        // No usable answer: assume the stage emails, so staff still get the skip box.
        setEmailPreview(preview && typeof preview === 'object' ? { stageId: emailingStageId, preview } : { stageId: emailingStageId, failed: true });
      })
      .catch(() => { if (!controller.signal.aborted) setEmailPreview({ stageId: emailingStageId, failed: true }); });
    return () => controller.abort();
  }, [taxReturn.id, emailingStageId]);

  async function move(): Promise<void> {
    if (!targetStage) return;
    await run(async () => {
      setFailure(undefined);
      setSignatureRefused(false);
      setNotice(undefined);
      try {
        const skipEmail = willEmail && !emailClient;
        const saved = skipEmail
          ? await taxPracticeApi.transitionReturn(taxReturn.id, targetStage.id, { skipClientEmail: true })
          : await taxPracticeApi.transitionReturn(taxReturn.id, targetStage.id);
        onSaved(saved);
        setTarget('');
        setPickingReviewer(false);
        const signatureNote = saved.signature_status === 'requested' && taxReturn.signature_status !== 'requested' ? ' A signature request was recorded.' : '';
        const emailNote = skipEmail ? ' The client wasn’t emailed.'
          : currentPreview?.preview?.will_email ? ` The client will be emailed in ${currentPreview.preview.hold_minutes ?? 5} minutes.` : '';
        setNotice(`Moved to ${targetStage.name}.${signatureNote}${emailNote}`);
      } catch (error) {
        if (errorCode(error) === SIGNATURE_REFUSAL) setSignatureRefused(true);
        else setFailure(`${validationMessage(error, 'The return couldn’t be moved.')} It stayed where it was.`);
      }
    });
  }

  async function sendForReview(reviewerId?: number | null): Promise<void> {
    if (!inReviewStage) return;
    await run(async () => {
      setFailure(undefined);
      setSignatureRefused(false);
      setNotice(undefined);
      let moved: TaxReturnDetail;
      try {
        moved = await taxPracticeApi.transitionReturn(taxReturn.id, inReviewStage.id);
        onSaved(moved);
      } catch (error) {
        if (errorCode(error) === SIGNATURE_REFUSAL) setSignatureRefused(true);
        else setFailure(`${validationMessage(error, 'The return couldn’t be sent for review.')} It stayed where it was.`);
        return;
      }

      setTarget('');
      setPickingReviewer(false);
      setPendingReviewerId('');

      if (reviewerId !== undefined && reviewerId !== (moved.reviewed_by?.id ?? null)) {
        try {
          const updated = await taxPracticeApi.updateReturn(taxReturn.id, { reviewed_by_id: reviewerId });
          onSaved(updated);
          const reviewerName = updated.reviewed_by?.name;
          setNotice(reviewerName ? `Sent to ${inReviewStage.name} for ${reviewerName}.` : `Moved to ${inReviewStage.name}.`);
        } catch (error) {
          setFailure(`Moved to ${inReviewStage.name}, but the reviewer couldn’t be assigned (${validationMessage(error, 'try again')}). Pick the reviewer under Details & team below.`);
        }
        return;
      }

      const reviewerName = moved.reviewed_by?.name;
      setNotice(reviewerName ? `Sent to ${inReviewStage.name} for ${reviewerName}.` : `Moved to ${inReviewStage.name}.`);
    });
  }

  function startSendForReview(): void {
    setFailure(undefined);
    setSignatureRefused(false);
    setNotice(undefined);
    if (taxReturn.reviewed_by?.id) {
      void sendForReview();
    } else {
      setPendingReviewerId('');
      setPickingReviewer(true);
    }
  }

  async function markSignature(status: 'signed' | 'waived'): Promise<void> {
    await run(async () => {
      setFailure(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, { signature_status: status });
        onSaved(saved);
        setSignatureRefused(false);
        setNotice(status === 'signed' ? 'Marked as signed. You can move the return on now.' : 'Signature waived. You can move the return on now.');
      } catch (error) {
        setFailure(`${validationMessage(error, 'The signature couldn’t be updated.')} Nothing was changed.`);
      }
    });
  }

  return (
    <section aria-labelledby="tax-stage-title" className={card}>
      <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h2 id="tax-stage-title" className="text-base font-bold text-neutral-950">Stage</h2>
          <p className="mt-1 text-sm text-neutral-600">
            Now in <strong className="font-semibold text-neutral-950">{taxReturn.stage?.name ?? 'no stage yet'}</strong>
            {taxReturn.completed_at ? ` · finished ${formatGuamDate(taxReturn.completed_at)}` : ''}.
          </p>
        </div>
        <div className="flex flex-wrap items-center gap-2 text-sm text-neutral-700">
          <span>Signature</span>
          <Badge variant={signatureComplete(taxReturn.signature_status) ? 'success' : taxReturn.signature_status === 'requested' ? 'warning' : 'outline'}>
            {SIGNATURE_STATUS_LABELS[taxReturn.signature_status ?? 'not_needed']}
          </Badge>
        </div>
      </div>
      {stagesFailed && (
        <Alert tone="error" className="mt-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Stages couldn’t load, so the return can’t be moved right now.</span>
          {onRetryStages && <Button type="button" variant="outline" onClick={onRetryStages}>Try again</Button>}
        </Alert>
      )}
      <div className="mt-4 sm:w-80">
          <Select label="Move to" value={target} disabled={busy || choices.length === 0} onChange={(event) => { setTarget(event.target.value); setSignatureRefused(false); setFailure(undefined); }}>
            <option value="">{stagesFailed ? 'Stages couldn’t load' : choices.length === 0 ? 'No other active stage' : 'Choose a stage'}</option>
            {choices.map((stage) => (
              <option key={stage.id} value={stage.id}>{stage.name}{stage.requires_signature_before_entry && !signatureComplete(taxReturn.signature_status) ? ' (needs signature)' : ''}</option>
            ))}
          </Select>
      </div>
      {/* Before the button, so the email is read before the move is made. */}
      {emailingStageId && (
        <ClientEmailNotice state={currentPreview} emailClient={emailClient} onChange={setEmailClient} disabled={busy} />
      )}
      <div className="mt-3 flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
        <Button type="button" disabled={!targetStage} loading={busy} onClick={() => { void move(); }}>
          <ArrowRightLeft aria-hidden="true" className="mr-2 h-4 w-4" />Move return
        </Button>
        {canSendForReview && (
          <Button type="button" variant="outline" disabled={busy} onClick={startSendForReview}>
            <ClipboardCheck aria-hidden="true" className="mr-2 h-4 w-4" />Send for review
          </Button>
        )}
      </div>
      {pickingReviewer && inReviewStage && (
        <div className="mt-4 space-y-3 rounded-xl border border-primary-200 bg-primary-50/40 p-3.5">
          <p className="text-sm font-semibold text-neutral-950">Choose who should review this return (optional)</p>
          <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
            <div className="sm:w-64">
              <PersonSelect
                label="Reviewer for this hand-off"
                value={pendingReviewerId}
                current={taxReturn.reviewed_by}
                people={people}
                userId={context.user_id}
                disabled={busy}
                onChange={setPendingReviewerId}
              />
            </div>
            <div className="flex flex-col gap-2 sm:flex-row">
              <Button
                type="button"
                loading={busy}
                onClick={() => { void sendForReview(pendingReviewerId ? Number(pendingReviewerId) : null); }}
              >
                Confirm &amp; send for review
              </Button>
              <Button type="button" variant="ghost" disabled={busy} onClick={() => setPickingReviewer(false)}>
                Cancel
              </Button>
            </div>
          </div>
        </div>
      )}
      {needsSignature && !signatureRefused && (
        <p className="mt-2 text-sm text-warning-900">
          {targetStage?.name} needs the taxpayer’s signature marked Signed or Waived first. It’s {SIGNATURE_STATUS_LABELS[taxReturn.signature_status ?? 'not_needed'].toLowerCase()} now.{' '}
          <SignatureSettingLink />
        </p>
      )}
      <div className="mt-3 space-y-3" aria-live="polite">
        {signatureRefused && <SignatureNeeded status={taxReturn.signature_status} busy={busy} onMark={(status) => { void markSignature(status); }} />}
        {failure && <Alert tone="error">{failure}</Alert>}
        {notice && <Alert tone="success">{notice}</Alert>}
      </div>
    </section>
  );
}

interface FilingDraft { signature: TaxSignatureStatus; filing: TaxReturnFilingStatus; drt: string; irs: string }

const filingDraft = (taxReturn: TaxReturnDetail): FilingDraft => ({
  signature: taxReturn.signature_status ?? 'not_needed', filing: taxReturn.filing_status ?? 'not_filed',
  drt: taxReturn.drt_confirmation ?? '', irs: taxReturn.irs_confirmation ?? '',
});

/** Signature, filing status and the agencies' confirmation numbers. */
export function TaxReturnFilingPanel({ taxReturn, onSaved }: PanelProps): ReactElement {
  // Unsaved edits here survive a save in another panel; untouched fields follow it.
  const { draft, edit, settle } = useReturnDraft(taxReturn, filingDraft);
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [signatureRefused, setSignatureRefused] = useState(false);
  const [saved, setSavedNote] = useState(false);
  const change = (changes: Partial<FilingDraft>) => { edit(changes); setSavedNote(false); };

  const filedChoice = FILED_STATUSES.includes(draft.filing);
  const needsSignature = filedChoice && !signatureComplete(draft.signature);

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    await run(async () => {
      setFailure(undefined);
      setSignatureRefused(false);
      setSavedNote(false);
      try {
        const next = await taxPracticeApi.updateReturn(taxReturn.id, {
          signature_status: draft.signature, filing_status: draft.filing, drt_confirmation: draft.drt.trim() || null,
          irs_confirmation: draft.irs.trim() || null,
        });
        settle();
        onSaved(next);
        setSavedNote(true);
      } catch (error) {
        if (errorCode(error) === SIGNATURE_REFUSAL) setSignatureRefused(true);
        else setFailure(`${validationMessage(error, 'The filing details couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  return (
    <section aria-labelledby="tax-filing-title" className={card}>
      <h2 id="tax-filing-title" className="text-base font-bold text-neutral-950">Signature and filing</h2>
      <p className="mt-1 text-sm text-neutral-600">
        A return can be recorded as filed only after the taxpayer’s signature is marked Signed or Waived.
        {taxReturn.signed_at ? ` Signed ${formatGuamDate(taxReturn.signed_at)}.` : ''}
        {taxReturn.filed_at ? ` Filed ${formatGuamDate(taxReturn.filed_at)}.` : ''}
      </p>
      <form noValidate onSubmit={(event) => { void submit(event); }} className="mt-4 space-y-3">
        <div className="grid gap-3 sm:grid-cols-2">
          <Select id={SIGNATURE_FIELD_ID} label="Taxpayer’s signature" value={draft.signature} onChange={(event) => change({ signature: event.target.value as TaxSignatureStatus })}>
            {(Object.keys(SIGNATURE_STATUS_LABELS) as TaxSignatureStatus[]).map((value) => <option key={value} value={value}>{SIGNATURE_STATUS_LABELS[value]}</option>)}
          </Select>
          <Select label="Filing" value={draft.filing} onChange={(event) => change({ filing: event.target.value as TaxReturnFilingStatus })}>
            {(Object.keys(RETURN_FILING_STATUS_LABELS) as TaxReturnFilingStatus[]).map((value) => <option key={value} value={value}>{RETURN_FILING_STATUS_LABELS[value]}</option>)}
          </Select>
          <Input label="Guam DRT confirmation number" autoComplete="off" value={draft.drt} onChange={(event) => change({ drt: event.target.value })} />
          <Input label="IRS confirmation number" autoComplete="off" value={draft.irs} onChange={(event) => change({ irs: event.target.value })} />
        </div>
        {needsSignature && !signatureRefused && (
          <p className="text-sm text-warning-900">To record it as filed, set the signature to Signed or Waived too.</p>
        )}
        <div className="space-y-3" aria-live="polite">
          {signatureRefused && (
            <SignatureNeeded status={draft.signature} busy={busy} onMark={(status) => { change({ signature: status }); setSignatureRefused(false); }} />
          )}
          {failure && <Alert tone="error">{failure}</Alert>}
        </div>
        <div className="flex items-center gap-3">
          <Button type="submit" loading={busy}><PenLine aria-hidden="true" className="mr-2 h-4 w-4" />Save filing details</Button>
          <span role="status" className="min-h-5 text-sm text-success-800">{saved ? 'Saved.' : ''}</span>
        </div>
      </form>
    </section>
  );
}

interface OutcomeDraft { status: TaxOutcomeStatus; amount: string; notes: string }

const outcomeDraft = (taxReturn: TaxReturnDetail): OutcomeDraft => ({
  status: taxReturn.tax_outcome_status ?? 'unknown', amount: centsToDollarsInput(taxReturn.tax_outcome_amount_cents),
  notes: taxReturn.tax_outcome_notes ?? '',
});

/** Refund, tax due or no balance, with the amount. */
export function TaxReturnOutcomePanel({ taxReturn, onSaved }: PanelProps): ReactElement {
  const { draft, edit, settle } = useReturnDraft(taxReturn, outcomeDraft);
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [amountError, setAmountError] = useState<string>();
  const [saved, setSavedNote] = useState(false);
  const withAmount = draft.status === 'refund' || draft.status === 'tax_due';
  const change = (changes: Partial<OutcomeDraft>) => { edit(changes); setSavedNote(false); };

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    const cents = withAmount ? parseDollarsToCents(draft.amount) : 0;
    if (cents === null) {
      setAmountError('Enter an amount like 1,250.00.');
      return;
    }
    setAmountError(undefined);
    await run(async () => {
      setFailure(undefined);
      setSavedNote(false);
      try {
        const next = await taxPracticeApi.updateReturn(taxReturn.id, {
          tax_outcome_status: draft.status, tax_outcome_amount_cents: cents, tax_outcome_notes: draft.notes.trim() || null,
        });
        settle();
        onSaved(next);
        setSavedNote(true);
      } catch (error) {
        setFailure(`${validationMessage(error, 'The outcome couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  return (
    <section aria-labelledby="tax-outcome-title" className={card}>
      <h2 id="tax-outcome-title" className="text-base font-bold text-neutral-950">Tax outcome</h2>
      <form noValidate onSubmit={(event) => { void submit(event); }} className="mt-4 space-y-3">
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Result" value={draft.status} onChange={(event) => change({ status: event.target.value as TaxOutcomeStatus })}>
            {(Object.keys(OUTCOME_LABELS) as TaxOutcomeStatus[]).map((value) => <option key={value} value={value}>{OUTCOME_LABELS[value]}</option>)}
          </Select>
          {withAmount && (
            <Input label={draft.status === 'refund' ? 'Refund amount ($)' : 'Amount due ($)'} inputMode="decimal" value={draft.amount} error={amountError} onChange={(event) => change({ amount: event.target.value })} />
          )}
        </div>
        <div className="space-y-1.5">
          <label htmlFor={`tax-outcome-notes-${taxReturn.id}`} className={FIELD_LABEL}>Notes (optional)</label>
          <Textarea id={`tax-outcome-notes-${taxReturn.id}`} rows={2} value={draft.notes} onChange={(event) => change({ notes: event.target.value })} />
        </div>
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="flex items-center gap-3">
          <Button type="submit" variant="outline" loading={busy}>Save outcome</Button>
          <span role="status" className="min-h-5 text-sm text-success-800">{saved ? 'Saved.' : ''}</span>
        </div>
      </form>
    </section>
  );
}

interface NotesDraft { notes: string }

const notesDraft = (taxReturn: TaxReturnDetail): NotesDraft => ({ notes: taxReturn.notes ?? '' });

/** The return's details, with Preparer, Reviewer and team notes editable right in place. */
export function TaxReturnFacts({ taxReturn, people = [], onSaved }: {
  taxReturn: TaxReturnDetail;
  people?: TaxPersonReference[];
  onSaved?: (saved: TaxReturnDetail) => void;
}): ReactElement {
  const context = useTaxPractice();
  const { draft, edit, settle } = useReturnDraft(taxReturn, notesDraft);
  const [teamBusy, runTeam] = useSingleFlight();
  const [teamSaved, setTeamSaved] = useState<string>();
  const [teamFailure, setTeamFailure] = useState<string>();
  const [notesBusy, runNotes] = useSingleFlight();
  const [notesSaved, setNotesSaved] = useState(false);
  const [notesFailure, setNotesFailure] = useState<string>();

  async function savePerson(field: 'assigned_to_id' | 'reviewed_by_id', rawValue: string): Promise<void> {
    await runTeam(async () => {
      setTeamFailure(undefined);
      setTeamSaved(undefined);
      try {
        const next = await taxPracticeApi.updateReturn(taxReturn.id, { [field]: rawValue ? Number(rawValue) : null });
        onSaved?.(next);
        setTeamSaved(field === 'assigned_to_id' ? 'Preparer updated.' : 'Reviewer updated.');
      } catch (error) {
        setTeamFailure(`${validationMessage(error, 'That assignment couldn’t be saved.')} Nothing was changed.`);
      }
    });
  }

  async function saveNotes(event: FormEvent): Promise<void> {
    event.preventDefault();
    await runNotes(async () => {
      setNotesFailure(undefined);
      setNotesSaved(false);
      try {
        const next = await taxPracticeApi.updateReturn(taxReturn.id, { notes: draft.notes.trim() || null });
        settle();
        onSaved?.(next);
        setNotesSaved(true);
      } catch (error) {
        setNotesFailure(`${validationMessage(error, 'Notes couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  return (
    <section aria-labelledby="tax-return-facts-title" className={card}>
      <h2 id="tax-return-facts-title" className="text-base font-bold text-neutral-950">Details &amp; team</h2>
      <dl className="mt-4 grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
        <DetailItem label="Agency" value={JURISDICTION_LABELS[taxReturn.jurisdiction] ?? 'Agency'} />
        <DetailItem label="Form" value={taxReturn.form_type && taxReturn.form_type !== 'general' ? taxReturn.form_type : 'Not set'} />
        <DetailItem label="Due" value={guamDueLabel(taxReturn.due_on)} />
        <DetailItem label="Received" value={taxReturn.received_at ? formatGuamDate(taxReturn.received_at) : 'Not recorded'} />
        <DetailItem label="Outcome" value={taxReturn.tax_outcome_status && taxReturn.tax_outcome_status !== 'unknown'
          ? `${OUTCOME_LABELS[taxReturn.tax_outcome_status]}${taxReturn.tax_outcome_amount_cents ? ` · ${formatCents(taxReturn.tax_outcome_amount_cents)}` : ''}`
          : 'Not known yet'} />
        <DetailItem label="Balance due" value={formatCents(billOf(taxReturn).balance_cents)} />
      </dl>

      <div className="mt-5 border-t border-neutral-200 pt-4">
        <div className="grid gap-3 sm:grid-cols-2">
          <PersonSelect
            label="Preparer"
            value={taxReturn.assigned_to?.id ? String(taxReturn.assigned_to.id) : ''}
            current={taxReturn.assigned_to}
            people={people}
            userId={context.user_id}
            disabled={teamBusy}
            onChange={(value) => { void savePerson('assigned_to_id', value); }}
          />
          <PersonSelect
            label="Reviewer"
            value={taxReturn.reviewed_by?.id ? String(taxReturn.reviewed_by.id) : ''}
            current={taxReturn.reviewed_by}
            people={people}
            userId={context.user_id}
            disabled={teamBusy}
            onChange={(value) => { void savePerson('reviewed_by_id', value); }}
          />
        </div>
        <div className="mt-2 space-y-2" aria-live="polite">
          {teamFailure && <Alert tone="error">{teamFailure}</Alert>}
          {teamSaved && <p role="status" className="text-sm text-success-800">{teamSaved}</p>}
        </div>
      </div>

      <form noValidate onSubmit={(event) => { void saveNotes(event); }} className="mt-5 space-y-3 border-t border-neutral-200 pt-4">
        <div className="space-y-1.5">
          <label htmlFor={`tax-team-notes-${taxReturn.id}`} className={FIELD_LABEL}>Notes for your team</label>
          <Textarea
            id={`tax-team-notes-${taxReturn.id}`}
            rows={3}
            placeholder="Add hand-off notes or reminders for your team"
            value={draft.notes}
            onChange={(event) => { edit({ notes: event.target.value }); setNotesSaved(false); }}
          />
        </div>
        {notesFailure && <Alert tone="error">{notesFailure}</Alert>}
        <div className="flex items-center gap-3">
          <Button type="submit" variant="outline" loading={notesBusy}>Save notes</Button>
          <span role="status" className="min-h-5 text-sm text-success-800">{notesSaved ? 'Saved.' : ''}</span>
        </div>
      </form>
    </section>
  );
}
