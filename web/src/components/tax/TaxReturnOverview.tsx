import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { ArrowRightLeft, PenLine } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import {
  centsToDollarsInput, errorCode, FILED_STATUSES, formatCents, guamDueLabel, JURISDICTION_LABELS, OUTCOME_LABELS, parseDollarsToCents,
  RETURN_FILING_STATUS_LABELS, SIGNATURE_STATUS_LABELS, signatureComplete, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import {
  taxPracticeApi, type TaxOutcomeStatus, type TaxReturnDetail, type TaxReturnFilingStatus, type TaxSignatureStatus,
  type TaxWorkflowStage,
} from '@/services/tax-practice';
import { DetailItem } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const SIGNATURE_REFUSAL = 'signature_required_before_filing';
const card = 'rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5';

interface PanelProps {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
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
    </Alert>
  );
}

/** Where the return is in the practice's workflow, and moving it on. */
export function TaxReturnStagePanel({ taxReturn, stages, onSaved }: PanelProps & { stages: TaxWorkflowStage[] }): ReactElement {
  const [target, setTarget] = useState('');
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [signatureRefused, setSignatureRefused] = useState(false);
  const [notice, setNotice] = useState<string>();
  const choices = stages.filter((stage) => stage.is_active && stage.id !== taxReturn.stage?.id);
  const targetStage = stages.find((stage) => String(stage.id) === target);
  const needsSignature = Boolean(targetStage?.requires_signature_before_entry && !signatureComplete(taxReturn.signature_status));

  async function move(): Promise<void> {
    if (!targetStage) return;
    await run(async () => {
      setFailure(undefined);
      setSignatureRefused(false);
      setNotice(undefined);
      try {
        const saved = await taxPracticeApi.transitionReturn(taxReturn.id, targetStage.id);
        onSaved(saved);
        setTarget('');
        setNotice(`Moved to ${targetStage.name}.${saved.signature_status === 'requested' && taxReturn.signature_status !== 'requested' ? ' A signature request was recorded.' : ''}`);
      } catch (error) {
        if (errorCode(error) === SIGNATURE_REFUSAL) setSignatureRefused(true);
        else setFailure(`${validationMessage(error, 'The return couldn’t be moved.')} It stayed where it was.`);
      }
    });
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
      <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:items-end">
        <div className="sm:w-80">
          <Select label="Move to" value={target} disabled={busy || choices.length === 0} onChange={(event) => { setTarget(event.target.value); setSignatureRefused(false); setFailure(undefined); }}>
            <option value="">{choices.length === 0 ? 'No other active stage' : 'Choose a stage'}</option>
            {choices.map((stage) => (
              <option key={stage.id} value={stage.id}>{stage.name}{stage.requires_signature_before_entry ? ' (needs signature)' : ''}</option>
            ))}
          </Select>
        </div>
        <Button type="button" disabled={!targetStage} loading={busy} onClick={() => { void move(); }}>
          <ArrowRightLeft aria-hidden="true" className="mr-2 h-4 w-4" />Move return
        </Button>
      </div>
      {needsSignature && !signatureRefused && (
        <p className="mt-2 text-sm text-warning-900">
          {targetStage?.name} needs the taxpayer’s signature marked Signed or Waived first. It’s {SIGNATURE_STATUS_LABELS[taxReturn.signature_status ?? 'not_needed'].toLowerCase()} now.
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

/** Signature, filing status and the agencies' confirmation numbers. */
export function TaxReturnFilingPanel({ taxReturn, onSaved }: PanelProps): ReactElement {
  const [signature, setSignature] = useState<TaxSignatureStatus>(taxReturn.signature_status ?? 'not_needed');
  const [filing, setFiling] = useState<TaxReturnFilingStatus>(taxReturn.filing_status ?? 'not_filed');
  const [drt, setDrt] = useState(taxReturn.drt_confirmation ?? '');
  const [irs, setIrs] = useState(taxReturn.irs_confirmation ?? '');
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [signatureRefused, setSignatureRefused] = useState(false);
  const [saved, setSavedNote] = useState(false);

  useEffect(() => {
    setSignature(taxReturn.signature_status ?? 'not_needed');
    setFiling(taxReturn.filing_status ?? 'not_filed');
    setDrt(taxReturn.drt_confirmation ?? '');
    setIrs(taxReturn.irs_confirmation ?? '');
  }, [taxReturn]);

  const filedChoice = FILED_STATUSES.includes(filing);
  const needsSignature = filedChoice && !signatureComplete(signature);

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    await run(async () => {
      setFailure(undefined);
      setSignatureRefused(false);
      setSavedNote(false);
      try {
        onSaved(await taxPracticeApi.updateReturn(taxReturn.id, {
          signature_status: signature, filing_status: filing, drt_confirmation: drt.trim() || null, irs_confirmation: irs.trim() || null,
        }));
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
          <Select label="Taxpayer’s signature" value={signature} onChange={(event) => { setSignature(event.target.value as TaxSignatureStatus); setSavedNote(false); }}>
            {(Object.keys(SIGNATURE_STATUS_LABELS) as TaxSignatureStatus[]).map((value) => <option key={value} value={value}>{SIGNATURE_STATUS_LABELS[value]}</option>)}
          </Select>
          <Select label="Filing" value={filing} onChange={(event) => { setFiling(event.target.value as TaxReturnFilingStatus); setSavedNote(false); }}>
            {(Object.keys(RETURN_FILING_STATUS_LABELS) as TaxReturnFilingStatus[]).map((value) => <option key={value} value={value}>{RETURN_FILING_STATUS_LABELS[value]}</option>)}
          </Select>
          <Input label="Guam DRT confirmation number" autoComplete="off" value={drt} onChange={(event) => { setDrt(event.target.value); setSavedNote(false); }} />
          <Input label="IRS confirmation number" autoComplete="off" value={irs} onChange={(event) => { setIrs(event.target.value); setSavedNote(false); }} />
        </div>
        {needsSignature && !signatureRefused && (
          <p className="text-sm text-warning-900">To record it as filed, set the signature to Signed or Waived too.</p>
        )}
        <div className="space-y-3" aria-live="polite">
          {signatureRefused && (
            <SignatureNeeded status={signature} busy={busy} onMark={(status) => { setSignature(status); setSignatureRefused(false); }} />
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

/** Refund, tax due or no balance, with the amount. */
export function TaxReturnOutcomePanel({ taxReturn, onSaved }: PanelProps): ReactElement {
  const [status, setStatus] = useState<TaxOutcomeStatus>(taxReturn.tax_outcome_status ?? 'unknown');
  const [amount, setAmount] = useState(centsToDollarsInput(taxReturn.tax_outcome_amount_cents));
  const [notes, setNotes] = useState(taxReturn.tax_outcome_notes ?? '');
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [amountError, setAmountError] = useState<string>();
  const [saved, setSavedNote] = useState(false);
  const withAmount = status === 'refund' || status === 'tax_due';

  useEffect(() => {
    setStatus(taxReturn.tax_outcome_status ?? 'unknown');
    setAmount(centsToDollarsInput(taxReturn.tax_outcome_amount_cents));
    setNotes(taxReturn.tax_outcome_notes ?? '');
  }, [taxReturn]);

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    const cents = withAmount ? parseDollarsToCents(amount) : 0;
    if (cents === null) {
      setAmountError('Enter an amount like 1,250.00.');
      return;
    }
    setAmountError(undefined);
    await run(async () => {
      setFailure(undefined);
      setSavedNote(false);
      try {
        onSaved(await taxPracticeApi.updateReturn(taxReturn.id, {
          tax_outcome_status: status, tax_outcome_amount_cents: cents, tax_outcome_notes: notes.trim() || null,
        }));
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
          <Select label="Result" value={status} onChange={(event) => { setStatus(event.target.value as TaxOutcomeStatus); setSavedNote(false); }}>
            {(Object.keys(OUTCOME_LABELS) as TaxOutcomeStatus[]).map((value) => <option key={value} value={value}>{OUTCOME_LABELS[value]}</option>)}
          </Select>
          {withAmount && (
            <Input label={status === 'refund' ? 'Refund amount ($)' : 'Amount due ($)'} inputMode="decimal" value={amount} error={amountError} onChange={(event) => { setAmount(event.target.value); setSavedNote(false); }} />
          )}
        </div>
        <div className="space-y-1.5">
          <label htmlFor={`tax-outcome-notes-${taxReturn.id}`} className={FIELD_LABEL}>Notes (optional)</label>
          <Textarea id={`tax-outcome-notes-${taxReturn.id}`} rows={2} value={notes} onChange={(event) => { setNotes(event.target.value); setSavedNote(false); }} />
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

/** The return's other details, read-only; "Edit details" changes them. */
export function TaxReturnFacts({ taxReturn }: { taxReturn: TaxReturnDetail }): ReactElement {
  return (
    <section aria-labelledby="tax-return-facts-title" className={card}>
      <h2 id="tax-return-facts-title" className="text-base font-bold text-neutral-950">Details</h2>
      <dl className="mt-4 grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
        <DetailItem label="Agency" value={JURISDICTION_LABELS[taxReturn.jurisdiction] ?? 'Agency'} />
        <DetailItem label="Form" value={taxReturn.form_type && taxReturn.form_type !== 'general' ? taxReturn.form_type : 'Not set'} />
        <DetailItem label="Due" value={guamDueLabel(taxReturn.due_on)} />
        <DetailItem label="Preparer" value={taxReturn.assigned_to?.name ?? 'Nobody yet'} />
        <DetailItem label="Reviewer" value={taxReturn.reviewed_by?.name ?? 'Nobody yet'} />
        <DetailItem label="Received" value={taxReturn.received_at ? formatGuamDate(taxReturn.received_at) : 'Not recorded'} />
        <DetailItem label="Outcome" value={taxReturn.tax_outcome_status && taxReturn.tax_outcome_status !== 'unknown'
          ? `${OUTCOME_LABELS[taxReturn.tax_outcome_status]}${taxReturn.tax_outcome_amount_cents ? ` · ${formatCents(taxReturn.tax_outcome_amount_cents)}` : ''}`
          : 'Not known yet'} />
        <DetailItem label="Balance due" value={formatCents(taxReturn.balance_due_cents)} />
      </dl>
      {taxReturn.notes && (
        <div className="mt-4 rounded-xl bg-neutral-50 p-3">
          <p className="text-xs font-semibold text-neutral-600">Notes for your team</p>
          <p className="mt-1 whitespace-pre-line text-sm text-neutral-900">{taxReturn.notes}</p>
        </div>
      )}
    </section>
  );
}
