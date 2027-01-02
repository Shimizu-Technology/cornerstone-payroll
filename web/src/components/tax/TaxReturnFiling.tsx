import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { CornerUpLeft } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import {
  centsToDollarsInput, FILED_STATUSES, formatCents, guamDayOf, guamDayStart, guamToday, isWaitingForApproval, OUTCOME_LABELS,
  parseDollarsToCents, RETURN_FILING_STATUS_LABELS, SIGNATURE_STATUS_LABELS, signatureComplete, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import {
  taxPracticeApi, type TaxOutcomeStatus, type TaxReturnDetail, type TaxReturnFilingStatus, type TaxReturnInput, type TaxReturnMoveFacts,
  type TaxSignatureStatus, type TaxWorkflowStage,
} from '@/services/tax-practice';
import { FactRow, ReturnCard } from './ReturnCard';
import { ConfirmDialog, TaxDialog } from './TaxFormParts';
import { refusalFrom, useJoinedMove, wasRefused, type JoinedRefusal } from './useJoinedMove';
import { useReturnDraft } from './useReturnDraft';
import { useSingleFlight } from './useSingleFlight';

const isLetter = (taxReturn: TaxReturnDetail) => taxReturn.return_type === 'notice';
const isFiled = (status: TaxReturnFilingStatus) => FILED_STATUSES.includes(status);

interface FilingDraft { signature: TaxSignatureStatus; filing: TaxReturnFilingStatus; filedOn: string; drt: string; irs: string }

/** Opened to record a filing that isn't recorded yet, it starts on the one agency the return goes to, if there is one. */
function suggestedFiling(taxReturn: TaxReturnDetail): TaxReturnFilingStatus | undefined {
  if (taxReturn.notice_routing?.letter?.agency === 'ssa') return undefined;
  return taxReturn.jurisdiction === 'guam' ? 'filed_drt' : taxReturn.jurisdiction === 'federal' ? 'filed_irs' : undefined;
}

const filingDraft = (taxReturn: TaxReturnDetail): FilingDraft => ({
  signature: taxReturn.signature_status ?? 'not_needed', filing: taxReturn.filing_status ?? 'not_filed',
  filedOn: taxReturn.filed_at ? guamDayOf(taxReturn.filed_at) : guamToday(),
  drt: taxReturn.drt_confirmation ?? '', irs: taxReturn.irs_confirmation ?? '',
});

interface DialogProps { taxReturn: TaxReturnDetail; onSaved: (saved: TaxReturnDetail, message: string) => void; onClose: () => void }

interface FilingDialogProps extends DialogProps {
  onLatest: (latest: TaxReturnDetail) => void;
  /** The stages read earlier are out of date. */
  onStagesOld?: () => void;
  onSendForReview?: () => void;
}

/** A refusal in the server's words, with what puts it right. */
function FilingRefusal({ refusal, onSignature, onSendForReview }: {
  refusal: JoinedRefusal; onSignature: (signature: TaxSignatureStatus) => void; onSendForReview?: () => void;
}): ReactElement {
  return (
    <Alert tone="error" className="space-y-3">
      <p>{refusal.text}{refusal.refused && ' Nothing was saved.'}</p>
      {refusal.reason === 'signature' && (
        <div className="flex flex-col gap-2 sm:flex-row">
          <Button type="button" variant="outline" onClick={() => onSignature('signed')}>Mark as signed</Button>
          <Button type="button" variant="ghost" onClick={() => onSignature('waived')}>Signature not needed</Button>
        </div>
      )}
      {refusal.reason === 'review' && onSendForReview && <Button type="button" variant="outline" onClick={onSendForReview}>Send for review</Button>}
    </Alert>
  );
}

function SignatureSelect({ value, onChange }: { value: TaxSignatureStatus; onChange: (value: TaxSignatureStatus) => void }): ReactElement {
  return (
    <Select label="Taxpayer’s signature" value={value} onChange={(event) => onChange(event.target.value as TaxSignatureStatus)}>
      {(Object.keys(SIGNATURE_STATUS_LABELS) as TaxSignatureStatus[]).map((status) => <option key={status} value={status}>{SIGNATURE_STATUS_LABELS[status]}</option>)}
    </Select>
  );
}

const PICKUP_NAME = 'Ready for Pickup';
/** How a filing is recorded; a rejection is set under Change. */
const WHERE_FILED: TaxReturnFilingStatus[] = FILED_STATUSES.filter((status) => status !== 'rejected');

interface RecordDraft { signature: TaxSignatureStatus; filing: TaxReturnFilingStatus | ''; filedOn: string; drt: string; irs: string }

/** A filing not recorded yet, or the one after a rejection, which happened on its own day. */
const recordDraft = (taxReturn: TaxReturnDetail): RecordDraft => {
  const filed = WHERE_FILED.includes(taxReturn.filing_status ?? 'not_filed');
  return {
    signature: taxReturn.signature_status ?? 'not_needed',
    filing: filed ? taxReturn.filing_status! : suggestedFiling(taxReturn) ?? '',
    filedOn: filed && taxReturn.filed_at ? guamDayOf(taxReturn.filed_at) : guamToday(),
    drt: taxReturn.drt_confirmation ?? '', irs: taxReturn.irs_confirmation ?? '',
  };
};

/**
 * "We filed it": where, when and the agencies' numbers, saved together with
 * the move to the firm's next stage. Recording it without moving stays
 * possible, and nothing is saved halfway.
 */
export function RecordFilingDialog({ taxReturn, stage: wanted, onSaved, onLatest, onStagesOld, onSendForReview, onClose }: FilingDialogProps & {
  /** The firm's own next stage, when there is one ahead. */
  stage?: TaxWorkflowStage;
}): ReactElement {
  const { draft, edit, settle } = useReturnDraft(taxReturn, recordDraft);
  const [saving, setSaving] = useState<'move' | 'stay'>();
  const [busy, run] = useSingleFlight();
  const [problems, setProblems] = useState<{ filing?: string; filedOn?: string }>({});
  const [refusal, setRefusal] = useState<JoinedRefusal>();
  const { stage, email, save } = useJoinedMove({ taxReturn, stage: wanted, busy, onLatest, onStagesOld });
  const change = (changes: Partial<RecordDraft>) => { setProblems({}); edit(changes); };
  const signed = signatureComplete(taxReturn.signature_status);

  function submit(move: boolean): void {
    const found = {
      filing: draft.filing ? undefined : 'Choose how it was filed.',
      filedOn: !draft.filedOn || draft.filedOn > guamToday() ? 'Choose the day it was filed, today or earlier.' : undefined,
    };
    setProblems(found);
    if (!draft.filing || found.filedOn) return;
    const facts: TaxReturnMoveFacts = {
      filing_status: draft.filing, drt_confirmation: draft.drt.trim() || null, irs_confirmation: draft.irs.trim() || null,
      ...(draft.filedOn === (taxReturn.filed_at ? guamDayOf(taxReturn.filed_at) : '') ? {} : { filed_at: guamDayStart(draft.filedOn) }),
      ...(!signed && signatureComplete(draft.signature) ? { signature_status: draft.signature } : {}),
    };
    setSaving(move ? 'move' : 'stay');
    void run(async () => {
      setRefusal(undefined);
      const result = await save(facts, move);
      if (wasRefused(result)) return setRefusal(result);
      settle();
      onSaved(result.saved, ['Filing recorded.', ...result.notes].join(' '));
      return undefined;
    });
  }

  return (
    <TaxDialog
      wide={stage !== undefined}
      open
      busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title="Record the filing"
      description="File from your tax software first. This records it here and sends nothing to the IRS or Guam DRT."
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
        {stage && <Button type="button" variant="outline" disabled={busy} loading={busy && saving === 'stay'} onClick={() => submit(false)}>Save without moving</Button>}
        <Button type="submit" wrap form="tax-filing-form" disabled={busy || !email.ready} loading={busy && saving !== 'stay'}>
          {!stage ? 'Save the filing' : stage.platform_default_key === 'ready_for_pickup' && stage.name === PICKUP_NAME ? 'Save and mark ready for pickup' : `Save and move to ${stage.name}`}
        </Button>
      </>}
    >
      <form id="tax-filing-form" noValidate onSubmit={(event) => { event.preventDefault(); submit(true); }} className="space-y-4">
        {refusal && <FilingRefusal refusal={refusal} onSendForReview={onSendForReview} onSignature={(signature) => { change({ signature }); setRefusal(undefined); }} />}
        <div className="grid gap-3 sm:grid-cols-2">
          {!signed && <SignatureSelect value={draft.signature} onChange={(signature) => change({ signature })} />}
          <Select label="Where it was filed" value={draft.filing} error={problems.filing} onChange={(event) => change({ filing: event.target.value as TaxReturnFilingStatus })}>
            <option value="" disabled>Choose</option>
            {WHERE_FILED.map((value) => <option key={value} value={value}>{RETURN_FILING_STATUS_LABELS[value]}</option>)}
          </Select>
          <Input label="Filed on" type="date" max={guamToday()} value={draft.filedOn} error={problems.filedOn} onChange={(event) => change({ filedOn: event.target.value })} />
          <Input label="Guam DRT confirmation number (optional)" autoComplete="off" value={draft.drt} onChange={(event) => change({ drt: event.target.value })} />
          <Input label="IRS confirmation number (optional)" autoComplete="off" value={draft.irs} onChange={(event) => change({ irs: event.target.value })} />
        </div>
        {!signed && !signatureComplete(draft.signature) && <p className="text-sm text-warning-900">To record it as filed, set the signature to Signed or Waived too.</p>}
        {email.notice}
      </form>
    </TaxDialog>
  );
}

