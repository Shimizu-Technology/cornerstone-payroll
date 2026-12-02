import { useEffect, useRef, useState, type FormEvent } from 'react';
import { useLocation } from 'react-router';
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
  type PublicW9InviteInfo,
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

export function PublicW9SignPage() {
  const { hash } = useLocation();
  const token = new URLSearchParams(hash.slice(1)).get('t') ?? '';
  const [invite, setInvite] = useState<PublicW9InviteInfo>();
  const [loadError, setLoadError] = useState('');
  const [step, setStep] = useState<Step>('verify');
  const [otpSent, setOtpSent] = useState(false);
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
  const signingRef = useRef(false);

  useEffect(() => {
    if (!token) {
      setLoadError('Form W-9 invite link is missing.');
      return;
    }
    const controller = new AbortController();
    void publicW9Api.getInvite(token, controller.signal)
      .then(({ data }) => {
        if (!controller.signal.aborted) setInvite(data);
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) setLoadError(errorMessage(err));
      });
    return () => controller.abort();
  }, [token]);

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

  async function handleSendOtp() {
    setBusy(true);
    setError('');
    try {
      await publicW9Api.sendOtp(token);
      setOtpSent(true);
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  async function handleVerifyOtp(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setError('');
    try {
      const { data } = await publicW9Api.verifyOtp(token, otpCode.trim());
      setSessionToken(data.session_token);
      if (!recoveryStep) setForm((prev) => ({
        ...prev,
        line1_name: data.prefill.line1_name || prev.line1_name,
        line2_business_name: data.prefill.line2_business_name || prev.line2_business_name,
        line3a_tax_classification: data.prefill.line3a_tax_classification || prev.line3a_tax_classification,
        tin_type: data.prefill.line3a_tax_classification && data.prefill.line3a_tax_classification !== 'individual_sole_proprietor' ? 'ein' : prev.tin_type,
        line5_address: data.prefill.line5_address || prev.line5_address,
        line6_city: data.prefill.line6_city || prev.line6_city,
        line6_state: data.prefill.line6_state || prev.line6_state,
        line6_zip: data.prefill.line6_zip || prev.line6_zip,
      }));
      setStep(recoveryStep ?? 'identity');
      setRecoveryStep(undefined);
      setVerificationExpired(false);
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  async function moveToStep(next: Step) {
    setError('');
    if (sessionToken) {
      try {
        await publicW9Api.recordStep(token, sessionToken, next);
      } catch (err) {
        handleSigningError(err);
        return;
      }
    }
    setStep(next);
  }

  function handleSigningError(err: unknown) {
    if (err instanceof ApiError && err.status === 401) setVerificationExpired(true);
    if (err instanceof ApiError && err.status === 409) {
      setPreview(undefined);
      setStep('certify');
    }
    setError(errorMessage(err));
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
    setBusy(true);
    setError('');
    try {
      const { data } = await publicW9Api.preview(token, sessionToken, form);
      setPreview(data);
      setStep('sign');
    } catch (err) {
      handleSigningError(err);
    } finally {
      setBusy(false);
    }
  }

  async function handleSign(event: FormEvent) {
    event.preventDefault();
    if (!preview || signingRef.current) return;
    signingRef.current = true;
    setBusy(true);
    setError('');
    try {
      const { data } = await publicW9Api.sign(token, sessionToken, {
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
    } catch (err) {
      handleSigningError(err);
    } finally {
      signingRef.current = false;
      setBusy(false);
    }
  }

  return (
    <main className="min-h-screen bg-neutral-50 px-4 py-6 sm:py-10">
      <div className="mx-auto w-full max-w-2xl space-y-5">
        <header className="space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            <h1 className="text-xl font-semibold text-neutral-900 sm:text-2xl">Form W-9 (Rev. March 2024)</h1>
            {invite?.demo_company && <Badge variant="warning">Demo</Badge>}
          </div>
          {invite && (
            <p className="text-sm text-neutral-600">
              Requested by <strong className="text-neutral-900">{invite.company_name}</strong> ·{' '}
              <a className="underline text-primary-700" href={invite.official_form_url} target="_blank" rel="noreferrer">
                Official IRS Form W-9 PDF
              </a>
            </p>
          )}
        </header>

        {loadError && <Alert tone="error" role="alert">{loadError}</Alert>}
        {!invite && !loadError && <p role="status" className="text-sm text-neutral-600">Loading Form W-9 request…</p>}

        {verificationExpired && (
          <Alert tone="warning">
            <p>Your verification expired. Verify your email again to continue with the entries on this page.</p>
            <Button type="button" variant="outline" className="mt-2" onClick={recoverVerification}>Verify email again</Button>
          </Alert>
        )}

        {invite && step === 'verify' && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Verify your email</h2></CardHeader>
            <CardContent className="space-y-4">
              <p className="text-sm text-neutral-700">{invite.paper_alternative_notice}</p>
              <p className="text-sm text-neutral-700">
                To open your Form W-9, send a one-time 6-digit verification code to <strong>{invite.masked_email}</strong>.
              </p>
              {error && <Alert tone="error" role="alert">{error}</Alert>}
              {!otpSent ? (
                <Button type="button" onClick={() => void handleSendOtp()} disabled={busy || invite.otp_locked_out}>
                  {busy ? 'Sending code…' : 'Send 6-digit verification code'}
                </Button>
              ) : (
                <form className="space-y-4" onSubmit={(e) => void handleVerifyOtp(e)}>
                  <Alert tone="info" role="status">A 6-digit verification code was sent to {invite.masked_email}. It expires in 10 minutes.</Alert>
                  <Input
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
                      {busy ? 'Verifying…' : 'Verify code & continue'}
                    </Button>
                    <Button type="button" variant="outline" onClick={() => void handleSendOtp()} disabled={busy}>
                      Resend code
                    </Button>
                  </div>
                </form>
              )}
            </CardContent>
          </Card>
        )}

        {invite && step === 'identity' && (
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
                  <Button type="submit">Continue to Address &amp; TIN</Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {invite && step === 'tin' && (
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
                  <Button type="button" variant="outline" onClick={() => void moveToStep('identity')}>Back</Button>
                  <Button type="submit">Continue to Part II Certification</Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {invite && step === 'certify' && (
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
                      Form W-9 is only for U.S. citizens and other U.S. persons. Because you cannot certify U.S. person status under Part II item 3, stop here and give <strong>{invite.company_name}</strong> a signed paper copy of the appropriate form:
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
                      <p className="font-semibold">Under penalties of perjury, I certify that:</p>
                      <ol className="list-decimal space-y-2 pl-5">
                        <li>The number shown on this form is my correct taxpayer identification number (or I am waiting for a number to be issued to me); and</li>
                        <li className={form.backup_withholding_item2_struck ? 'line-through text-neutral-500' : ''}>
                          I am not subject to backup withholding because (a) I am exempt from backup withholding, or (b) I have not been notified by the Internal Revenue Service (IRS) that I am subject to backup withholding as a result of a failure to report all interest or dividends, or (c) the IRS has notified me that I am no longer subject to backup withholding; and
                        </li>
                        <li>I am a U.S. citizen or other U.S. person (defined below); and</li>
                        <li>The FATCA code(s) entered on this form (if any) indicating that I am exempt from FATCA reporting is correct.</li>
                      </ol>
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
                  <Button type="button" variant="outline" onClick={() => void moveToStep('tin')}>Back</Button>
                  <Button type="submit" disabled={busy || !form.us_person_certified}>
                    {busy ? 'Preparing review…' : 'Review & Sign Form W-9'}
                  </Button>
                </div>
              </form>
            </CardContent>
          </Card>
        )}

        {invite && step === 'sign' && preview && (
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
                  <p className="whitespace-pre-line">{preview.ceremony.certification_text}</p>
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

        {invite && step === 'receipt' && receipt && (
          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Form W-9 received</h2></CardHeader>
            <CardContent className="space-y-3 text-sm text-neutral-700">
              <Alert tone="success" role="status">
                We received your electronically signed Form W-9 for <strong>{invite.company_name}</strong> on {formatDate(receipt.received_on)}.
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
      </div>
    </main>
  );
}
