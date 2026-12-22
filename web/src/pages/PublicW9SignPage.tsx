import { useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { useLocation, useNavigate } from 'react-router';
import { ApiError } from '@/services/api';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatDate } from '@/lib/display-date';
import {
  publicW9Api,
  type PublicW9Request,
  type W9EntryInput,
  type W9PreviewData,
  type W9SignReceipt,
  type W9TaxClassification,
  type W9TinType,
} from '@/services/w9-digital';

const CLASSIFICATIONS: { value: W9TaxClassification; label: string }[] = [
  { value: 'individual_sole_proprietor', label: 'Individual/sole proprietor' },
  { value: 'c_corporation', label: 'C corporation' },
  { value: 's_corporation', label: 'S corporation' },
  { value: 'partnership', label: 'Partnership' },
  { value: 'trust_estate', label: 'Trust / estate' },
  { value: 'llc', label: 'Limited liability company (LLC)' },
  { value: 'other', label: 'Other' },
];

// The link itself: being opened, ready for a code, stopped by this reader,
// not usable, or not opened because of a network error or a rate limit.
type LinkState = 'opening' | 'ready' | 'stopped' | 'dead' | 'failed';
type Step = 'verify' | 'identity' | 'tin' | 'certify' | 'sign' | 'receipt';

const initialForm = (): W9EntryInput => ({
  line1_name: '',
  line2_business_name: '',
  line3a_tax_classification: 'individual_sole_proprietor',
  line3a_llc_tax_code: '',
  line3a_other_description: '',
  line3b_foreign_partners: false,
  line4_exempt_payee_code: '',
  line4_fatca_exemption_code: '',
  line5_address: '',
  line6_city: '',
  line6_state: 'GU',
  line6_zip: '',
  line7_account_numbers: '',
  tin_type: 'ssn',
  tin: '',
  backup_withholding_item2_struck: false,
  us_person_certified: undefined,
});

function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : 'The request could not be completed.';
}

const isUnavailable = (err: unknown) => err instanceof ApiError && err.status === 404;

const codeSentRecently = (err: unknown) => err instanceof ApiError
  && (err.data as { code?: string } | undefined)?.code === 'otp_resend_cooldown';

const TIN_STEP_FIELDS = new Set([
  'tin', 'tin_type', 'line5_address', 'line6_city', 'line6_state', 'line6_zip', 'line7_account_numbers',
]);

/** The step that holds the field a rejected preview names, so the signer can fix it there. */
function stepForFieldError(err: unknown): Step | undefined {
  if (!(err instanceof ApiError) || err.status !== 422) return undefined;
  const details = (err.data as { details?: Record<string, unknown> } | undefined)?.details;
  const field = details ? Object.keys(details)[0] : undefined;
  if (!field) return undefined;
  if (TIN_STEP_FIELDS.has(field)) return 'tin';
  if (/^line[1-4]/.test(field)) return 'identity';
  return undefined;
}

/** The approved wording, in order, with item 2 crossed out when the signer says it applies. */
function CertificationText({ text, strikeItem2 }: { text: string; strikeItem2: boolean }) {
  return text.split('\n').map((line) => line.trim()).filter(Boolean).map((line) => {
    const item = /^(\d+\.)\s+(.*)$/.exec(line);
    if (!item) return <p key={line} className="font-semibold">{line}</p>;
    return (
      <p key={line} className="flex gap-2">
        <span>{item[1]}</span>
        {item[1] === '2.' && strikeItem2 ? <s className="text-neutral-600">{item[2]}</s> : <span>{item[2]}</span>}
      </p>
    );
  });
}