/**
 * Looking over or correcting the signature, filing status, day and numbers of
 * a return, or a letter's answer. It changes only what it says. The server
 * decides whether it can be filed; a refusal stays here in its own words.
 */
export function FilingDialog({ taxReturn, recording = false, onSaved, onLatest, onClose, onSendForReview }: FilingDialogProps & {
  /** Opened to record a letter's answer, not to look over or correct what's there. */
  recording?: boolean;
}): ReactElement {
  const letter = isLetter(taxReturn);
  const { draft, edit, settle } = useReturnDraft(taxReturn, filingDraft);
  const [busy, run] = useSingleFlight();
  const [problem, setProblem] = useState<string>();
  const [refusal, setRefusal] = useState<JoinedRefusal>();
  // Only as the form opens: after that the choice is the reader's.
  useEffect(() => {
    const suggested = suggestedFiling(taxReturn);
    if (recording && suggested && !isFiled(taxReturn.filing_status ?? 'not_filed')) edit({ filing: suggested });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  const change = (changes: Partial<FilingDraft>) => { setProblem(undefined); edit(changes); };
  const filed = isFiled(draft.filing);
  // A letter's answer needs no signature, and the server files nothing until that is written down.
  const signature = letter && filed && !signatureComplete(draft.signature) ? 'waived' : draft.signature;

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (recording && !filed) return setProblem('Choose how the answer was sent.');
    if (filed && (!draft.filedOn || draft.filedOn > guamToday())) return setProblem(`Choose the day it was ${letter ? 'sent' : 'filed'}, today or earlier.`);
    const input: TaxReturnInput = {
      signature_status: signature, filing_status: draft.filing, drt_confirmation: draft.drt.trim() || null, irs_confirmation: draft.irs.trim() || null,
    };
    if (filed && draft.filedOn !== (taxReturn.filed_at ? guamDayOf(taxReturn.filed_at) : '')) input.filed_at = guamDayStart(draft.filedOn);
    // Taking a filing back takes its date with it, or the return would still count as filed.
    if (!filed && taxReturn.filed_at) input.filed_at = null;
    void run(async () => {
      setRefusal(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, input);
        settle();
        onSaved(saved, letter ? 'Answer saved.' : 'Signature and filing saved.');
      } catch (error) {
        setRefusal(refusalFrom(error, onLatest));
      }
    });
    return undefined;
  }

  return (
    <TaxDialog
      open
      busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title={letter ? 'Mark as answered' : 'Signature and filing'}
      description={letter ? 'How the letter was answered, and when. This sends nothing to anyone.'
        : 'File from your tax software first. This only records it here. A return can be recorded as filed once the taxpayer’s signature is marked Signed or Waived.'}
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
        <Button type="submit" form="tax-filing-form" loading={busy}>{letter ? 'Save the answer' : 'Save filing details'}</Button>
      </>}
    >
      <form id="tax-filing-form" noValidate onSubmit={submit} className="space-y-4">
        {refusal && <FilingRefusal refusal={refusal} onSendForReview={onSendForReview} onSignature={(next) => { change({ signature: next }); setRefusal(undefined); }} />}
        <div className="grid gap-3 sm:grid-cols-2">
          {!letter && <SignatureSelect value={draft.signature} onChange={(next) => change({ signature: next })} />}
          <Select label={letter ? 'How it was sent' : 'Filing'} value={draft.filing} onChange={(event) => change({ filing: event.target.value as TaxReturnFilingStatus })}>
            {(Object.keys(RETURN_FILING_STATUS_LABELS) as TaxReturnFilingStatus[]).map((value) => <option key={value} value={value}>{RETURN_FILING_STATUS_LABELS[value]}</option>)}
          </Select>
          {filed && <Input label={letter ? 'Sent on' : 'Filed on'} type="date" max={guamToday()} value={draft.filedOn} onChange={(event) => change({ filedOn: event.target.value })} />}
          <Input label="Guam DRT confirmation number" autoComplete="off" value={draft.drt} onChange={(event) => change({ drt: event.target.value })} />
          <Input label="IRS confirmation number" autoComplete="off" value={draft.irs} onChange={(event) => change({ irs: event.target.value })} />
        </div>
        {filed && !signatureComplete(signature) && <p className="text-sm text-warning-900">To record it as filed, set the signature to Signed or Waived too.</p>}
        {problem && <Alert tone="error">{problem}</Alert>}
      </form>
    </TaxDialog>
  );
}

