// Sign-up, claim and reactivation (M4-2), on the routes the API's invite
// links use (EmployeeLinks::AppUrl):
// - /activate: a new person. The invite link's token (or a printed code),
//   date of birth and SSN last 4, then their email, sent as one check. Then
//   Clerk's own sign-up opens from the invitation URL the API returns, on
//   /sign-up, and /sign-up/done binds the new login (/auth/me). Where the
//   employer allows it, a phone number and password instead of the email: then
//   signing in with them and a text code, on /sign-up/phone, and the same /sign-up/done
//   (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
// - /claim: someone who already has a login signs in, then the same check
//   plus step-up adds the employee access to that login.
// - /reactivate: a rehired employee's old login, the same way.
// Every failed check shows one message. None says whether a person, an email
// or an invite exists, and a paused invite looks the same as a wrong detail.
import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { ChevronLeft } from 'lucide-react';
import { Link, Navigate, useLocation, useNavigate } from 'react-router';
import { createEmployeeApi, EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError, StepUpCancelledError, type EmployeeApi } from './api';
import { askManager } from './brand';
import { API_BASE_URL } from './config';
import { useEmployeeTerms, type EmployeeTerms } from './terms';
import type { IdentityCheck } from './contracts';
import { useBrand, useEmployeeAuth } from './contexts';
import { CantSignIn } from './help';
import { useDocumentTitle, useSignOut } from './hooks';
import { PhoneSignInForm } from './phoneSignIn';
import { TwoStepScreen, type TwoStepAuto } from './StateScreens';
import { PAPERLESS_PATH } from './paperlessState';
import { abandonSignUp, birthDate, currentInviteToken, forgetInviteToken, normalizeCode, rateLimitedText, signInPhone, takeInviteToken } from './signupState';
import { BrandMark, EmpButton, Field, FormMessage } from './ui';
import { usePhoneOffered } from './usePhoneOffered';

// ---------- Identity fields ----------

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

interface IdentityDraft {
  code: string;
  month: string;
  day: string;
  year: string;
  ssnLast4: string;
  /** Signing up for a business contractor: its EIN replaces date of birth and SSN. */
  business: boolean;
  ein: string;
}

const EMPTY_DRAFT: IdentityDraft = { code: '', month: '', day: '', year: '', ssnLast4: '', business: false, ein: '' };

type IdentityProblems = Partial<Record<'code' | 'birth' | 'ssn' | 'ein', string>>;

function checkDraft(draft: IdentityDraft, token: string | null): { check: IdentityCheck | null; problems: IdentityProblems } {
  const problems: IdentityProblems = {};
  const code = normalizeCode(draft.code);
  if (!token && code.length !== 10) problems.code = 'Enter the 10-letter code from your printed sheet.';
  if (draft.business) {
    if (draft.ein.length !== 9) problems.ein = 'Enter all 9 digits of the business’s EIN.';
    if (Object.keys(problems).length > 0) return { check: null, problems };
    return { check: token ? { token, ein: draft.ein } : { code, ein: draft.ein }, problems };
  }
  const dateOfBirth = birthDate(draft);
  if (!dateOfBirth) problems.birth = 'Enter your full date of birth.';
  if (!/^\d{4}$/.test(draft.ssnLast4)) problems.ssn = 'Enter the last 4 digits.';
  if (Object.keys(problems).length > 0 || !dateOfBirth) return { check: null, problems };
  return { check: token ? { token, dateOfBirth, ssnLast4: draft.ssnLast4 } : { code, dateOfBirth, ssnLast4: draft.ssnLast4 }, problems };
}

