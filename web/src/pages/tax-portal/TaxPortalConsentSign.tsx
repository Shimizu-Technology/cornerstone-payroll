import { useEffect, useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link, useNavigate, useParams } from 'react-router';
import { ArrowLeft } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { ConsentText } from '@/components/tax-portal/ConsentText';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ViewOnlyNotice } from '@/components/tax-portal/ViewOnlyNotice';
import { CONSENT_PURPOSE_LABELS, PORTAL_CONSENTS_PATH, PORTAL_SHARE_PURPOSE, portalPath } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import {
  isViewOnlyLink, TAX_PORTAL_SHARE_RELATIONSHIPS, taxPortalApi, type TaxPortalConsentForm, type TaxPortalConsentSignInput, type TaxPortalShareRelationship,
} from '@/services/tax-portal';

const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

function signProblem(error: unknown): string {
  const code = error instanceof ApiError && error.data && typeof error.data === 'object' ? (error.data as { code?: unknown }).code : undefined;
  switch (code) {
    case 'tax_consent_form_changed': return 'Your tax preparer updated this consent while you were reading it. The new text is shown below; read it, then sign again.';
    case 'tax_consent_already_active': return 'You already have an active consent with these same details, so nothing new was signed.';
    case 'tax_consent_recipient_email_invalid': return 'Check the person’s email, for example name@example.com. Nothing was signed.';
    case 'tax_consent_recipient_relationship_invalid': return 'Choose how the person is related to you. Nothing was signed.';
    case 'portal_view_only_link':
    case 'portal_authority_insufficient': return 'This sign-in can’t sign this consent for this profile. Nothing was signed.';
    default: return error instanceof ApiError && error.status === 422 && error.message ? `${error.message}. Nothing was signed.` : 'The consent couldn’t be signed. Nothing was signed; try again.';
  }
}

const CARD = 'space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 text-base sm:p-6';
const STEP_TITLE = 'text-lg font-bold text-neutral-950';

/**
 * One consent form, read and signed on its own page (Rev. Proc. 2013-14): the
 * firm's full text at 12-point type or larger, the taxpayer's typed name and
 * an unticked box they tick themselves, and a plain way to decline.
 *
 * Section 5.03 of that Rev. Proc. lets a consent take more than one screen, but
 * everything the preparer puts on them may only be about this one consent, and
 * the taxpayer signs on the screens that hold the whole text. So who it's for
 * comes before the text, the signature right after it, and nothing else is here.
 */