function PageShell({ request, children }: { request?: PublicW9Request; children: ReactNode }) {
  return (
    <main className="min-h-screen bg-neutral-50 px-4 py-6 sm:py-10">
      <div className="mx-auto w-full max-w-2xl space-y-5">
        <header className="space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            <h1 className="text-xl font-semibold text-neutral-900 sm:text-2xl">Form W-9 (Rev. March 2024)</h1>
            {request?.demo_company && <Badge variant="warning">Demo</Badge>}
          </div>
          {request && (
            <p className="text-sm text-neutral-600">
              Requested by <strong className="text-neutral-900">{request.company_name}</strong> ·{' '}
              <a className="underline text-primary-700" href={request.official_form_url} target="_blank" rel="noreferrer">
                Official IRS Form W-9 PDF
              </a>
            </p>
          )}
        </header>
        {children}
      </div>
    </main>
  );
}

/** Takes the token out of the address and keeps it in memory only. */
export function PublicW9SignPage() {
  const { hash, pathname, search } = useLocation();
  const navigate = useNavigate();
  const hashToken = new URLSearchParams(hash.slice(1)).get('t') ?? '';
  const [link, setLink] = useState<{ token: string; opened: number }>();

  useEffect(() => {
    if (!hashToken) return;
    setLink((prev) => ({ token: hashToken, opened: (prev?.opened ?? 0) + 1 }));
    void navigate({ pathname, search, hash: '' }, { replace: true });
  }, [hashToken, navigate, pathname, search]);

  // Keyed, so another link opened in this tab starts over.
  if (link) return <W9Link key={link.opened} token={link.token} />;

  return (
    <PageShell>
      {!hashToken && <Alert tone="info" role="status">Open the link in your email again to continue.</Alert>}
    </PageShell>
  );
}