function IdentityFields({ draft, setDraft, problems, token }: { draft: IdentityDraft; setDraft: (draft: IdentityDraft) => void; problems: IdentityProblems; token: string | null }): ReactElement {
  const set = (field: keyof IdentityDraft) => (event: { target: { value: string } }): void => setDraft({ ...draft, [field]: event.target.value });
  return (
    <>
      {token ? (
        <p className="emp-message emp-message-info">
          {draft.business ? 'Your invite link is ready. Enter your business’s EIN to continue.' : 'Your invite link is ready. Enter two details to continue.'}
        </p>
      ) : (
        <Field
          label="Sign-up code"
          hint="Enter the 10 letters from your sheet, with or without the hyphen."
          autoComplete="off"
          autoCapitalize="characters"
          spellCheck={false}
          value={draft.code}
          onChange={set('code')}
          error={problems.code}
          maxLength={16}
        />
      )}
      {draft.business ? (
        <Field
          label="Business EIN (Employer Identification Number)"
          hint="All 9 digits, as on your W-9. The dash is optional."
          inputMode="numeric"
          autoComplete="off"
          maxLength={16}
          value={draft.ein.length > 2 ? `${draft.ein.slice(0, 2)}-${draft.ein.slice(2)}` : draft.ein}
          onChange={(event) => setDraft({ ...draft, ein: event.target.value.replace(/\D/g, '').slice(0, 9) })}
          error={problems.ein}
          className="emp-field-short"
        />
      ) : (<>
      <fieldset className="emp-field" aria-describedby={problems.birth ? 'emp-birth-error' : undefined}>
        <legend className="emp-label">Date of birth</legend>
        <div className="emp-field-row">
          <div className="emp-field flex-[2]">
            <label htmlFor="emp-birth-month" className="emp-sublabel">Month</label>
            <select id="emp-birth-month" className="emp-input" autoComplete="bday-month" value={draft.month} onChange={set('month')} aria-invalid={problems.birth ? true : undefined}>
              <option value="">Month</option>
              {MONTHS.map((name, index) => <option key={name} value={String(index + 1)}>{name}</option>)}
            </select>
          </div>
          <div className="emp-field flex-1">
            <label htmlFor="emp-birth-day" className="emp-sublabel">Day</label>
            <input id="emp-birth-day" className="emp-input" inputMode="numeric" autoComplete="bday-day" maxLength={2} value={draft.day} onChange={set('day')} aria-invalid={problems.birth ? true : undefined} />
          </div>
          <div className="emp-field flex-[1.4]">
            <label htmlFor="emp-birth-year" className="emp-sublabel">Year</label>
            <input id="emp-birth-year" className="emp-input" inputMode="numeric" autoComplete="bday-year" maxLength={4} value={draft.year} onChange={set('year')} aria-invalid={problems.birth ? true : undefined} />
          </div>
        </div>
        {problems.birth && <p id="emp-birth-error" className="emp-field-error">{problems.birth}</p>}
      </fieldset>
      <Field
        label="Last 4 of your Social Security number"
        inputMode="numeric"
        autoComplete="off"
        maxLength={4}
        value={draft.ssnLast4}
        onChange={(event) => setDraft({ ...draft, ssnLast4: event.target.value.replace(/\D/g, '').slice(0, 4) })}
        error={problems.ssn}
        className="emp-field-short"
      />
      </>)}
      <button type="button" className="emp-link-inline emp-link-standalone" data-testid="identity-business-toggle"
        onClick={() => setDraft({ ...draft, business: !draft.business })}>
        {draft.business ? 'Signing up as a person? Use your date of birth and SSN' : 'Signing up for a business? Use its EIN instead'}
      </button>
    </>
  );
}

export function TermsCheckbox({ terms, loadFailed, reload, checked, onChange, error }: { loadFailed: boolean; reload: () => void; terms: EmployeeTerms | null | undefined; checked: boolean; onChange: (checked: boolean) => void; error?: string | null }): ReactElement | null {
  if (loadFailed) return (
    <>
      <FormMessage tone="bad">Couldn’t load the Employee App Terms. Please try again.</FormMessage>
      <EmpButton type="button" onClick={reload}>Retry loading terms</EmpButton>
    </>
  );
  if (!terms) return <FormMessage tone={terms === null ? 'bad' : 'info'}>{terms === null ? 'Sign-up is unavailable right now. Reload to try again, or contact your manager.' : 'Loading the Employee App Terms…'}</FormMessage>;
  return (
    <div className="emp-field">
      <label className="emp-check">
        <input type="checkbox" checked={checked} onChange={(event) => onChange(event.target.checked)} aria-invalid={error ? true : undefined} aria-describedby={error ? 'emp-terms-error' : undefined} />
        <span>
          I agree to the{' '}
          <a className="emp-link-inline emp-link-tap" href={terms.termsUrl} target="_blank" rel="noreferrer">{terms.title}</a>
          {' '}and{' '}
          <a className="emp-link-inline emp-link-tap" href={terms.privacyUrl} target="_blank" rel="noreferrer">Privacy Notice</a>.
        </span>
      </label>
      {error && <p id="emp-terms-error" className="emp-field-error">{error}</p>}
    </div>
  );
}

// ---------- Messages ----------

function useCompany(): string {
  const brand = useBrand();
  return brand.isFallback ? 'your employer' : brand.name;
}

/**
 * One message for every failed check: wrong code, wrong date, expired, used,
 * revoked, unknown, or paused after too many tries (the API answers all of
 * them the same way, so this can't tell them apart either).
 */
function NoMatchMessage(): ReactElement {
  const brand = useBrand();
  return (
    <FormMessage tone="bad">
      <p className="font-bold">We couldn't match those details</p>
      <p>Check them and try again. After too many tries, sign-up pauses for 24 hours to keep your pay private.</p>
      <p>{askManager(brand, 'If it still doesn\'t work, ask your manager')}</p>
    </FormMessage>
  );
}