export function TaxPortalConsentSign(): ReactElement {
  const link = useActingLink();
  const { branding } = useTaxPortalSession();
  const { formId = '' } = useParams();
  const navigate = useNavigate();
  const fieldId = useId();
  const [form, setForm] = useState<TaxPortalConsentForm | null>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [name, setName] = useState('');
  const [agreed, setAgreed] = useState(false);
  const [scope, setScope] = useState<'client' | 'year'>('client');
  const [year, setYear] = useState('');
  const [recipient, setRecipient] = useState('');
  const [email, setEmail] = useState('');
  const [relationship, setRelationship] = useState<TaxPortalShareRelationship | ''>('');
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [attempted, setAttempted] = useState(0);
  const [problem, setProblem] = useState<string>();
  const [busy, setBusy] = useState(false);
  const viewOnly = isViewOnlyLink(link);
  const formRef = useRef<HTMLFormElement>(null);
  const back = portalPath(PORTAL_CONSENTS_PATH, link.id);

  useEffect(() => {
    if (viewOnly) return undefined;
    const controller = new AbortController();
    setFailed(false);
    taxPortalApi.consents(link.id, controller.signal)
      .then((response) => {
        if (controller.signal.aborted) return;
        const next = response.consent_forms.find((item) => item.id === formId) ?? null;
        setForm(next);
        if (next?.scope === 'year') setScope('year');
      })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [link.id, formId, viewOnly, attempt]);

  // The boxes at the top are far above the button, so a press that finds one empty goes to it.
  useEffect(() => {
    if (Object.values(errors).some(Boolean)) formRef.current?.querySelector<HTMLElement>('[aria-invalid="true"]')?.focus();
  }, [attempted]); // eslint-disable-line react-hooks/exhaustive-deps

  const backLink = (
    <Link to={back} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-semibold text-neutral-700 hover:text-neutral-950">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />Sharing
    </Link>
  );

  if (viewOnly) return <div className="space-y-4">{backLink}<ViewOnlyNotice /></div>;
  if (failed) {
    return (
      <div className="space-y-4">
        {backLink}
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>This consent couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      </div>
    );
  }
  if (form === undefined) return <LoadingRegion label="Loading the consent" className="space-y-3"><Skeleton className="h-8 w-2/3" /><Skeleton className="h-64 w-full" /></LoadingRegion>;
  if (!form || !form.can_sign || !form.preview_text) {
    return (
      <div className="space-y-4">
        {backLink}
        <Alert tone="warning">
          {form && !form.preview_text
            ? 'This consent needs details only your tax preparer can fill in. Ask them for it.'
            : 'This consent isn’t available for you to sign on this profile.'}
        </Alert>
      </div>
    );
  }

  const copy = CONSENT_PURPOSE_LABELS[form.purpose_key];
  const yearScope = form.scope === 'year' || (form.scope === 'client_or_year' && scope === 'year');

  // Letting someone see the profile: the firm needs to know whom to invite.
  const sharing = form.purpose_key === PORTAL_SHARE_PURPOSE;
  const hasDetails = form.scope === 'client_or_year' || yearScope || form.recipient_required || sharing;
  const firm = branding?.name ?? 'Your tax preparer';

  // A corrected answer stops showing its old problem.
  const answered = (field: string) => setErrors((current) => (current[field] ? { ...current, [field]: '' } : current));

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (busy) return;
    const nextErrors: Record<string, string> = {};
    if (!name.trim()) nextErrors.name = 'Type your full name to sign.';
    if (!agreed) nextErrors.agreed = 'Tick the box to show you agree, or choose Don’t sign.';
    if (form.recipient_required && !recipient.trim()) nextErrors.recipient = 'Enter the name of the person who gets access.';
    if (sharing && !EMAIL.test(email.trim())) nextErrors.email = 'Enter their email, for example name@example.com.';
    if (sharing && !relationship) nextErrors.relationship = 'Choose how they’re related to you.';
    if (yearScope && !/^\d{4}$/.test(year.trim())) nextErrors.year = 'Enter the four-digit tax year, for example 2026.';
    setErrors(nextErrors);
    setAttempted((value) => value + 1);
    if (Object.keys(nextErrors).length > 0) return;

    const input: TaxPortalConsentSignInput = {
      typed_signature_name: name.trim(),
      affirmative_consent: true,
      disclosure_version: form.disclosure_version,
      template_sha256: form.template_sha256,
      ...(yearScope ? { tax_year: Number(year.trim()) } : {}),
      ...(form.recipient_required ? { recipient_name: recipient.trim() } : {}),
      ...(sharing && relationship ? { recipient_email: email.trim(), recipient_relationship: relationship } : {}),
    };
    setBusy(true);
    setProblem(undefined);
    try {
      const consent = await taxPortalApi.signConsent(link.id, form.id, input);
      navigate(portalPath(`${PORTAL_CONSENTS_PATH}/${consent.id}`, link.id, { signed: sharing ? 'share' : '1' }));
    } catch (error) {
      setProblem(signProblem(error));
      if (error instanceof ApiError && error.status === 409) {
        setAgreed(false);
        setAttempt((value) => value + 1);
      }
    } finally {
      setBusy(false);
    }
  };

  const readStep = hasDetails ? 2 : 1;
  // The text above is the firm's own, with a sample in the places that change. This says what goes there.
  const pickedYear = yearScope && /^\d{4}$/.test(year.trim()) ? `tax year ${year.trim()} only` : yearScope ? 'only the tax year from step 1' : '';
  const pickedPerson = form.recipient_required ? recipient.trim() || 'the person from step 1' : '';
  const filledIn = [pickedPerson, pickedYear].filter(Boolean).join(' and ');
  return (
    <form ref={formRef} noValidate onSubmit={(event) => { void submit(event); }} className="space-y-6">
      {backLink}
      <div>
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">{sharing ? 'Share with someone' : copy?.title ?? form.title}</h1>
        {sharing ? (
          <div className="mt-2 space-y-1 text-base leading-7 text-neutral-800">
            <p>This lets one person you choose look at your returns and papers here. They can’t change, send or sign anything.</p>
            <p>You don’t have to do this. Your return is prepared the same either way, and you can stop it any time.</p>
          </div>
        ) : (
          <p className="mt-1 text-base leading-7 text-neutral-700">
            Read the whole consent below. You don’t have to sign it, and your return is prepared the same either way. If you sign, you can take it back here any time.
          </p>
        )}
        {sharing && (
          <ol className="mt-3 list-decimal space-y-1 pl-6 text-base leading-7 text-neutral-800" aria-label="What happens">
            <li>Say who it’s for.</li>
            <li>Read the form, then sign it.</li>
            <li>{firm} invites them. They see nothing until they accept.</li>
          </ol>
        )}
      </div>

      {hasDetails && (
        <section aria-labelledby={`${fieldId}-details`} className={CARD}>
          <h2 id={`${fieldId}-details`} className={STEP_TITLE}>1. {form.recipient_required || sharing ? 'Who it’s for' : 'What it covers'}</h2>
          {form.recipient_required && (
            <Input label={sharing ? 'Their full name' : 'Name of the person who gets access'} value={recipient} maxLength={200} error={errors.recipient} onChange={(event) => { setRecipient(event.target.value); answered('recipient'); }} className="text-base" />
          )}
          {sharing && (
            <>
              <Input label="Their email" type="email" inputMode="email" autoComplete="off" value={email} maxLength={254} error={errors.email} onChange={(event) => { setEmail(event.target.value); answered('email'); }} className="text-base" />
              <Select
                label="How are they related to you?"
                value={relationship}
                error={errors.relationship}
                placeholder="Choose one"
                options={Object.entries(TAX_PORTAL_SHARE_RELATIONSHIPS).map(([value, label]) => ({ value, label }))}
                onChange={(event) => { setRelationship(event.target.value as TaxPortalShareRelationship | ''); answered('relationship'); }}
                className="text-base"
              />
            </>
          )}
          {form.scope === 'client_or_year' && (
            <fieldset className="space-y-2">
              <legend className="text-sm font-semibold text-neutral-800">{sharing ? 'Which years can they see?' : 'What does it cover?'}</legend>
              {(['client', 'year'] as const).map((value) => (
                <label key={value} className="flex min-h-11 items-center gap-3 text-base">
                  <input type="radio" name={`${fieldId}-scope`} value={value} checked={scope === value} onChange={() => setScope(value)} className="h-5 w-5" />
                  {value === 'client' ? 'All tax years' : 'One tax year'}
                </label>
              ))}
            </fieldset>
          )}
          {yearScope && (
            <Input label="Tax year" inputMode="numeric" maxLength={4} value={year} error={errors.year} onChange={(event) => { setYear(event.target.value); answered('year'); }} className="text-base" />
          )}
        </section>
      )}

      <section aria-labelledby={`${fieldId}-read`} className="space-y-3">
        <h2 id={`${fieldId}-read`} className={STEP_TITLE}>{readStep}. Read the form</h2>
        <ConsentText text={form.preview_text} label="Full text of the consent" />
        <p className="text-sm text-neutral-600">Version {form.disclosure_version}. Where it shows sample signature details, your own name and today’s date are used when you sign.{filledIn && ` Your signed copy will name ${filledIn}.`}</p>
      </section>

      <section aria-labelledby={`${fieldId}-sign`} className={CARD}>
        <h2 id={`${fieldId}-sign`} className={STEP_TITLE}>{readStep + 1}. Sign it</h2>
        <Input label="Type your full name to sign" autoComplete="name" value={name} maxLength={200} error={errors.name} onChange={(event) => { setName(event.target.value); answered('name'); }} className="text-base" />
        <div className="space-y-1">
          <label className="flex items-start gap-3 text-base leading-7 text-neutral-900">
            <input
              type="checkbox"
              checked={agreed}
              onChange={(event) => { setAgreed(event.target.checked); answered('agreed'); }}
              aria-invalid={errors.agreed ? 'true' : 'false'}
              aria-describedby={errors.agreed ? `${fieldId}-agreed-error` : undefined}
              className="mt-1 h-6 w-6 shrink-0"
            />
            <span>I have read this consent and I agree to it. Typing my name above is my electronic signature.</span>
          </label>
          {errors.agreed && <p id={`${fieldId}-agreed-error`} className="text-sm text-danger-600">{errors.agreed}</p>}
        </div>
        {problem && <Alert tone="error">{problem}</Alert>}
        <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
          <Button type="button" variant="ghost" size="lg" disabled={busy} onClick={() => navigate(back)}>Don’t sign</Button>
          <Button type="submit" size="lg" loading={busy} loadingLabel="Signing…">Sign consent</Button>
        </div>
      </section>
    </form>
  );
}