interface OutcomeDraft { status: TaxOutcomeStatus; amount: string; notes: string }

const outcomeDraft = (taxReturn: TaxReturnDetail): OutcomeDraft => ({
  status: taxReturn.tax_outcome_status ?? 'unknown', amount: centsToDollarsInput(taxReturn.tax_outcome_amount_cents),
  notes: taxReturn.tax_outcome_notes ?? '',
});

/** Refund, tax due or no balance, with the amount. */
function OutcomeDialog({ taxReturn, onSaved, onClose }: DialogProps): ReactElement {
  const { draft, edit, settle } = useReturnDraft(taxReturn, outcomeDraft);
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [amountError, setAmountError] = useState<string>();
  const withAmount = draft.status === 'refund' || draft.status === 'tax_due';

  function submit(event: FormEvent): void {
    event.preventDefault();
    const cents = withAmount ? parseDollarsToCents(draft.amount) : 0;
    setAmountError(cents === null ? 'Enter an amount like 1,250.00.' : undefined);
    if (cents === null) return;
    void run(async () => {
      setFailure(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, {
          tax_outcome_status: draft.status, tax_outcome_amount_cents: cents, tax_outcome_notes: draft.notes.trim() || null,
        });
        settle();
        onSaved(saved, 'Refund or amount due saved.');
      } catch (error) {
        setFailure(`${validationMessage(error, 'The refund or amount due couldn’t be saved.').replace(/([^.!?])$/, '$1.')} Nothing was saved.`);
      }
    });
  }

  return (
    <TaxDialog
      open
      busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title="Refund or amount due"
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
        <Button type="submit" form="tax-outcome-form" loading={busy}>Save</Button>
      </>}
    >
      <form id="tax-outcome-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Result" value={draft.status} onChange={(event) => edit({ status: event.target.value as TaxOutcomeStatus })}>
            {(Object.keys(OUTCOME_LABELS) as TaxOutcomeStatus[]).map((value) => <option key={value} value={value}>{OUTCOME_LABELS[value]}</option>)}
          </Select>
          {withAmount && (
            <Input label={draft.status === 'refund' ? 'Refund amount ($)' : 'Amount due ($)'} inputMode="decimal" value={draft.amount} error={amountError} onChange={(event) => edit({ amount: event.target.value })} />
          )}
        </div>
        <div className="space-y-1.5">
          <label htmlFor="tax-outcome-notes" className={FIELD_LABEL}>Notes (optional)</label>
          <Textarea id="tax-outcome-notes" rows={2} value={draft.notes} onChange={(event) => edit({ notes: event.target.value })} />
        </div>
      </form>
    </TaxDialog>
  );
}