type Failure = 'no_match' | 'rate_limited' | 'offline' | 'network' | 'server' | 'cancelled' | 'mfa_setup' | 'mfa_required' | 'signed_out' | 'terms_updated'
  | 'email_mismatch' | 'code_retired' | 'employee_app_unavailable' | 'phone_sign_in_off' | 'phone_code_only' | 'phone_unavailable';

function failureOf(error: unknown): Failure {
  if (error instanceof StepUpCancelledError) return 'cancelled';
  if (!(error instanceof EmployeeApiError)) return 'server';
  switch (error.kind) {
    case 'terms_updated': return 'terms_updated';
    case 'email_mismatch': return 'email_mismatch';
    case 'code_retired': return 'code_retired';
    case 'phone_sign_in_off': return 'phone_sign_in_off';
    case 'phone_code_only': return 'phone_code_only';
    case 'employee_app_unavailable': return 'employee_app_unavailable';
    case 'invalid':
    case 'not_found':
    case 'conflict': return 'no_match';
    case 'unauthorized': return 'signed_out';
    case 'mfa_enrollment_required': return 'mfa_setup';
    case 'mfa_required': return 'mfa_required';
    case 'rate_limited': return 'rate_limited';
    case 'offline': return 'offline';
    case 'network': return 'network';
    default: return 'server';
  }
}

/** Two-step sign-in, for a staff or client login that is also an employee. Never "couldn't match". */
function TwoStepMessage({ kind }: { kind: 'mfa_setup' | 'mfa_required' }): ReactElement {
  const { openAccountSettings } = useEmployeeAuth();
  const signOut = useSignOut();
  if (kind === 'mfa_setup') {
    return (
      <FormMessage tone="bad">
        <p className="font-bold">Set up two-step sign-in first</p>
        <p>Your account needs two-step sign-in before it can add employee access. Set it up, then try again.</p>
        <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={openAccountSettings}>Set up two-step sign-in</EmpButton>
      </FormMessage>
    );
  }
  return (
    <FormMessage tone="bad">
      <p className="font-bold">Complete two-step sign-in</p>
      <p>This account uses two-step sign-in. Sign out, then sign in again with your second step.</p>
      <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={() => { void signOut(); }}>Sign out</EmpButton>
    </FormMessage>
  );
}

/** How long a 429 asked us to wait, from its Retry-After header. */
function retryAfterOf(error: unknown): number | null {
  return error instanceof EmployeeApiError ? error.retryAfterSeconds : null;
}

function FailureMessage({ failure, cancelledText, retryAfterSeconds, onRetry }: {
  failure: Failure | null;
  cancelledText?: string;
  retryAfterSeconds?: number | null;
  onRetry?: () => void;
}): ReactElement | null {
  if (!failure) return null;
  if (failure === 'no_match') return <NoMatchMessage />;
  if (failure === 'employee_app_unavailable') {
    return (
      <FormMessage tone="bad">
        <p>{EMPLOYEE_APP_UNAVAILABLE_MESSAGE}</p>
        {onRetry && (
          <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={onRetry}>Try again</EmpButton>
        )}
      </FormMessage>
    );
  }
  if (failure === 'email_mismatch') {
    return <FormMessage tone="bad">This invite is for a different email address. Sign in with the email your employer has on file, or ask them to update it.</FormMessage>;
  }
  if (failure === 'code_retired') {
    return <FormMessage tone="bad">This sign-up code can no longer be used. Ask your employer to send an invite to your email.</FormMessage>;
  }
  if (failure === 'phone_sign_in_off') {
    return <FormMessage tone="bad">Phone sign-up isn't available for this employer. Use your email, or ask your manager.</FormMessage>;
  }
  if (failure === 'phone_unavailable') {
    return <FormMessage tone="bad">Phone sign-up isn't working right now. If trying again doesn't help, use your email or ask your manager.</FormMessage>;
  }
  if (failure === 'phone_code_only') {
    return <FormMessage tone="bad">Phone sign-up needs the printed sign-up code from your employer. Use your email, or ask your manager for a printed code.</FormMessage>;
  }
  if (failure === 'mfa_setup' || failure === 'mfa_required') return <TwoStepMessage kind={failure} />;
  if (failure === 'cancelled') return <FormMessage tone="bad">{cancelledText ?? "Not done. Confirm it's you to continue."}</FormMessage>;
  if (failure === 'signed_out') return <FormMessage tone="bad">Your sign-in ended. Sign in again, then try again.</FormMessage>;
  if (failure === 'rate_limited') return <FormMessage tone="bad">{rateLimitedText(retryAfterSeconds)}</FormMessage>;
  if (failure === 'terms_updated') return <FormMessage tone="bad">The terms were updated. Please review them again.</FormMessage>;
  if (failure === 'offline') return <FormMessage tone="bad">You're offline. Connect to Wi-Fi or data, then try again.</FormMessage>;
  if (failure === 'network') return <FormMessage tone="bad">We couldn't reach the server. Check your Wi-Fi or signal, then try again.</FormMessage>;
  return <FormMessage tone="bad">Something went wrong on our end. Try again in a minute.</FormMessage>;
}

