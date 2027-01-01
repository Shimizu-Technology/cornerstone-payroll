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
  CONSENT_PURPOSES, COPY_DELIVERY_LABELS, errorCode, guamDayStart, guamToday, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate, formatGuamDateTime } from '@/lib/utils';
import {
  taxPracticeApi, type TaxConsent, type TaxConsentFirmForm, type TaxConsentKind, type TaxConsentPurpose, type TaxCopyDeliveryChannel,
} from '@/services/tax-practice';
import { loadEvidence, type EvidenceOption } from './vaultDocuments';
import { CheckboxRow, ConfirmDialog, FieldGroup, Segmented, TaxDialog } from './TaxFormParts';
import { returnPartHeadingId } from './useReturnPart';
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

/** Purposes a consent covers for one return when there's a return to scope it to. */
type Scope = 'return' | 'year' | 'client';

async function sha256Hex(text: string): Promise<string> {
  const bytes = new TextEncoder().encode(text);
  const digest = await globalThis.crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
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

/** Where the signed paper is: a scan in the client's documents, or the firm's own file. */
type SignedCopy = '' | 'paper' | 'scan';
const OTHER_FORM = 'other';

interface ConsentForm {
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
  /** The id of one of the firm's forms, 'other', or empty: the only one in use on the day it was signed, or not chosen yet. */
  firmForm: string;
  version: string;
  wording: string;
  signedCopy: SignedCopy;
  evidenceId: string;
}

function emptyForm(purpose: TaxConsentPurpose | undefined, returnId: number | undefined): ConsentForm {
  const chosen = purpose ?? 'advisory_cross_service';
  const today = guamToday();
  return {
    purpose: chosen, scope: returnId ? 'return' : 'client', taxYear: '', recipient: '', signer: '',
    signedOn: today, customExpiry: false, expiresOn: '', copyOn: today, copyChannel: 'in_person', firmForm: '', version: '', wording: '', signedCopy: '', evidenceId: '',
  };
}

/** The end of the day it was signed, in Guam. */
function signedDayEnd(signedOn: string): number {
  const start = signedOn ? guamDayStart(signedOn) : undefined;
  return start ? Date.parse(start) + 86_399_000 : Date.now();
}

/** The firm's forms that were already in use the day it was signed. A later one can't be what they signed. */
function formsBy(forms: TaxConsentFirmForm[], signedOn: string): TaxConsentFirmForm[] {
  const time = signedDayEnd(signedOn);
  return forms.filter((item) => !item.in_use_from || Date.parse(item.in_use_from) <= time);
}

/** Of those, the ones in use at some time that day: more than one when the firm changed its form that day. */
function formsInUse(forms: TaxConsentFirmForm[], signedOn: string): TaxConsentFirmForm[] {
  const dayStart = signedDayEnd(signedOn) - 86_399_000;
  return forms.filter((item) => !item.in_use_until || Date.parse(item.in_use_until) >= dayStart);
}

/** With `exact`, the time of day too, to tell apart forms that changed on one day. */
function firmFormLabel(form: TaxConsentFirmForm, exact = false): string {
  const name = `${form.title || 'Our form'} (${form.builtin ? 'built-in, ' : ''}version ${form.version})`;
  const at = (time: string) => formatGuamDateTime(time, { second: undefined });
  if (exact) {
    return [name, form.in_use_from && `used from ${at(form.in_use_from)}`, form.in_use_until && `used until ${at(form.in_use_until)}`]
      .filter(Boolean).join(', ');
  }
  if (form.in_use_until) return `${name}, used until ${formatGuamDate(form.in_use_until)}`;
  return `${name}, in use now`;
}

/** A refused consent, in plain English. */
function consentProblem(error: unknown, kind: TaxConsentKind): string {
  switch (errorCode(error)) {
    case 'tax_consent_evidence_kind_conflict':
      return `That signed copy already backs a ${kind === 'use' ? 'Disclosure' : 'Use'} consent. Federal rules keep Use and Disclosure consents on separate signed forms, so choose the signed copy of this ${kind === 'use' ? 'Use' : 'Disclosure'} consent instead.`;
    case 'tax_consent_form_unknown':
      return 'That version of your form isn’t available any more. Close this, open it again and choose the form. Nothing was recorded.';
    case 'tax_consent_form_not_chosen':
      return 'Your firm changed this form the day they signed. Look at the paper and choose the form they signed. Nothing was recorded.';
    case 'tax_consent_form_too_new':
      return 'Your firm started using that form after the day they signed. Check the day, or choose the form they signed. Nothing was recorded.';
    case 'tax_consent_signature_evidence_required':
      return 'Say where the signed paper is: choose its scan, or say it’s in your file.';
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
  firmForms: TaxConsentFirmForm[];
  onClose: () => void;
  onRecorded: (consent: TaxConsent) => void;
}

function RecordConsentDialog({ open, clientId, returnId, returnYear, purpose, firmForms, onClose, onRecorded }: RecordDialogProps): ReactElement {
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
    // Each purpose has its own forms, so a choice made for the last one doesn't carry over.
    setForm((current) => ({ ...current, ...(changes.purpose ? { firmForm: '' } : {}), ...changes }));
    setErrors((current) => {
      const next = { ...current };
      Object.keys(changes).forEach((key) => { delete next[key]; });
      return next;
    });
  };

  const purposeInfo = CONSENT_PURPOSES[form.purpose];
  // Each purpose is either a Use or a Disclosure consent; the two are never one record.
  const kind = purposeInfo.kind;
  const forms = formsBy(firmForms.filter((item) => item.purpose_key === form.purpose), form.signedOn);
  // A choice that's too new for a changed signing day gives way to the form in use that day.
  const picked = form.firmForm === OTHER_FORM || forms.some((item) => item.id === form.firmForm) ? form.firmForm : '';
  const inUse = formsInUse(forms, form.signedOn);
  // When several were in use that day only the paper says which one it is, so nothing is chosen for staff.
  const mustChoose = inUse.length > 1;
  const chosenForm = picked || (mustChoose ? '' : (inUse[0] ?? forms[0])?.id ?? OTHER_FORM);
  const otherForm = chosenForm === OTHER_FORM;
  const builtinForm = forms.find((item) => item.id === chosenForm)?.builtin === true;

  function submit(event: FormEvent): void {
    event.preventDefault();
    const found: Record<string, string> = {};
    if (kind === 'disclosure' && !form.recipient.trim()) found.recipient = 'Name who the information goes to.';
    if (!form.signer.trim()) found.signer = 'Enter the name of the client who signed.';
    if (!form.signedOn || form.signedOn > guamToday()) found.signedOn = 'Enter the day it was signed (not a future day).';
    if (!form.copyOn || form.copyOn < form.signedOn || form.copyOn > guamToday()) found.copyOn = 'Enter the day they got their copy: on or after signing, not in the future.';
    if (form.customExpiry && (!form.expiresOn || form.expiresOn <= form.signedOn)) found.expiresOn = 'Choose an end date after the signing day.';
    if (!purposeInfo.clientWide && form.scope === 'year' && !/^(19|20|21)\d{2}$/.test(form.taxYear)) found.taxYear = 'Enter a four-digit tax year.';
    if (!chosenForm) found.firmForm = 'Choose the form they signed.';
    if (otherForm && !form.version.trim()) found.version = 'Enter the version or date printed on the form.';
    if (otherForm && !form.wording.trim()) found.wording = 'Paste the wording they signed.';
    if (!form.signedCopy) found.signedCopy = 'Say where the signed paper is.';
    if (form.signedCopy === 'scan' && !form.evidenceId) found.evidenceId = 'Choose the scan, or say the paper is in your file.';
    setErrors(found);
    if (Object.keys(found).length > 0) {
      setFailure('Fix the highlighted fields, then record the consent again.');
      return;
    }
    void run(async () => {
      setFailure(undefined);
      try {
        const consent = await taxPracticeApi.createConsent(clientId, {
          consent_kind: kind,
          purpose_key: form.purpose,
          tax_return_id: !purposeInfo.clientWide && form.scope === 'return' ? returnId ?? null : null,
          tax_year: !purposeInfo.clientWide && form.scope === 'year' ? Number(form.taxYear) : null,
          recipient_name: kind === 'disclosure' ? form.recipient.trim() : null,
          ...(otherForm
            ? { disclosure_version: form.version.trim(), disclosure_text_sha256: await sha256Hex(form.wording.trim()) }
            : { firm_form_id: chosenForm, ...(mustChoose ? { firm_form_chosen: true } : {}) }),
          signer_name: form.signer.trim(),
          ...(form.signedCopy === 'paper' ? { paper_on_file: true } : { signature_evidence_document_id: Number(form.evidenceId) }),
          granted_at: guamDayStart(form.signedOn),
          expires_at: form.customExpiry ? guamDayStart(form.expiresOn) : null,
          copy_delivered_at: guamDayStart(form.copyOn),
          copy_delivery_channel: form.copyChannel,
        });
        onRecorded(consent);
      } catch (error) {
        setFailure(consentProblem(error, kind));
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
      title="Record a signed paper consent"
      description="For a form the client signed on paper. If they signed two forms, record each one on its own."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="tax-consent-form" loading={busy}>Record consent</Button>
      </>}
    >
      <form id="tax-consent-form" noValidate onSubmit={submit} className="space-y-6">
        {failure && <Alert tone="error">{failure}</Alert>}
        <FieldGroup title="What the client agreed to">
          {purpose ? (
            <p className="rounded-xl bg-neutral-50 p-3 text-sm text-neutral-800"><strong className="font-semibold">{purposeInfo.label}.</strong> {purposeInfo.detail}</p>
          ) : (
            <div className="space-y-1.5">
              <Select label="They agreed to" value={form.purpose} onChange={(event) => update({ purpose: event.target.value as TaxConsentPurpose })}>
                {(['use', 'disclosure'] as const).map((group) => (
                  <optgroup key={group} label={group === 'use' ? 'Your firm uses their information' : 'Someone outside your firm sees it'}>
                    {(Object.keys(CONSENT_PURPOSES) as TaxConsentPurpose[]).filter((key) => CONSENT_PURPOSES[key].kind === group)
                      .map((key) => <option key={key} value={key}>{CONSENT_PURPOSES[key].label}</option>)}
                  </optgroup>
                ))}
              </Select>
              <p className="text-sm text-neutral-600">{purposeInfo.detail}</p>
            </div>
          )}
          {kind === 'disclosure' && (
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
        <FieldGroup title="Who signed, and when">
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Client who signed" autoComplete="off" value={form.signer} error={errors.signer} onChange={(event) => update({ signer: event.target.value })} />
            <Input label="Day signed" type="date" max={guamToday()} value={form.signedOn} error={errors.signedOn} onChange={(event) => update({ signedOn: event.target.value })} />
          </div>
          <Segmented<SignedCopy>
            label="Where is the signed paper?"
            value={form.signedCopy}
            options={[{ value: 'paper', label: 'In our paper file' }, { value: 'scan', label: 'Scanned here' }]}
            onChange={(signedCopy) => update({ signedCopy })}
          />
          {errors.signedCopy && <p className="text-sm text-danger-600">{errors.signedCopy}</p>}
          {form.signedCopy === 'paper' && <p className="text-sm text-neutral-600">Choose this only once the signed original is in your file. The record says it’s there, with your name and today’s date.</p>}
          {form.signedCopy === 'scan' && (evidenceFailed ? (
            <Alert tone="error">The client’s documents couldn’t be loaded. Close this and try again.</Alert>
          ) : !evidence ? (
            <WorkspaceLoader label="Loading the client’s documents" minHeightClassName="min-h-16" />
          ) : evidence.length === 0 ? (
            <Alert tone="warning">
              No scan is ready yet. Upload it on one of the client’s returns, under Documents. Once the virus check finds it clean, it shows here.
            </Alert>
          ) : (
            <Select label="Scan of the signed form" value={form.evidenceId} error={errors.evidenceId} onChange={(event) => update({ evidenceId: event.target.value })}>
              <option value="">Choose the scan</option>
              {evidence.map((option) => <option key={option.document.id} value={option.document.id}>{option.label}</option>)}
            </Select>
          ))}
        </FieldGroup>
        <FieldGroup title="The form they signed">
          {forms.length > 0 && (
            <Select label={mustChoose ? 'Which form did they sign?' : 'Which form?'} value={chosenForm} error={errors.firmForm} onChange={(event) => update({ firmForm: event.target.value })}>
              {mustChoose && <option value="">Choose the form they signed</option>}
              {forms.map((item) => <option key={item.id} value={item.id}>{firmFormLabel(item, mustChoose && inUse.includes(item))}</option>)}
              <option value={OTHER_FORM}>A different form</option>
            </Select>
          )}
          {mustChoose && (
            <div className="space-y-2">
              <p className="text-sm text-neutral-700">Your firm changed this form the day they signed. Compare the paper with the wording here, then choose the one that matches.</p>
              {inUse.map((item) => (
                <details key={item.id} className="rounded-xl border border-neutral-200 bg-white px-3 py-2 text-sm">
                  <summary className="min-h-11 cursor-pointer content-center font-semibold text-neutral-950">Read {firmFormLabel(item, true)}</summary>
                  <p className="max-h-64 overflow-y-auto whitespace-pre-line pb-2 text-neutral-800">{item.body_text}</p>
                </details>
              ))}
            </div>
          )}
          {!chosenForm ? null : !otherForm ? (
            <p className="text-sm text-neutral-600">{builtinForm ? 'This is the built-in form' : 'This is your firm’s own form'}, so its wording is already here. Nothing to type.</p>
          ) : (
            <>
              <div className="sm:w-60">
                <Input label="Version or date on the form" placeholder="For example 2026-1" autoComplete="off" value={form.version} error={errors.version} onChange={(event) => update({ version: event.target.value })} />
              </div>
              <div className="space-y-1.5">
                <label htmlFor="tax-consent-wording" className={FIELD_LABEL}>The wording they signed</label>
                <Textarea id="tax-consent-wording" rows={4} value={form.wording} aria-invalid={errors.wording ? 'true' : 'false'} aria-describedby="tax-consent-wording-help" onChange={(event) => update({ wording: event.target.value })} />
                <p id="tax-consent-wording-help" className={errors.wording ? 'text-sm text-danger-600' : 'text-xs text-neutral-600'}>
                  {errors.wording ?? 'Only a fingerprint of the wording is saved, so you can later prove which text they signed.'}
                </p>
              </div>
            </>
          )}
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
  /** Inside a card of the return's page, whose address for consents opens at this heading. */
  embedded?: boolean;
  /** After a consent is recorded or revoked, so a panel that depends on it can reload at once. */
  onChanged?: (consent: TaxConsent) => void;
}

/**
 * IRS §7216 consents on a client: view, record and revoke Use and Disclosure
 * consents as strictly separate records. Revoking takes effect at once.
 */
export function TaxConsentManager({ clientId, returnId, returnYear, purpose, title = 'Client consents', embedded = false, onChanged }: TaxConsentManagerProps): ReactElement {
  const [consents, setConsents] = useState<TaxConsent[]>();
  const [firmForms, setFirmForms] = useState<TaxConsentFirmForm[]>([]);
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
    taxPracticeApi.listConsentsWithForms(clientId, controller.signal)
      .then(({ consents: items, firmForms: forms }) => {
        if (controller.signal.aborted) return;
        setConsents(items.filter((item) => !purpose || item.purpose_key === purpose));
        setFirmForms(forms);
      })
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

  const titleId = embedded ? returnPartHeadingId('consents') : `tax-consents-title-${purpose ?? 'all'}`;
  const Heading = embedded ? 'h3' : 'h2';
  const KindHeading = embedded ? 'h4' : 'h3';

  return (
    <section aria-labelledby={titleId} className="@container space-y-3">
      <div className="flex flex-col gap-3 @min-[36rem]:flex-row @min-[36rem]:items-end @min-[36rem]:justify-between">
        <div>
          <Heading id={titleId} tabIndex={embedded ? -1 : undefined} className="rounded text-base font-bold text-neutral-950 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">{title}</Heading>
          <p className="max-w-3xl text-sm text-neutral-600">
            Federal tax privacy rules (IRS §7216) require the taxpayer’s signed consent before their tax information is used or shared
            beyond preparing their return.
          </p>
        </div>
        <Button type="button" variant="outline" disabled={!consents} onClick={() => { setNotice(undefined); setRecording(true); }}>
          <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Record a signed paper consent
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
            <KindHeading className="text-sm font-bold text-neutral-950">{KIND_LABELS[kind].label}s</KindHeading>
            {items.length === 0 ? (
              <p className={embedded ? 'text-sm text-neutral-600' : 'rounded-xl border border-dashed border-neutral-300 px-4 py-4 text-sm text-neutral-600'}>None on file.</p>
            ) : (
              <ul aria-label={`${KIND_LABELS[kind].label}s`} className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
                {items.map((consent) => (
                  <li key={consent.id} className="flex flex-col gap-2 px-4 py-3 @min-[36rem]:flex-row @min-[36rem]:items-center @min-[36rem]:justify-between">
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
                        {consent.signature_method === 'portal_esign' ? ' · signed in the portal' : consent.paper_on_file ? ' · paper in our file' : ''}
                      </span>
                    </span>
                    {consent.status !== 'revoked' && (
                      <Button type="button" variant="ghost" className="self-start @min-[36rem]:self-center" onClick={() => { setReason(''); setRevokeProblem(undefined); setRevoking(consent); }}>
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
        firmForms={firmForms}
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
