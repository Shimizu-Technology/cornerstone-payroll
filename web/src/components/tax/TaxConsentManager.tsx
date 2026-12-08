import { useCallback, useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { FileSignature, Plus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import {
  CONSENT_PURPOSES, COPY_DELIVERY_LABELS, DOCUMENT_CATEGORY_LABELS, errorCode, guamDayStart, guamToday, RETURN_TYPE_LABELS,
  validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import {
  taxPracticeApi, type TaxConsent, type TaxConsentKind, type TaxConsentPurpose, type TaxCopyDeliveryChannel, type TaxDocument,
  type TaxReturnSummary,
} from '@/services/tax-practice';
import { CheckboxRow, ConfirmDialog, FieldGroup, Segmented, TaxDialog } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const KIND_LABELS: Record<TaxConsentKind, { label: string; detail: string }> = {
  use: { label: 'Use consent', detail: 'Lets your practice use the taxpayer’s information for something other than preparing their return.' },
  disclosure: { label: 'Disclosure consent', detail: 'Lets your practice share the taxpayer’s information with someone outside the practice.' },
};

const STATUS: Record<TaxConsent['status'], { label: string; variant: 'success' | 'warning' | 'default' }> = {
  active: { label: 'Active', variant: 'success' },
  expired: { label: 'Expired', variant: 'warning' },
  revoked: { label: 'Revoked', variant: 'default' },
};

const MAX_RETURNS_FOR_EVIDENCE = 25;
/** Purposes a consent covers for one return when there's a return to scope it to. */
type Scope = 'return' | 'year' | 'client';

async function sha256Hex(text: string): Promise<string> {
  const bytes = new TextEncoder().encode(text);
  const digest = await globalThis.crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

interface EvidenceOption { document: TaxDocument; label: string }

/** Clean, undeleted files in the client's vault, across their returns, that can back a staff-entered consent. */
async function loadEvidence(clientId: number, signal: AbortSignal): Promise<EvidenceOption[]> {
  const { returns } = await taxPracticeApi.listClientReturns(clientId, signal);
  const pages = await Promise.all(returns.slice(0, MAX_RETURNS_FOR_EVIDENCE).map(async (item: TaxReturnSummary) => {
    const page = await taxPracticeApi.listDocuments(item.id, { per_page: 100 }, signal);
    return page.documents.filter((document) => document.downloadable).map((document) => ({
      document,
      label: `${document.filename} · ${DOCUMENT_CATEGORY_LABELS[document.category] ?? 'Document'} · ${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'return'}`,
    }));
  }));
  return pages.flat();
}

function scopeLabel(consent: TaxConsent, returnId?: number): string {
  if (CONSENT_PURPOSES[consent.purpose_key]?.clientWide) return 'Whole client';
  if (consent.tax_return_id) return consent.tax_return_id === returnId ? 'This return' : 'One return';
  if (consent.tax_year) return `Tax year ${consent.tax_year}`;
  return 'All of the client’s returns';
}

/** Whether a consent's scope reaches the open return: the whole client, this return, its tax year, or every year. */
function coversReturn(consent: TaxConsent, returnId: number, returnYear?: number): boolean {
  if (CONSENT_PURPOSES[consent.purpose_key]?.clientWide) return true;
  if (consent.tax_return_id) return consent.tax_return_id === returnId;
  if (consent.tax_year) return consent.tax_year === returnYear;
  return true;
}

interface ConsentForm {
  kind: TaxConsentKind;
  purpose: TaxConsentPurpose;
  scope: Scope;
  taxYear: string;
  recipient: string;
  signer: string;
  signedOn: string;
  customExpiry: boolean;
  expiresOn: string;
  copyOn: string;
  copyChannel: TaxCopyDeliveryChannel;
  version: string;
  wording: string;
  evidenceId: string;
}

function emptyForm(purpose: TaxConsentPurpose | undefined, returnId: number | undefined): ConsentForm {
  const chosen = purpose ?? 'advisory_cross_service';
  const today = guamToday();
  return {
    kind: CONSENT_PURPOSES[chosen].kind, purpose: chosen, scope: returnId ? 'return' : 'client', taxYear: '', recipient: '', signer: '',
    signedOn: today, customExpiry: false, expiresOn: '', copyOn: today, copyChannel: 'in_person', version: '', wording: '', evidenceId: '',
  };
}

/** A refused consent, in plain English. */
function consentProblem(error: unknown, kind: TaxConsentKind): string {
  switch (errorCode(error)) {
    case 'tax_consent_evidence_kind_conflict':
      return `That signed copy already backs a ${kind === 'use' ? 'Disclosure' : 'Use'} consent. Federal rules keep Use and Disclosure consents on separate signed forms, so choose the signed copy of this ${kind === 'use' ? 'Use' : 'Disclosure'} consent instead.`;
    case 'tax_consent_signature_evidence_required':
    case 'tax_consent_signature_evidence_invalid':
      return 'Choose the taxpayer’s signed copy from this client’s documents. It must have passed the virus scan and not been deleted.';
    case 'tax_consent_combined_refused':
      return 'Use and Disclosure consents are separate records. Record each one on its own.';
    default:
      return `${validationMessage(error, 'The consent couldn’t be recorded.')} Nothing was recorded.`;
  }
}

interface RecordDialogProps {
  open: boolean;
  clientId: number;
  returnId?: number;
  returnYear?: number;
  purpose?: TaxConsentPurpose;
  onClose: () => void;
  onRecorded: (consent: TaxConsent) => void;
}

function RecordConsentDialog({ open, clientId, returnId, returnYear, purpose, onClose, onRecorded }: RecordDialogProps): ReactElement {
  const [form, setForm] = useState<ConsentForm>(() => emptyForm(purpose, returnId));
  const [evidence, setEvidence] = useState<EvidenceOption[]>();
  const [evidenceFailed, setEvidenceFailed] = useState(false);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    if (!open) return;
    setForm({ ...emptyForm(purpose, returnId), taxYear: returnYear ? String(returnYear) : '' });
    setErrors({});
    setFailure(undefined);
    setEvidence(undefined);
    setEvidenceFailed(false);
    const controller = new AbortController();
    loadEvidence(clientId, controller.signal)
      .then((options) => { if (!controller.signal.aborted) setEvidence(options); })
      .catch(() => { if (!controller.signal.aborted) setEvidenceFailed(true); });
    return () => controller.abort();
  }, [open, clientId, purpose, returnId, returnYear]);

  const update = (changes: Partial<ConsentForm>) => {
    setForm((current) => {
      const next = { ...current, ...changes };
      // Each purpose has exactly one kind; changing the kind picks that kind's first purpose.
      if (changes.kind && CONSENT_PURPOSES[next.purpose].kind !== changes.kind) {
        next.purpose = (Object.keys(CONSENT_PURPOSES) as TaxConsentPurpose[]).find((key) => CONSENT_PURPOSES[key].kind === changes.kind) ?? next.purpose;
      }
      return next;
    });
    setErrors((current) => {
      const next = { ...current };
      Object.keys(changes).forEach((key) => { delete next[key]; });
      return next;
    });
  };

  const purposeInfo = CONSENT_PURPOSES[form.purpose];
  const purposes = (Object.keys(CONSENT_PURPOSES) as TaxConsentPurpose[]).filter((key) => CONSENT_PURPOSES[key].kind === form.kind);

  function submit(event: FormEvent): void {
    event.preventDefault();
    const found: Record<string, string> = {};
    if (form.kind === 'disclosure' && !form.recipient.trim()) found.recipient = 'Name who the information goes to.';
    if (!form.signer.trim()) found.signer = 'Enter the name of the taxpayer who signed.';
    if (!form.signedOn || form.signedOn > guamToday()) found.signedOn = 'Enter the day it was signed (not a future day).';
    if (!form.copyOn || form.copyOn < form.signedOn || form.copyOn > guamToday()) found.copyOn = 'Enter the day they got their copy: on or after signing, not in the future.';
    if (form.customExpiry && (!form.expiresOn || form.expiresOn <= form.signedOn)) found.expiresOn = 'Choose an end date after the signing day.';
    if (!purposeInfo.clientWide && form.scope === 'year' && !/^(19|20|21)\d{2}$/.test(form.taxYear)) found.taxYear = 'Enter a four-digit tax year.';
    if (!form.version.trim()) found.version = 'Enter the consent form’s version.';
    if (!form.wording.trim()) found.wording = 'Paste the consent wording the taxpayer signed.';
    if (!form.evidenceId) found.evidenceId = 'Choose the signed copy.';
    setErrors(found);
    if (Object.keys(found).length > 0) {
      setFailure('Fix the highlighted fields, then record the consent again.');
      return;
    }
    void run(async () => {
      setFailure(undefined);
      try {
        const hash = await sha256Hex(form.wording.trim());
        const consent = await taxPracticeApi.createConsent(clientId, {
          consent_kind: form.kind,
          purpose_key: form.purpose,
          tax_return_id: !purposeInfo.clientWide && form.scope === 'return' ? returnId ?? null : null,
          tax_year: !purposeInfo.clientWide && form.scope === 'year' ? Number(form.taxYear) : null,
          recipient_name: form.kind === 'disclosure' ? form.recipient.trim() : null,
          disclosure_version: form.version.trim(),
          disclosure_text_sha256: hash,
          signer_name: form.signer.trim(),
          signature_evidence_document_id: Number(form.evidenceId),
          granted_at: guamDayStart(form.signedOn),
          expires_at: form.customExpiry ? guamDayStart(form.expiresOn) : null,
          copy_delivered_at: guamDayStart(form.copyOn),
          copy_delivery_channel: form.copyChannel,
        });
        onRecorded(consent);
      } catch (error) {
        setFailure(consentProblem(error, form.kind));
        if (errorCode(error) === 'tax_consent_evidence_kind_conflict') setErrors({ evidenceId: 'Choose a different signed copy.' });
      }
    });
  }

  const scopeOptions: { value: Scope; label: string }[] = [
    ...(returnId ? [{ value: 'return' as const, label: 'This return' }] : []),
    { value: 'year', label: 'One tax year' },
    { value: 'client', label: 'All their returns' },
  ];

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title="Record a signed §7216 consent"
      description="For a consent the taxpayer signed on paper or outside the portal. Use and Disclosure consents are always separate records, each with its own signed copy."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="tax-consent-form" loading={busy} disabled={!evidence || evidence.length === 0}>Record consent</Button>
      </>}
    >
      <form id="tax-consent-form" noValidate onSubmit={submit} className="space-y-6">
        {failure && <Alert tone="error">{failure}</Alert>}
        <FieldGroup title="What the taxpayer agreed to">
          {!purpose && (
            <Segmented<TaxConsentKind>
              label="Kind of consent"
              value={form.kind}
              options={(['use', 'disclosure'] as const).map((value) => ({ value, label: KIND_LABELS[value].label }))}
              onChange={(value) => update({ kind: value })}
            />
          )}
          <p className="text-sm text-neutral-600">{KIND_LABELS[form.kind].detail}</p>
          {purpose ? (
            <p className="rounded-xl bg-neutral-50 p-3 text-sm text-neutral-800"><strong className="font-semibold">{purposeInfo.label}.</strong> {purposeInfo.detail}</p>
          ) : (
            <Select label="Purpose" value={form.purpose} onChange={(event) => update({ purpose: event.target.value as TaxConsentPurpose })}>
              {purposes.map((key) => <option key={key} value={key}>{CONSENT_PURPOSES[key].label}</option>)}
            </Select>
          )}
          {!purpose && <p className="text-sm text-neutral-600">{purposeInfo.detail}</p>}
          {form.kind === 'disclosure' && (
            <Input label="Who receives the information" autoComplete="off" value={form.recipient} error={errors.recipient} onChange={(event) => update({ recipient: event.target.value })} />
          )}
          {purposeInfo.clientWide ? (
            <p className="text-sm text-neutral-700">This consent covers the whole client, not one year or return.</p>
          ) : (
            <>
              <Segmented<Scope> label="Covers" value={form.scope} options={scopeOptions} onChange={(value) => update({ scope: value })} />
              {form.scope === 'year' && (
                <div className="sm:w-48">
                  <Input label="Tax year" inputMode="numeric" maxLength={4} value={form.taxYear} error={errors.taxYear} onChange={(event) => update({ taxYear: event.target.value.replace(/\D/g, '') })} />
                </div>
              )}
            </>
          )}
        </FieldGroup>
        <FieldGroup title="The signature">
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Taxpayer who signed" autoComplete="off" value={form.signer} error={errors.signer} onChange={(event) => update({ signer: event.target.value })} />
            <Input label="Day signed (Guam, ChST)" type="date" max={guamToday()} value={form.signedOn} error={errors.signedOn} onChange={(event) => update({ signedOn: event.target.value })} />
          </div>
          {evidenceFailed ? (
            <Alert tone="error">The client’s documents couldn’t be loaded. Close this and try again.</Alert>
          ) : !evidence ? (
            <WorkspaceLoader label="Loading the client’s documents" minHeightClassName="min-h-16" />
          ) : evidence.length === 0 ? (
            <Alert tone="warning">
              No signed copy is ready yet. Upload the taxpayer’s signed consent form on one of their returns’ Documents tab. Once its virus scan
              finds it clean, come back and record the consent.
            </Alert>
          ) : (
            <Select label="Signed copy in the client’s documents" value={form.evidenceId} error={errors.evidenceId} onChange={(event) => update({ evidenceId: event.target.value })}>
              <option value="">Choose the signed form</option>
              {evidence.map((option) => <option key={option.document.id} value={option.document.id}>{option.label}</option>)}
            </Select>
          )}
        </FieldGroup>
        <FieldGroup title="The consent form">
          <div className="sm:w-60">
            <Input label="Form version" placeholder="For example 2026-1" autoComplete="off" value={form.version} error={errors.version} onChange={(event) => update({ version: event.target.value })} />
          </div>
          <div className="space-y-1.5">
            <label htmlFor="tax-consent-wording" className={FIELD_LABEL}>Consent wording the taxpayer signed</label>
            <Textarea id="tax-consent-wording" rows={4} value={form.wording} aria-invalid={errors.wording ? 'true' : 'false'} onChange={(event) => update({ wording: event.target.value })} />
            <p className={errors.wording ? 'text-sm text-danger-600' : 'text-xs text-neutral-600'}>
              {errors.wording ?? 'Only a fingerprint of the wording is saved, so you can later prove which text they signed.'}
            </p>
          </div>
        </FieldGroup>
        <FieldGroup title="Their copy and how long it lasts">
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Day they got their copy" type="date" max={guamToday()} value={form.copyOn} error={errors.copyOn} onChange={(event) => update({ copyOn: event.target.value })} />
            <Select label="How they got it" value={form.copyChannel} onChange={(event) => update({ copyChannel: event.target.value as TaxCopyDeliveryChannel })}>
              {(Object.keys(COPY_DELIVERY_LABELS) as TaxCopyDeliveryChannel[]).map((value) => <option key={value} value={value}>{COPY_DELIVERY_LABELS[value]}</option>)}
            </Select>
          </div>
          <CheckboxRow
            label="The taxpayer chose a different end date"
            hint="Otherwise the consent ends one year after it was signed."
            checked={form.customExpiry}
            onChange={(value) => update({ customExpiry: value })}
          />
          {form.customExpiry && (
            <div className="sm:w-60">
              <Input label="Ends on" type="date" value={form.expiresOn} error={errors.expiresOn} onChange={(event) => update({ expiresOn: event.target.value })} />
            </div>
          )}
        </FieldGroup>
      </form>
    </TaxDialog>
  );
}