// ---------- Frame ----------

/** Back leaves sign-up (dropping the invite token) unless `onBack` steps within the flow. */
function AuthFrame({ back, onBack, children }: { back?: string; onBack?: () => void; children: ReactNode }): ReactElement {
  const brand = useBrand();
  return (
    <main className="emp-auth emp-auth-top">
      <div className="emp-auth-bar">
        {onBack ? (
          <button type="button" className="emp-back" onClick={onBack}>
            <ChevronLeft aria-hidden="true" className="size-[26px]" />
            Back
          </button>
        ) : (
          <Link to={back ?? '/'} className="emp-back" onClick={abandonSignUp}>
            <ChevronLeft aria-hidden="true" className="size-[26px]" />
            Back
          </Link>
        )}
        <span className="flex min-w-0 items-center gap-2">
          <BrandMark />
          <span className="min-w-0 break-words font-display text-[1.06rem] font-bold leading-tight">{brand.name}</span>
        </span>
      </div>
      {children}
    </main>
  );
}

function useAnonymousApi() {
  return useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken: async () => null }), []);
}

/** "Sign in", keeping the invite token: after sign-in the person lands on /claim. */
function SignInToClaim({ children = 'Sign in', className = 'emp-link-inline emp-link-standalone' }: { children?: ReactNode; className?: string }): ReactElement {
  return <Link to="/sign-in" state={{ from: '/claim' }} className={className}>{children}</Link>;
}

// ---------- New sign-up (/activate) ----------

const EMAIL = /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/;

/**
 * Two steps on screen, one check on the API: step 1 collects the invite
 * details, step 2 the email, then both go in one POST /employee/activation.
 * A failed check comes back to step 1 with the one generic message.
 */