/** Recording that no signature is needed is a decision, so it is confirmed once. It goes on to be filed in the same save. */
export function WaiveSignatureDialog({ taxReturn, stage: wanted, onSaved, onLatest, onStagesOld, onSendForReview, onClose }: FilingDialogProps & {
  /** Where the return goes from here, when there is a stage ahead for it. */
  stage?: TaxWorkflowStage;
}): ReactElement {
  const [busy, run] = useSingleFlight();
  const [refusal, setRefusal] = useState<JoinedRefusal>();
  const { stage, unreviewed, email, save } = useJoinedMove({ taxReturn, stage: wanted, busy, onLatest, onStagesOld });
  return (
    <ConfirmDialog
      open
      title="Signature not needed?"
      description={unreviewed
        ? `The return can be filed without the client’s signature. Nobody has reviewed it yet, so it can’t move to ${wanted?.name} until it’s approved.`
        : 'The return can be filed without the client’s signature. The change shows in its history.'}
      confirmLabel={stage ? `Save and move to ${stage.name}` : 'Signature not needed'}
      busy={busy}
      waiting={!email.ready}
      onCancel={onClose}
      onConfirm={() => {
        void run(async () => {
          setRefusal(undefined);
          const result = await save({ signature_status: 'waived' });
          if (wasRefused(result)) setRefusal(result);
          else onSaved(result.saved, ['Marked as not needing a signature.', ...result.notes].join(' '));
        });
      }}
    >
      {email.notice}
      {refusal && (
        <Alert tone="error" className="space-y-3">
          <p>{refusal.text}{refusal.refused && ' Nothing was saved.'}</p>
          {refusal.reason === 'review' && onSendForReview && <Button type="button" variant="outline" onClick={onSendForReview}>Send for review</Button>}
        </Alert>
      )}
    </ConfirmDialog>
  );
}