function W9Link({ token }: { token: string }) {
  const linkSessionRef = useRef('');
  const openedRef = useRef(false);
  const [linkState, setLinkState] = useState<LinkState>('opening');
  const [linkError, setLinkError] = useState('');
  const [confirmingStop, setConfirmingStop] = useState(false);
  const [request, setRequest] = useState<PublicW9Request>();
  const [step, setStep] = useState<Step>('verify');
  const [otpSent, setOtpSent] = useState(false);
  // "Send code" disappears once a code is sent: move focus to the code field
  // that replaces it, rather than letting it fall to the page.
  const otpCodeRef = useRef<HTMLInputElement>(null);
  const otpWasSent = useRef(otpSent);
  useEffect(() => {
    if (otpSent && !otpWasSent.current) otpCodeRef.current?.focus();
    otpWasSent.current = otpSent;
  }, [otpSent]);
  const [otpCode, setOtpCode] = useState('');
  const [sessionToken, setSessionToken] = useState('');
  const [form, setForm] = useState<W9EntryInput>(initialForm);
  const [preview, setPreview] = useState<W9PreviewData>();
  const [typedName, setTypedName] = useState('');
  const [signerTitle, setSignerTitle] = useState('');
  const [receipt, setReceipt] = useState<W9SignReceipt>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [showTin, setShowTin] = useState(false);
  const [verificationExpired, setVerificationExpired] = useState(false);
  const [recoveryStep, setRecoveryStep] = useState<Step>();
  const inFlightRef = useRef(false);

  async function openLink() {
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setLinkState('opening');
    setLinkError('');
    try {
      const { data } = await publicW9Api.exchange(token);
      linkSessionRef.current = data.link_session;
      setLinkState('ready');
    } catch (err) {
      setLinkError(errorMessage(err));
      setLinkState(isUnavailable(err) ? 'dead' : 'failed');
    } finally {
      inFlightRef.current = false;
    }
  }

  useEffect(() => {
    if (openedRef.current) return;
    openedRef.current = true;
    void openLink();
    // eslint-disable-next-line react-hooks/exhaustive-deps -- once per link
  }, []);

  // A link session lasts 30 minutes. If it lapsed, open the link once more.
  async function withLinkSession<T>(call: (linkSession: string) => Promise<T>): Promise<T> {
    if (linkSessionRef.current) {
      try {
        return await call(linkSessionRef.current);
      } catch (err) {
        if (!isUnavailable(err)) throw err;
      }
    }
    const { data } = await publicW9Api.exchange(token);
    linkSessionRef.current = data.link_session;
    return call(data.link_session);
  }

  // One request at a time, so a double click can't send a second one whose
  // answer replaces the first's.
  async function submit(action: () => Promise<void>, onError: (err: unknown) => void = showError) {
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    setError('');
    try {
      await action();
    } catch (err) {
      onError(err);
    } finally {
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  function showError(err: unknown) {
    if (isUnavailable(err)) {
      setLinkError(errorMessage(err));
      setLinkState('dead');
    } else {
      setError(errorMessage(err));
    }
  }

  const ready = linkState === 'ready';
  const isEntity = form.line3a_tax_classification !== 'individual_sole_proprietor';
  const showLine3b = form.line3a_tax_classification === 'partnership'
    || form.line3a_tax_classification === 'trust_estate'
    || (form.line3a_tax_classification === 'llc' && form.line3a_llc_tax_code === 'P');

  function updateField<K extends keyof W9EntryInput>(key: K, value: W9EntryInput[K]) {
    setForm((prev) => {
      const next = { ...prev, [key]: value };
      if (key === 'line3a_tax_classification') {
        if (value !== 'llc') next.line3a_llc_tax_code = '';
        if (value !== 'other') next.line3a_other_description = '';
        if (value !== 'individual_sole_proprietor' && (next.tin_type === 'ssn' || next.tin_type === 'itin')) {
          next.tin_type = 'ein';
          next.tin = '';
        }
        const can3b = value === 'partnership' || value === 'trust_estate' || (value === 'llc' && next.line3a_llc_tax_code === 'P');
        if (!can3b) next.line3b_foreign_partners = false;
      }
      if (key === 'line3a_llc_tax_code' && value !== 'P') {
        next.line3b_foreign_partners = false;
      }
      if (key === 'tin_type' && value === 'applied_for') {
        next.tin = '';
      }
      return next;
    });
  }

  function handleSendOtp() {
    return submit(async () => {
      await withLinkSession((linkSession) => publicW9Api.sendOtp(linkSession));
      setOtpCode('');
      setOtpSent(true);
    }, (err) => {
      if (codeSentRecently(err)) setOtpSent(true);
      showError(err);
    });
  }

  function handleStopLink() {
    return submit(async () => {
      await withLinkSession((linkSession) => publicW9Api.notMeantForMe(linkSession));
      setForm(initialForm());
      setRequest(undefined);
      setLinkState('stopped');
    });
  }

  function handleVerifyOtp(event: FormEvent) {
    event.preventDefault();
    return submit(async () => {
      const { data } = await withLinkSession((linkSession) => publicW9Api.verifyOtp(linkSession, otpCode.trim()));
      linkSessionRef.current = '';
      setSessionToken(data.session_token);
      setRequest(data.request);
      if (!recoveryStep) setForm((prev) => ({ ...prev, line1_name: data.prefill.line1_name || prev.line1_name }));
      setStep(recoveryStep ?? 'identity');
      setRecoveryStep(undefined);
      setVerificationExpired(false);
    });
  }

  function moveToStep(next: Step) {
    return submit(async () => {
      await publicW9Api.recordStep(sessionToken, next);
      setStep(next);
    }, handleSigningError);
  }

  function handleSigningError(err: unknown) {
    if (err instanceof ApiError && err.status === 401) setVerificationExpired(true);
    if (err instanceof ApiError && err.status === 409) {
      setPreview(undefined);
      setStep('certify');
    }
    showError(err);
  }

  function recoverVerification() {
    setSessionToken('');
    setOtpCode('');
    setOtpSent(false);
    setPreview(undefined);
    setError('');
    setVerificationExpired(false);
    setRecoveryStep(step === 'sign' ? 'certify' : step);
    setStep('verify');
  }

  async function handlePreview(event: FormEvent) {
    event.preventDefault();
    if (!form.us_person_certified) return;
    await submit(async () => {
      const { data } = await publicW9Api.preview(sessionToken, form);
      setPreview(data);
      setStep('sign');
    }, (err) => {
      const fieldStep = stepForFieldError(err);
      if (fieldStep) setStep(fieldStep);
      handleSigningError(err);
    });
  }

  async function handleSign(event: FormEvent) {
    event.preventDefault();
    if (!preview) return;
    await submit(async () => {
      const { data } = await publicW9Api.sign(sessionToken, {
        w9: form,
        payload_sha256: preview.payload_sha256,
        preview_token: preview.preview_token,
        typed_name: typedName.trim(),
        signer_title: isEntity ? signerTitle.trim() : undefined,
        ceremony_version_id: preview.ceremony.id,
      });
      setForm((prev) => ({ ...prev, tin: '' }));
      setReceipt(data);
      setStep('receipt');
    }, handleSigningError);
  }

  return (
    <PageShell request={request}>

        {linkState === 'opening' && <p role="status" className="text-sm text-neutral-600">Opening your Form W-9 link…</p>}
        {linkState === 'dead' && <Alert tone="error" role="alert">{linkError}</Alert>}
        {linkState === 'failed' && (
          <Alert tone="error" role="alert">
            <p>{linkError}</p>
            <Button type="button" variant="outline" className="mt-2" onClick={() => void openLink()}>Try again</Button>
          </Alert>
        )}
        {linkState === 'stopped' && (
          <Alert tone="success" role="status">
            This link is stopped, and we told the sender it reached the wrong person. You can close this page and delete the email.
          </Alert>
        )}

        {ready && verificationExpired && (
          <Alert tone="warning">
            <p>Your verification expired. Verify your email again to continue with the entries on this page.</p>
            <Button type="button" variant="outline" className="mt-2" onClick={recoverVerification} disabled={busy}>Verify email again</Button>
          </Alert>
        )}

        {ready && step === 'verify' && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Verify your email</h2></CardHeader>
            <CardContent className="space-y-4">
              {error && <Alert tone="error" role="alert">{error}</Alert>}
              {!otpSent ? (
                <>
                  <p className="text-sm text-neutral-700">We&apos;ll email a 6-digit code to the address this link was sent to.</p>
                  <Button type="button" onClick={() => void handleSendOtp()} disabled={busy}>
                    {busy && !confirmingStop ? 'Sending code…' : 'Send code'}
                  </Button>
                </>
              ) : (
                <form className="space-y-4" onSubmit={(e) => void handleVerifyOtp(e)}>
                  <p role="status" className="text-sm text-neutral-700">
                    Check the inbox this link was sent to. The newest code works for 10 minutes.
                  </p>
                  <Input
                    ref={otpCodeRef}
                    label="6-digit verification code"
                    name="code"
                    inputMode="numeric"
                    autoComplete="one-time-code"
                    maxLength={6}
                    required
                    value={otpCode}
                    onChange={(e) => setOtpCode(e.target.value.replace(/\D/g, '').slice(0, 6))}
                  />
                  <div className="flex flex-wrap gap-3">
                    <Button type="submit" disabled={busy || otpCode.length !== 6}>
                      {busy && !confirmingStop ? 'Verifying…' : 'Verify code & continue'}
                    </Button>
                    <Button type="button" variant="outline" onClick={() => void handleSendOtp()} disabled={busy}>
                      Send a new code
                    </Button>
                  </div>
                </form>
              )}
              <p className="text-sm text-neutral-600">
                Signing online is optional. You can give the business that sent this link a signed paper Form W-9 instead.
              </p>
              <div className="border-t border-neutral-200 pt-4">
                {confirmingStop ? (
                  <div className="space-y-3" role="group" aria-labelledby="w9-stop-link">
                    <p id="w9-stop-link" className="text-sm text-neutral-800">
                      Stop this link? We&apos;ll tell the sender it reached the wrong person.
                    </p>
                    <div className="flex flex-wrap gap-3">
                      <Button type="button" variant="danger" onClick={() => void handleStopLink()} disabled={busy}>Confirm</Button>
                      <Button type="button" variant="outline" onClick={() => setConfirmingStop(false)} disabled={busy}>Cancel</Button>
                    </div>
                  </div>
                ) : (
                  <Button type="button" variant="outline" onClick={() => setConfirmingStop(true)} disabled={busy}>
                    This wasn&apos;t meant for me
                  </Button>
                )}
              </div>
            </CardContent>
          </Card>
        )}

        {ready && request && step === 'identity' && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Step 1: Name & Federal Tax Classification (Lines 1–4)</h2></CardHeader>
            <CardContent>
              <form className="space-y-4" onSubmit={(e) => { e.preventDefault(); void moveToStep('tin'); }}>
                {error && <Alert tone="error" role="alert">{error}</Alert>}
                <Input
                  label="Line 1 — Name of entity/individual (as shown on your income tax return)"
                  name="line1_name"
                  required
                  maxLength={120}
                  value={form.line1_name}
                  onChange={(e) => updateField('line1_name', e.target.value)}
                />
                <Input
                  label="Line 2 — Business name / disregarded entity name (if different from above)"
                  name="line2_business_name"
                  maxLength={120}
                  value={form.line2_business_name || ''}
                  onChange={(e) => updateField('line2_business_name', e.target.value)}
                />
                <div>
                  <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w9-line3a">
                    Line 3a — Federal tax classification
                  </label>
                  <Select
                    id="w9-line3a"
                    name="line3a_tax_classification"
                    value={form.line3a_tax_classification}
                    onChange={(e) => updateField('line3a_tax_classification', e.target.value as W9TaxClassification)}
                  >
                    {CLASSIFICATIONS.map((opt) => (
                      <option key={opt.value} value={opt.value}>{opt.label}</option>
                    ))}
                  </Select>
                  {form.line3a_tax_classification === 'individual_sole_proprietor' && (
                    <p className="mt-1 text-sm text-neutral-600">For a disregarded single-member LLC, select the tax classification of its owner. Use this option if the owner is an individual.</p>
                  )}
                </div>
                {form.line3a_tax_classification === 'llc' && (
                  <div>
                    <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w9-llc-code">
                      LLC tax classification code (C = C corporation, S = S corporation, P = Partnership)
                    </label>
                    <Select
                      id="w9-llc-code"
                      name="line3a_llc_tax_code"
                      required
                      value={form.line3a_llc_tax_code || ''}
                      onChange={(e) => updateField('line3a_llc_tax_code', e.target.value as 'C' | 'S' | 'P' | '')}
                    >
                      <option value="">Select code…</option>
                      <option value="C">C — C corporation</option>
                      <option value="S">S — S corporation</option>
                      <option value="P">P — Partnership</option>
                    </Select>
                  </div>
                )}
                {form.line3a_tax_classification === 'other' && (
                  <Input
                    label="Line 3a — Other tax classification description"
                    name="line3a_other_description"
                    required
                    maxLength={100}
                    value={form.line3a_other_description || ''}
                    onChange={(e) => updateField('line3a_other_description', e.target.value)}
                  />
                )}
                {showLine3b && (
                  <label className="flex items-start gap-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">
                    <input
                      type="checkbox"
                      className="mt-1 h-4 w-4 rounded border-neutral-300"
                      checked={form.line3b_foreign_partners}
                      onChange={(e) => updateField('line3b_foreign_partners', e.target.checked)}
                    />
                    <span>
                      <strong>Line 3b:</strong> Check this box if you have any foreign partners, owners, or beneficiaries (when providing this form to a partnership, trust, or estate in which you have an ownership interest).
                    </span>
                  </label>
                )}
                <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
                  <Input
                    label="Line 4 — Exempt payee code (optional, 1–13)"
                    name="line4_exempt_payee_code"
                    maxLength={2}
                    value={form.line4_exempt_payee_code || ''}
                    onChange={(e) => updateField('line4_exempt_payee_code', e.target.value)}
                  />
                  <Input
                    label="Line 4 — FATCA exemption code (optional, A–M)"
                    name="line4_fatca_exemption_code"
                    maxLength={1}
                    value={form.line4_fatca_exemption_code || ''}
                    onChange={(e) => updateField('line4_fatca_exemption_code', e.target.value.toUpperCase())}
                  />
                </div>
                <div className="flex justify-end">
                  <Button type="submit" disabled={busy}>Continue to Address &amp; TIN</Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {ready && request && step === 'tin' && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Step 2: Address &amp; Part I Taxpayer Identification Number</h2></CardHeader>
            <CardContent>
              <form className="space-y-4" onSubmit={(e) => { e.preventDefault(); void moveToStep('certify'); }}>
                {error && <Alert tone="error" role="alert">{error}</Alert>}
                <Input
                  label="Line 5 — Address (number, street, and apt. or suite no.)"
                  name="line5_address"
                  required
                  maxLength={150}
                  value={form.line5_address}
                  onChange={(e) => updateField('line5_address', e.target.value)}
                />
                <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
                  <Input
                    label="Line 6 — City"
                    name="line6_city"
                    required
                    maxLength={80}
                    value={form.line6_city}
                    onChange={(e) => updateField('line6_city', e.target.value)}
                  />
                  <Input
                    label="State / Territory"
                    name="line6_state"
                    required
                    maxLength={2}
                    value={form.line6_state}
                    onChange={(e) => updateField('line6_state', e.target.value.toUpperCase())}
                  />
                  <Input
                    label="ZIP code"
                    name="line6_zip"
                    required
                    maxLength={10}
                    value={form.line6_zip}
                    onChange={(e) => updateField('line6_zip', e.target.value)}
                  />
                </div>
                <Input
                  label="Line 7 — Account number(s) here (optional)"
                  name="line7_account_numbers"
                  maxLength={120}
                  value={form.line7_account_numbers || ''}
                  onChange={(e) => updateField('line7_account_numbers', e.target.value)}
                />

                <div className="space-y-3 rounded-xl border border-neutral-200 p-4">
                  <h3 className="text-sm font-semibold text-neutral-900">Part I — Taxpayer Identification Number (TIN)</h3>
                  <div>
                    <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w9-tin-type">TIN type</label>
                    <Select
                      id="w9-tin-type"
                      name="tin_type"
                      value={form.tin_type}
                      onChange={(e) => updateField('tin_type', e.target.value as W9TinType)}
                    >
                      {!isEntity && <option value="ssn">Social security number (SSN)</option>}
                      {!isEntity && <option value="itin">Individual taxpayer identification number (ITIN)</option>}
                      <option value="ein">Employer identification number (EIN)</option>
                      <option value="applied_for">Applied For (I have applied for or intend to apply for a TIN soon)</option>
                    </Select>
                  </div>
                  {form.tin_type === 'applied_for' ? (
                    <Alert tone="warning">
                      Select <strong>Applied For</strong> if you have applied for a taxpayer ID or plan to apply soon. Submit a new W-9 once you receive your number.
                    </Alert>
                  ) : (
                    <div className="space-y-2">
                    <Input
                      id="w9-tin"
                      label={form.tin_type === 'ein' ? 'Employer Identification Number (XX-XXXXXXX)' : form.tin_type === 'itin' ? 'ITIN (9XX-XX-XXXX)' : 'Social Security Number (XXX-XX-XXXX)'}
                      name="tin"
                      type={showTin ? 'text' : 'password'}
                      inputMode="numeric"
                      autoComplete="off"
                      required
                      maxLength={11}
                      value={form.tin || ''}
                      onChange={(e) => updateField('tin', e.target.value)}
                    />
                    <Button type="button" variant="outline" size="sm" aria-controls="w9-tin" onClick={() => setShowTin((visible) => !visible)}>
                      {showTin ? 'Hide taxpayer ID' : 'Show taxpayer ID'}
                    </Button>
                    </div>
                  )}
                </div>

                <div className="flex flex-wrap justify-between gap-3">
                  <Button type="button" variant="outline" onClick={() => void moveToStep('identity')} disabled={busy}>Back</Button>
                  <Button type="submit" disabled={busy}>Continue to Part II Certification</Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {ready && request && step === 'certify' && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Step 3: Part II Certification</h2></CardHeader>
            <CardContent>
              <form className="space-y-4" onSubmit={(e) => void handlePreview(e)}>
                {error && <Alert tone="error" role="alert">{error}</Alert>}

                <fieldset className="space-y-2 rounded-xl border border-neutral-200 p-4">
                  <legend className="px-1 text-sm font-semibold text-neutral-900">
                    Are you a U.S. citizen or other U.S. person (Part II item 3)?
                  </legend>
                  <label className="flex items-center gap-2 text-sm text-neutral-800">
                    <input
                      type="radio"
                      name="us_person"
                      checked={form.us_person_certified === true}
                      onChange={() => updateField('us_person_certified', true)}
                    />
                    Yes — I am a U.S. citizen or other U.S. person
                  </label>
                  <label className="flex items-center gap-2 text-sm text-neutral-800">
                    <input
                      type="radio"
                      name="us_person"
                      checked={form.us_person_certified === false}
                      onChange={() => updateField('us_person_certified', false)}
                    />
                    No — I am a foreign person or foreign entity
                  </label>
                </fieldset>

                {form.us_person_certified === false ? (
                  <Alert tone="warning" role="alert">
                    <p className="font-semibold">Do not use Form W-9 — furnish Form W-8 or Form 8233 instead</p>
                    <p className="mt-1">
                      Form W-9 is only for U.S. citizens and other U.S. persons. Because you cannot certify U.S. person status under Part II item 3, stop here and give <strong>{request.company_name}</strong> a signed paper copy of the appropriate form:
                    </p>
                    <ul className="mt-2 list-disc space-y-1 pl-5">
                      <li><strong>Form W-8BEN</strong> — foreign individuals</li>
                      <li><strong>Form W-8BEN-E</strong> — foreign entities</li>
                      <li><strong>Form 8233</strong> — nonresident alien individuals claiming a tax treaty exemption for personal services</li>
                    </ul>
                  </Alert>
                ) : (
                  <>
                    <div className="space-y-2 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm leading-6 text-neutral-900">
                      <CertificationText text={request.ceremony.certification_text} strikeItem2={form.backup_withholding_item2_struck} />
                      {form.backup_withholding_item2_struck && (
                        <p className="text-xs font-medium text-amber-800">Item 2 is crossed out because you indicated IRS backup withholding applies.</p>
                      )}
                    </div>

                    <label className="flex items-start gap-3 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-neutral-900">
                      <input
                        type="checkbox"
                        className="mt-1 h-4 w-4 rounded border-neutral-300"
                        checked={form.backup_withholding_item2_struck}
                        onChange={(e) => updateField('backup_withholding_item2_struck', e.target.checked)}
                      />
                      <span>
                        I have been notified by the IRS that I am currently subject to backup withholding (cross out item 2 above).
                      </span>
                    </label>
                  </>
                )}

                <div className="flex flex-wrap justify-between gap-3">
                  <Button type="button" variant="outline" onClick={() => void moveToStep('tin')} disabled={busy}>Back</Button>
                  <Button type="submit" disabled={busy || !form.us_person_certified}>
                    {busy ? 'Preparing review…' : 'Review & Sign Form W-9'}
                  </Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {ready && request && step === 'sign' && preview && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Review &amp; Sign Form W-9</h2></CardHeader>
            <CardContent>
              <form className="space-y-5" onSubmit={(e) => void handleSign(e)}>
                {error && <Alert tone="error" role="alert">{error}</Alert>}

                <dl className="grid grid-cols-1 gap-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm sm:grid-cols-2">
                  <div>
                    <dt className="text-neutral-500">Line 1 name</dt>
                    <dd className="break-words font-medium text-neutral-900">{String(preview.canonical_payload.line1_name || '')}</dd>
                  </div>
                  {Boolean(preview.canonical_payload.line2_business_name) && (
                    <div>
                      <dt className="text-neutral-500">Line 2 business / DBA</dt>
                      <dd className="break-words font-medium text-neutral-900">{String(preview.canonical_payload.line2_business_name)}</dd>
                    </div>
                  )}
                  <div>
                    <dt className="text-neutral-500">Federal tax classification</dt>
                    <dd className="font-medium text-neutral-900">
                      {CLASSIFICATIONS.find((c) => c.value === preview.canonical_payload.line3a_tax_classification)?.label}
                      {preview.canonical_payload.line3a_llc_tax_code ? ` (${String(preview.canonical_payload.line3a_llc_tax_code)})` : ''}
                    </dd>
                  </div>
                  <div>
                    <dt className="text-neutral-500">Taxpayer ID (masked)</dt>
                    <dd className="font-medium text-neutral-900">
                      {String(preview.canonical_payload.tin_type || '').toUpperCase()} · {preview.masked_tin || 'Applied For'}
                    </dd>
                  </div>
                  <div className="sm:col-span-2">
                    <dt className="text-neutral-500">Address</dt>
                    <dd className="break-words font-medium text-neutral-900">
                      {String(preview.canonical_payload.line5_address || '')}, {String(preview.canonical_payload.line6_city || '')}, {String(preview.canonical_payload.line6_state || '')} {String(preview.canonical_payload.line6_zip || '')}
                    </dd>
                  </div>
                </dl>
                {preview.canonical_payload.backup_withholding_item2_struck === true && (
                  <Badge variant="warning">Part II item 2 crossed out (backup withholding)</Badge>
                )}

                <div className="space-y-3 rounded-xl border border-neutral-300 bg-white p-4 text-sm leading-6 text-neutral-900">
                  <CertificationText text={preview.ceremony.certification_text} strikeItem2={preview.canonical_payload.backup_withholding_item2_struck === true} />
                  {preview.canonical_payload.backup_withholding_item2_struck === true && (
                    <p className="font-semibold text-amber-800">Note: Item 2 above is crossed out on your signed Form W-9.</p>
                  )}
                  <p className="border-t border-neutral-200 pt-3 text-neutral-700">{preview.ceremony.program_notice}</p>
                </div>

                <Input
                  label="Type your full legal name"
                  name="typed_name"
                  required
                  maxLength={120}
                  autoComplete="off"
                  value={typedName}
                  onChange={(e) => setTypedName(e.target.value)}
                />
                {isEntity && (
                  <Input
                    label="Authorized signer title (for example Owner, Member, President)"
                    name="signer_title"
                    required
                    maxLength={80}
                    autoComplete="off"
                    value={signerTitle}
                    onChange={(e) => setSignerTitle(e.target.value)}
                  />
                )}

                <div className="flex flex-wrap justify-between gap-3">
                  <Button type="button" variant="outline" onClick={() => setStep('certify')} disabled={busy}>
                    Edit entries
                  </Button>
                  <Button type="submit" disabled={busy || verificationExpired || !typedName.trim() || (isEntity && !signerTitle.trim())}>
                    {busy ? 'Signing…' : 'Sign Form W-9'}
                  </Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {ready && request && step === 'receipt' && receipt && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Form W-9 received</h2></CardHeader>
            <CardContent className="space-y-3 text-sm text-neutral-700">
              <Alert tone="success" role="status">
                We received your electronically signed Form W-9 for <strong>{request.company_name}</strong> on {formatDate(receipt.received_on)}.
              </Alert>
              <p>
                Taxpayer ID on file: <strong>{receipt.applied_for ? 'Applied For (awaiting taxpayer ID)' : receipt.masked_tin}</strong>
              </p>
              {receipt.backup_withholding_item2_struck && (
                <p className="text-amber-800">Part II item 2 was recorded as crossed out (backup withholding).</p>
              )}
              <p>Cornerstone Payroll will review your submission. You may close this window now.</p>
            </CardContent>
          </Card>
        )}
    </PageShell>
  );
}