export function ActivateScreen(): ReactElement {
  const location = useLocation();
  // Read the token before the first render uses it.
  useState(() => takeInviteToken(location));
  const token = currentInviteToken();
  const api = useAnonymousApi();
  const company = useCompany();
  const navigate = useNavigate();
  const phoneSignInOffered = usePhoneOffered();
  // Only for a printed code: an emailed invite link is for someone with email.
  const phoneOffered = phoneSignInOffered && !token;
  const [method, setMethod] = useState<'email' | 'phone'>('email');
  const [phone, setPhone] = useState('');
  const [password, setPassword] = useState('');
  const [passwordAgain, setPasswordAgain] = useState('');
  const [step, setStep] = useState<'details' | 'email' | 'sign_in'>('details');
  const [draft, setDraft] = useState<IdentityDraft>(EMPTY_DRAFT);
  const [problems, setProblems] = useState<IdentityProblems>({});
  const [check, setCheck] = useState<IdentityCheck | null>(null);
  const [email, setEmail] = useState('');
  const [useForNotices, setUseForNotices] = useState(false);
  const [agreed, setAgreed] = useState(false);
  const { terms, loadFailed, reload } = useEmployeeTerms();
  const [emailProblems, setEmailProblems] = useState<{ email?: string; phone?: string; password?: string; passwordAgain?: string; terms?: string }>({});
  const [working, setWorking] = useState(false);
  const [failure, setFailure] = useState<Failure | null>(null);
  const [retryAfterSeconds, setRetryAfterSeconds] = useState<number | null>(null);

  useDocumentTitle(step === 'email' ? (method === 'phone' ? 'Your phone number' : 'Your email') : step === 'sign_in' ? 'Sign in instead' : 'Set up your account');

  const next = (event: FormEvent): void => {
    event.preventDefault();
    const result = checkDraft(draft, token);
    setProblems(result.problems);
    if (!result.check) return;
    setCheck(result.check);
    setFailure(null);
    setStep('email');
  };

  const submitActivation = async (): Promise<void> => {
    if (!check || !terms || working) return;
    const found: { email?: string; phone?: string; password?: string; passwordAgain?: string; terms?: string } = {};
    const phoneNumber = method === 'phone' ? signInPhone(phone) : null;
    if (method === 'email' && !EMAIL.test(email.trim())) found.email = 'Enter an email address like name@example.com.';
    if (method === 'phone' && !phoneNumber) found.phone = 'Enter your mobile number, like 671 555 0123. Outside +1, start with + and the country code.';
    if (method === 'phone' && (password.trim().length === 0 || password.length < 8)) found.password = 'Choose a password of at least 8 characters.';
    else if (method === 'phone' && password !== passwordAgain) found.passwordAgain = "The passwords don't match.";
    if (!agreed) found.terms = 'To create your account, agree to the Terms and Privacy Notice.';
    setEmailProblems(found);
    if (Object.keys(found).length > 0) return;
    setWorking(true);
    setFailure(null);
    try {
      const account = phoneNumber ? { phone: phoneNumber, password, termsVersion: terms.version } : { email, useForNotices, termsVersion: terms.version };
      const outcome = await api.activate(check, account, window.location.origin);
      if (outcome.next === 'sign_in') {
        setPassword('');
        setPasswordAgain('');
        setStep('sign_in');
        setWorking(false);
        return;
      }
      if (outcome.next === 'sign_in_phone') {
        // Clerk now has an account for this phone; signing in with the password and a text code finishes it.
        forgetInviteToken();
        navigate('/sign-up/phone', { replace: true, state: { phone: phoneNumber } });
        return;
      }
      // The Clerk invitation carries the link from here; the token isn't needed again.
      forgetInviteToken();
      window.location.assign(outcome.signUpUrl);
    } catch (error) {
      if (error instanceof EmployeeApiError && (error.kind === 'password_required' || error.kind === 'password_rejected')) {
        const reason = typeof error.details?.error === 'string' && error.details.error ? error.details.error : 'Choose a different password.';
        setEmailProblems({ password: reason });
        setWorking(false);
        return;
      }
      if (error instanceof EmployeeApiError && error.kind === 'phone_number_unsupported') {
        const places = Array.isArray(error.details?.regions) ? error.details.regions.filter((place) => typeof place === 'string') : [];
        setEmailProblems({ phone: places.length > 0 ? `We can't text that number. Use a mobile number from: ${places.join(', ')}.` : "We can't text that number. Use a different mobile number." });
        setWorking(false);
        return;
      }
      const reason = failureOf(error);
      const result = reason === 'server' && method === 'phone' ? 'phone_unavailable' : reason;
      if (result === 'terms_updated') {
        setAgreed(false);
        reload();
      }
      setRetryAfterSeconds(retryAfterOf(error));
      setFailure(result);
      // Wrong details: back to the step that has them.
      if (result === 'no_match') {
        setPassword('');
        setPasswordAgain('');
        setStep('details');
      }
      setWorking(false);
    }
  };

  const submit = (event: FormEvent): void => {
    event.preventDefault();
    void submitActivation();
  };

  if (step === 'sign_in') {
    return (
      <AuthFrame back="/">
        <div className="emp-form emp-auth-form" role="status">
          <h1 className="emp-h1">We couldn't start a new account with that {method === 'phone' ? 'phone number' : 'email'}</h1>
          <p className="emp-lead">If you already have an account, sign in. Then you can add your pay from {company} to it.</p>
          <SignInToClaim className="emp-btn emp-btn-primary emp-btn-block">Sign in</SignInToClaim>
          <EmpButton variant="secondary" block onClick={() => { setStep('email'); setFailure(null); }}>
            {method === 'phone' ? 'Use a different number' : 'Use a different email'}
          </EmpButton>
          <CantSignIn phoneOffered={phoneSignInOffered} />
        </div>
      </AuthFrame>
    );
  }

  if (step === 'email' && check) {
    return (
      <AuthFrame onBack={() => { setStep('details'); setPassword(''); setPasswordAgain(''); setFailure(null); }}>
        <form className="emp-form emp-auth-form" onSubmit={(event) => { void submit(event); }} noValidate>
          <div className="space-y-2">
            <p className="emp-step">Step 2 of 2</p>
            <h1 className="emp-h1">{method === 'phone' ? 'Your phone number' : 'Your email'}</h1>
            <p className="emp-lead">
              {method === 'phone'
                ? "You'll sign in with this number and a password you choose, then a code we text you. Use your own mobile number."
                : "You'll sign in with this email. Use your own, not one you share with family or work."}
            </p>
          </div>
          {method === 'phone' ? (
            <Field
              label="Your mobile number"
              hint="Your own mobile number. Outside +1, start with + and the country code."
              type="tel"
              inputMode="tel"
              autoComplete="tel"
              value={phone}
              onChange={(event) => setPhone(event.target.value)}
              error={emailProblems.phone}
              autoFocus
            />
          ) : null}
          {method === 'phone' && (
            <>
              <Field
                label="Choose a password"
                hint="At least 8 characters. Don't use one from another site."
                type="password"
                autoComplete="new-password"
                value={password}
                onChange={(event) => setPassword(event.target.value)}
                error={emailProblems.password}
              />
              <Field
                label="Type the password again"
                type="password"
                autoComplete="new-password"
                value={passwordAgain}
                onChange={(event) => setPasswordAgain(event.target.value)}
                error={emailProblems.passwordAgain}
              />
            </>
          )}
          {method === 'phone' ? null : (
            <>
              <Field
                label="Your email"
                type="email"
                inputMode="email"
                autoComplete="email"
                autoCapitalize="none"
                spellCheck={false}
                value={email}
                onChange={(event) => setEmail(event.target.value)}
                error={emailProblems.email}
                autoFocus
              />
              <div className="emp-field">
                <label className="emp-check">
                  <input type="checkbox" checked={useForNotices} onChange={(event) => setUseForNotices(event.target.checked)} aria-describedby="emp-notices-hint" />
                  <span>Send my pay stub notices to this email</span>
                </label>
                <p id="emp-notices-hint" className="emp-hint">
                  If you leave this off, notices go to the email {company} has on file for you. If there isn't one, they come here.
                </p>
              </div>
            </>
          )}
          {phoneOffered && (
            <EmpButton
              variant="quiet"
              block
              onClick={() => {
                setMethod(method === 'phone' ? 'email' : 'phone');
                // A password typed for the phone never lingers once the person moves away from it.
                setPassword('');
                setPasswordAgain('');
                setEmailProblems({});
                setFailure(null);
              }}
            >
              {method === 'phone' ? 'Use my email instead' : 'Use my phone number instead'}
            </EmpButton>
          )}
          <TermsCheckbox terms={terms} loadFailed={loadFailed} reload={reload} checked={agreed} onChange={setAgreed} error={emailProblems.terms} />
          <FailureMessage failure={failure} retryAfterSeconds={retryAfterSeconds} onRetry={() => { void submitActivation(); }} />
          <EmpButton type="submit" block disabled={working || !terms} aria-busy={working}>{working ? 'Opening…' : 'Create account'}</EmpButton>
          <p className="emp-hint text-center">
            {method === 'phone'
              ? "Next you'll sign in with this number and your password, then enter the code we text you."
              : "Next you'll choose a password, or use Google. Then you'll set up two-step sign-in with a text message code or an authenticator app."}
          </p>
          <Link to="/" className="emp-btn emp-btn-quiet emp-btn-block" onClick={abandonSignUp}>Cancel setup</Link>
        </form>
      </AuthFrame>
    );
  }

  return (
    <AuthFrame back="/">
      <form className="emp-form emp-auth-form" onSubmit={next} noValidate>
        <div className="space-y-2">
          <p className="emp-step">Step 1 of 2</p>
          <h1 className="emp-h1">Set up your account</h1>
          <p className="emp-lead">First, tell us who you are. We'll check everything when you create your account.</p>
        </div>
        <IdentityFields draft={draft} setDraft={setDraft} problems={problems} token={token} />
        <FailureMessage failure={failure} retryAfterSeconds={retryAfterSeconds} />
        <EmpButton type="submit" block>Continue</EmpButton>
        <p className="text-center">
          Already have an account? <SignInToClaim />
        </p>
        <CantSignIn phoneOffered={phoneSignInOffered} />
      </form>
    </AuthFrame>
  );
}