interface TaxConsentManagerProps {
  clientId: number;
  /** On a return's page: offer "This return" as the scope and show which consents cover it. */
  returnId?: number;
  returnYear?: number;
  /** Show and record only this purpose (the Payroll link uses payroll_entity_link). */
  purpose?: TaxConsentPurpose;
  title?: string;
  /** After a consent is recorded or revoked, so a panel that depends on it can reload at once. */
  onChanged?: (consent: TaxConsent) => void;
}

/**
 * IRS §7216 consents on a client: view, record and revoke Use and Disclosure
 * consents as strictly separate records. Revoking takes effect at once.
 */
export function TaxConsentManager({ clientId, returnId, returnYear, purpose, title = '§7216 consents', onChanged }: TaxConsentManagerProps): ReactElement {
  const [consents, setConsents] = useState<TaxConsent[]>();
  const [loadFailed, setLoadFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [recording, setRecording] = useState(false);
  const [revoking, setRevoking] = useState<TaxConsent | null>(null);
  const [reason, setReason] = useState('');
  const [revokeProblem, setRevokeProblem] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    setLoadFailed(false);
    taxPracticeApi.listConsents(clientId, controller.signal)
      .then((items) => { if (!controller.signal.aborted) setConsents(items.filter((item) => !purpose || item.purpose_key === purpose)); })
      .catch(() => { if (!controller.signal.aborted) setLoadFailed(true); });
    return () => controller.abort();
  }, [clientId, purpose, attempt]);

  const reload = useCallback(() => setAttempt((value) => value + 1), []);

  function revoke(): void {
    if (!revoking) return;
    void run(async () => {
      setRevokeProblem(undefined);
      try {
        const revoked = await taxPracticeApi.revokeConsent(clientId, revoking.id, reason.trim() || undefined);
        setNotice(`The ${revoked.consent_kind === 'use' ? 'Use' : 'Disclosure'} consent signed by ${revoked.signer_name} is revoked. Anything that relied on it stopped right away.`);
        setRevoking(null);
        reload();
        onChanged?.(revoked);
      } catch (error) {
        if (errorCode(error) === 'tax_consent_already_revoked') {
          setRevokeProblem('This consent was already revoked, so nothing changed.');
          reload();
        } else {
          setRevokeProblem(`${validationMessage(error, 'The consent couldn’t be revoked.')} It’s still active.`);
        }
      }
    });
  }

  const visible = consents?.filter((consent) => !returnId || !consent.tax_return_id || consent.tax_return_id === returnId);
  const groups = (['use', 'disclosure'] as const)
    .filter((kind) => !purpose || CONSENT_PURPOSES[purpose].kind === kind)
    .map((kind) => ({ kind, items: visible?.filter((consent) => consent.consent_kind === kind) ?? [] }));

  return (
    <section aria-labelledby={`tax-consents-title-${purpose ?? 'all'}`} className="space-y-3">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 id={`tax-consents-title-${purpose ?? 'all'}`} className="text-base font-bold text-neutral-950">{title}</h2>
          <p className="max-w-3xl text-sm text-neutral-600">
            Federal tax privacy rules (IRS §7216) require the taxpayer’s signed consent before their tax information is used or shared
            beyond preparing their return.
          </p>
        </div>
        <Button type="button" variant="outline" onClick={() => { setNotice(undefined); setRecording(true); }}>
          <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Record a signed consent
        </Button>
      </div>
      <div aria-live="polite">{notice && <Alert tone="success">{notice}</Alert>}</div>
      {loadFailed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>The consents couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={reload}>Try again</Button>
        </Alert>
      ) : !consents ? (
        <WorkspaceLoader label="Loading consents" minHeightClassName="min-h-24" />
      ) : (
        groups.map(({ kind, items }) => (
          <div key={kind} className="space-y-2">
            <h3 className="text-sm font-bold text-neutral-950">{KIND_LABELS[kind].label}s</h3>
            {items.length === 0 ? (
              <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-4 text-sm text-neutral-600">None on file.</p>
            ) : (
              <ul aria-label={`${KIND_LABELS[kind].label}s`} className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
                {items.map((consent) => (
                  <li key={consent.id} className="flex flex-col gap-2 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
                    <span className="min-w-0 text-sm text-neutral-800">
                      <span className="flex flex-wrap items-center gap-2">
                        <FileSignature aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-500" />
                        <span className="font-semibold text-neutral-950">{CONSENT_PURPOSES[consent.purpose_key]?.label ?? 'Consent'}</span>
                        <Badge variant={STATUS[consent.status].variant}>{STATUS[consent.status].label}</Badge>
                        {returnId && !coversReturn(consent, returnId, returnYear) && <Badge variant="outline">Does not cover this return</Badge>}
                      </span>
                      <span className="mt-1 block break-words">
                        Signed by <span className="font-semibold">{consent.signer_name}</span> on {formatGuamDate(consent.granted_at)}
                        {consent.recipient_name ? ` · shared with ${consent.recipient_name}` : ''} · {scopeLabel(consent, returnId)}
                        {consent.status === 'revoked' && consent.revoked_at
                          ? ` · revoked ${formatGuamDate(consent.revoked_at)}`
                          : ` · ${consent.status === 'expired' ? 'ended' : 'ends'} ${formatGuamDate(consent.expires_at)}`}
                        {consent.signature_method === 'portal_esign' ? ' · signed in the portal' : ''}
                      </span>
                    </span>
                    {consent.status !== 'revoked' && (
                      <Button type="button" variant="ghost" className="self-start sm:self-center" onClick={() => { setReason(''); setRevokeProblem(undefined); setRevoking(consent); }}>
                        Revoke
                      </Button>
                    )}
                  </li>
                ))}
              </ul>
            )}
          </div>
        ))
      )}

      <RecordConsentDialog
        open={recording}
        clientId={clientId}
        returnId={returnId}
        returnYear={returnYear}
        purpose={purpose}
        onClose={() => setRecording(false)}
        onRecorded={(consent) => {
          setRecording(false);
          setNotice(`The ${consent.consent_kind === 'use' ? 'Use' : 'Disclosure'} consent is recorded and active until ${formatGuamDate(consent.expires_at)}.`);
          reload();
          onChanged?.(consent);
        }}
      />

      <ConfirmDialog
        open={revoking !== null}
        title="Revoke this consent?"
        description="Revoking takes effect right away: anything that relied on it, like a Payroll link, stops reading the taxpayer’s information. The record and its signed copy are kept. This can’t be undone; a new consent needs a new signature."
        confirmLabel="Revoke consent"
        danger
        busy={busy}
        error={revokeProblem}
        onCancel={() => setRevoking(null)}
        onConfirm={revoke}
      >
        <Input label="Reason (optional)" autoComplete="off" value={reason} onChange={(event) => setReason(event.target.value)} />
      </ConfirmDialog>
    </section>
  );
}