const SIGNATURE_WORDS: Record<TaxSignatureStatus, string> = { not_needed: 'Not yet', requested: 'Asked for', signed: 'Signed', waived: 'Not needed' };

interface CardProps {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail, message: string) => void;
  onEditFiling: () => void;
  onSendBack: () => void;
}

/** Who checked it, whether it's signed, how it was filed and what came of it. A letter has only its answer. */
export function TaxReturnFiling({ taxReturn, onSaved, onEditFiling, onSendBack }: CardProps): ReactElement {
  const [editingOutcome, setEditingOutcome] = useState(false);
  const letter = isLetter(taxReturn);
  const { review } = taxReturn;
  const filing = taxReturn.filing_status ?? 'not_filed';
  const signature = taxReturn.signature_status ?? 'not_needed';
  const outcome = taxReturn.tax_outcome_status ?? 'unknown';
  const reviewed = review?.approved_by ? `${review.approved_by}${review.approved_at ? `, ${formatGuamDate(review.approved_at)}` : ''}`
    : review?.before_rule ? 'Before the review rule' : 'Not yet';
  // While it waits for approval, the next step has this button.
  const canSendBack = !letter && review?.can_send_back && !isWaitingForApproval(taxReturn);

  return (
    <ReturnCard part="filing" title={letter ? 'Answer' : 'Review, signature, filing'}
      actions={<Button type="button" variant="outline" size="sm" aria-label={letter ? 'Change the answer' : 'Change signature or filing'} onClick={onEditFiling}>Change</Button>}
    >
      <dl className="mt-1">
        {!letter && <FactRow label="Reviewed">{reviewed}</FactRow>}
        {!letter && <FactRow label="Signed form">{signature === 'signed' && taxReturn.signed_at ? `Signed ${formatGuamDate(taxReturn.signed_at)}` : SIGNATURE_WORDS[signature]}</FactRow>}
        <FactRow label={letter ? 'Sent' : 'Filed'}>
          {isFiled(filing) || filing === 'ready_to_file' ? RETURN_FILING_STATUS_LABELS[filing] : 'Not yet'}
          {taxReturn.filed_at ? `, ${formatGuamDate(taxReturn.filed_at)}` : ''}
        </FactRow>
        {taxReturn.drt_confirmation && <FactRow label="DRT number">{taxReturn.drt_confirmation}</FactRow>}
        {taxReturn.irs_confirmation && <FactRow label="IRS number">{taxReturn.irs_confirmation}</FactRow>}
        {outcome !== 'unknown' && (
          <FactRow label="Result">{OUTCOME_LABELS[outcome]}{taxReturn.tax_outcome_amount_cents ? ` ${formatCents(taxReturn.tax_outcome_amount_cents)}` : ''}</FactRow>
        )}
        {taxReturn.tax_outcome_notes && <FactRow label="Notes"><span className="whitespace-pre-line font-normal">{taxReturn.tax_outcome_notes}</span></FactRow>}
      </dl>
      <div className="mt-1 flex flex-wrap gap-2">
        <Button type="button" variant="ghost" size="sm" className="-ml-3" onClick={() => setEditingOutcome(true)}>
          {letter ? (outcome === 'unknown' ? 'Add how it came out' : 'Change how it came out') : outcome === 'unknown' ? 'Add the refund or amount due' : 'Change the refund or amount due'}
        </Button>
        {canSendBack && (
          <Button type="button" variant="ghost" size="sm" onClick={onSendBack}><CornerUpLeft aria-hidden="true" className="mr-1.5 h-4 w-4" />Send back</Button>
        )}
      </div>
      {editingOutcome && (
        <OutcomeDialog taxReturn={taxReturn} onClose={() => setEditingOutcome(false)} onSaved={(saved, message) => { setEditingOutcome(false); onSaved(saved, message); }} />
      )}
    </ReturnCard>
  );
}