/**
 * /sign-up: where Clerk's invitation lands (its redirect_url), with the ticket
 * in the address. Clerk drops the ticket once it's used and then asks for the
 * second step here, so the form stays up after that, and after a reload.
 */
export function SignUpAccountScreen(): ReactElement {
  const { SignUpForm, setupPending } = useEmployeeAuth();
  const { search } = useLocation();
  const hasTicket = Boolean(new URLSearchParams(search).get('__clerk_ticket')?.trim());
  const [started] = useState(hasTicket);
  useDocumentTitle('Create your account');
  return (
    <AuthFrame back="/">
      {hasTicket || started || setupPending ? <SignUpForm redirectTo="/sign-up/done" /> : (
        <div className="space-y-4">
          <h1 className="emp-h1">Set up your account</h1>
          <p className="emp-lead">To set up your account, open the invite link from your email.</p>
          <p className="text-neutral-700">Already chose a password? Sign in to finish.</p>
          <Link to="/sign-in" className="emp-link">Sign in</Link>
        </div>
      )}
    </AuthFrame>
  );
}

/**
 * /sign-up/phone: a phone sign-up's account exists in Clerk; signing in with
 * the password and a text code proves the phone, and /sign-up/done binds it.
 */
export function PhoneSignInScreen(): ReactElement {
  const location = useLocation();
  const raw = (location.state as { phone?: unknown } | null)?.phone;
  const phone = typeof raw === 'string' ? signInPhone(raw) : null;
  useDocumentTitle('Sign in with your phone');
  return (
    <AuthFrame back="/">
      <PhoneSignInForm phoneNumber={phone ?? undefined} lastStep />
    </AuthFrame>
  );
}

/** Signed in after Clerk sign-up: /auth/me binds the invited link, then "Go paperless?" asks once before Home. */
export function FinishSignUpScreen(): ReactElement {
  const { getToken } = useEmployeeAuth();
  const brand = useBrand();
  const signOut = useSignOut();
  // A fresh token each time: a second step set up since the last try counts.
  const api = useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken: () => getToken({ fresh: true }) }), [getToken]);
  const navigate = useNavigate();
  const [attempt, setAttempt] = useState(0);
  const [failed, setFailed] = useState<Failure | null>(null);
  const twoStepAuto = useRef<TwoStepAuto>({ verify: false, setup: false });
  const tryAgain = useCallback(() => setAttempt((n) => n + 1), []);
  const twoStep = failed === 'mfa_required' ? 'verify' : failed === 'mfa_setup' ? 'setup' : null;
  useDocumentTitle(twoStep ? 'Two-step sign-in' : failed ? "Couldn't finish setting up" : 'Setting up');

  useEffect(() => {
    let current = true;
    setFailed(null);
    api.bindAccount().then(() => {
      forgetInviteToken();
      if (current) navigate(PAPERLESS_PATH, { replace: true });
    }, (error: unknown) => {
      if (!current) return;
      const failure = failureOf(error);
      setFailed(
        failure === 'offline'
        || failure === 'network'
        || failure === 'rate_limited'
        || failure === 'mfa_setup'
        || failure === 'mfa_required'
        || failure === 'employee_app_unavailable'
          ? failure
          : 'server',
      );
    });
    return () => { current = false; };
  }, [api, attempt, navigate]);

  // Setting up the second step doesn't count as using it, so Clerk asks for one
  // code right here. Signing out instead comes back to this page.
  if (twoStep) {
    return <TwoStepScreen kind={twoStep} auto={twoStepAuto.current} onRetry={tryAgain} onSignOut={() => { void signOut('/sign-up/done'); }} />;
  }

  return (
    <main className="emp-auth">
      <div className="emp-auth-grow" aria-busy={!failed}>
        <BrandMark size="lg" />
        <h1 className="emp-h1">{failed ? "We couldn't finish setting up" : 'Setting up your account…'}</h1>
        {failed === 'server' ? (
          <FormMessage tone="bad">
            <p>Your account was made, but we couldn't connect it to your pay yet. Try again in a minute.</p>
          </FormMessage>
        ) : <FailureMessage failure={failed} />}
        {failed && <p className="text-neutral-700">{askManager(brand, 'Still not working? Sign out and ask your manager')} They can send you a new invite.</p>}
      </div>
      {failed && (
        <div className="space-y-2">
          <EmpButton block onClick={tryAgain}>Try again</EmpButton>
          <EmpButton block variant="quiet" onClick={() => { void signOut(); }}>Sign out</EmpButton>
        </div>
      )}
    </main>
  );
}

// ---------- Existing login (/claim) and rehired login (/reactivate) ----------

const LINK_CHECK = {
  claim: {
    title: 'Add your employee access',
    lead: (company: string) => `You're signed in. To see your pay from ${company} with this account, check it's you.`,
    button: 'Add access',
    working: 'Checking…',
    cancelled: "Not added. To add your access, confirm it's you.",
  },
  reactivate: {
    title: 'Welcome back',
    lead: (company: string) => `You're signed in with your old account. To see your pay from ${company} again, check it's you.`,
    button: 'Turn my account back on',
    working: 'Checking…',
    cancelled: "Not done. To turn your account back on, confirm it's you.",
  },
} as const;

const UNFINISHED_TITLE = 'Finish setting up your account';

/**
 * Someone who left sign-up after choosing a password, then opened their invite
 * again, has a sign-in with no worker behind it yet. The check below could only
 * answer "couldn't match" for it, so it's sent to sign-up's last step instead.
 */
function useUnfinishedSignUp(enabled: boolean, api: EmployeeApi): boolean {
  const [unfinished, setUnfinished] = useState(false);
  useEffect(() => {
    if (!enabled) return undefined;
    const controller = new AbortController();
    api.links(controller.signal).catch((error: unknown) => {
      if (!controller.signal.aborted && error instanceof EmployeeApiError && error.status === 404) setUnfinished(true);
    });
    return () => controller.abort();
  }, [enabled, api]);
  return unfinished;
}

/** Signed in: the invite check plus step-up adds this job to the login (claim) or opens a rehired login again (reactivate). */
export function LinkCheckScreen({ mode }: { mode: 'claim' | 'reactivate' }): ReactElement {
  const location = useLocation();
  useState(() => takeInviteToken(location));
  const token = currentInviteToken();
  const { email, getToken, stepUp } = useEmployeeAuth();
  const signOut = useSignOut();
  const api = useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken }), [getToken]);
  const navigate = useNavigate();
  const company = useCompany();
  const copy = LINK_CHECK[mode];
  const [draft, setDraft] = useState<IdentityDraft>(EMPTY_DRAFT);
  const [problems, setProblems] = useState<IdentityProblems & { terms?: string }>({});
  const [agreed, setAgreed] = useState(false);
  const { terms, loadFailed, reload } = useEmployeeTerms();
  const [working, setWorking] = useState(false);
  const [switchingAccount, setSwitchingAccount] = useState(false);
  const [failure, setFailure] = useState<Failure | null>(null);
  const [retryAfterSeconds, setRetryAfterSeconds] = useState<number | null>(null);
  const unfinished = useUnfinishedSignUp(mode === 'claim', api);
  useDocumentTitle(unfinished ? UNFINISHED_TITLE : copy.title);

  const switchAccount = (
    <p className="flex flex-wrap items-center gap-x-2">
      Not you?
      <EmpButton variant="quiet" className="emp-btn-small" disabled={working || switchingAccount} onClick={() => {
        setSwitchingAccount(true);
        void signOut('/activate').then((signedOut) => { if (!signedOut) setSwitchingAccount(false); });
      }}>Sign out and use your invite again</EmpButton>
    </p>
  );

  const submitLinkCheck = async (): Promise<void> => {
    if (switchingAccount || working) return;
    const result = checkDraft(draft, token);
    const found: IdentityProblems & { terms?: string } = { ...result.problems };
    if (!agreed) found.terms = 'To continue, agree to the Terms and Privacy Notice.';
    setProblems(found);
    if (!terms || !result.check || found.terms) return;
    const checked = result.check;
    const termsVersion = terms.version;
    setWorking(true);
    setFailure(null);
    try {
      const link = await stepUp(() => (mode === 'claim' ? api.claimLink(checked, termsVersion) : api.reactivate(checked, termsVersion)));
      forgetInviteToken();
      // Asked once on the way in, for the employer just added; the step goes
      // straight to Home when there's already an answer.
      navigate(PAPERLESS_PATH, { replace: true, state: link ? { linkId: link.id } : null });
    } catch (error) {
      const result = failureOf(error);
      if (result === 'terms_updated') {
        setAgreed(false);
        reload();
      }
      setRetryAfterSeconds(retryAfterOf(error));
      setFailure(result);
    } finally {
      setWorking(false);
    }
  };

  const submit = (event: FormEvent): void => {
    event.preventDefault();
    void submitLinkCheck();
  };

  if (unfinished) {
    return (
      <AuthFrame back="/">
        <div className="emp-form emp-auth-form">
          <h1 className="emp-h1">{UNFINISHED_TITLE}</h1>
          <p className="emp-lead">You already have a sign-in. One step is left: connecting it to your pay.</p>
          <div className="emp-notice-inline">
            {email && <p>Signed in as <strong className="break-all">{email}</strong></p>}
            {switchAccount}
          </div>
          <EmpButton block disabled={switchingAccount} onClick={() => navigate('/sign-up/done')}>Finish setting up</EmpButton>
        </div>
      </AuthFrame>
    );
  }

  return (
    <AuthFrame back="/">
      <form className="emp-form emp-auth-form" onSubmit={(event) => { void submit(event); }} noValidate>
        <div className="space-y-2">
          <h1 className="emp-h1">{copy.title}</h1>
          <p className="emp-lead">{copy.lead(company)}</p>
        </div>
        {mode === 'claim' && email && (
          <div className="emp-notice-inline">
            <p>Signed in as <strong className="break-all">{email}</strong></p>
            {switchAccount}
          </div>
        )}
        <IdentityFields draft={draft} setDraft={setDraft} problems={problems} token={token} />
        <TermsCheckbox terms={terms} loadFailed={loadFailed} reload={reload} checked={agreed} onChange={setAgreed} error={problems.terms} />
        <FailureMessage failure={failure} cancelledText={copy.cancelled} retryAfterSeconds={retryAfterSeconds} onRetry={() => { void submitLinkCheck(); }} />
        <p className="emp-hint">To keep your pay private, we'll ask you to confirm it's you with your password or a code.</p>
        <EmpButton type="submit" block disabled={working || switchingAccount || !terms} aria-busy={working}>{working ? copy.working : copy.button}</EmpButton>
        {!token && <p className="emp-hint text-center">Got an invite email? Open its link on this device instead of typing a code.</p>}
      </form>
    </AuthFrame>
  );
}

/**
 * Signed out on /claim or /reactivate: keep the invite token for this tab,
 * then sign in and come back here. Google sign-in leaves the page and returns
 * to `to`, which finds the token in sessionStorage.
 */
export function SignInFirst({ to }: { to: '/claim' | '/reactivate' }): ReactElement {
  const location = useLocation();
  takeInviteToken(location);
  return <Navigate to="/sign-in" replace state={{ from: to }} />;
}

/** Signed in on /activate: this person already has a login, so the invite adds access to it. */
export function SignedInInvite(): ReactElement {
  const location = useLocation();
  takeInviteToken(location);
  return <Navigate to="/claim" replace />;
}
