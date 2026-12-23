import { useEffect, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { useLocation, useNavigate } from 'react-router';
import { CheckCircle2 } from 'lucide-react';
import { ApiError } from '@/services/api';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { W4Selections } from '@/employee/withholding';
import { longDate } from '@/employee/format';
import {
  W4_STEPS, w4CreditsHeading, type W4Confirmation, type W4Draft, type W4DraftState, type W4Entries, type W4Step,
} from '@/employee/w4-contracts';
import { IrsText, W4References } from '@/employee/w4-worksheets';
import { StepFields, TextInputField, YesNoField } from '@/employee/w4-standalone-fields';
import { AMOUNT_FIELDS, applyW4Entry, IDENTITY_FIELDS, textValue } from '@/employee/w4-standalone-entries';
import { publicW4Api, w4LinkErrorCode, type PublicW4Request, type W4LinkReceipt } from '@/services/w4-link';
import './assisted-w4.css';

// A W-2 employee's emailed W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md):
// the W-9 link's verify screen, then the same W-4 pages and wording as the
// employee app's form, on a page that needs no app login.

type LinkState = 'opening' | 'ready' | 'stopped' | 'dead' | 'failed';
type Screen = 'verify' | 'loading' | 'paper' | W4Step | 'sign' | 'receipt';

const HEADINGS: Record<Exclude<Screen, 'credits'>, string> = {
  verify: 'Verify your email',
  loading: 'Opening your Form W-4',
  paper: 'Give your employer a paper Form W-4',
  identity: 'Step 1(a)–(b) · Personal information',
  filing: 'Step 1(c) · Filing status',
  jobs: 'Step 2 · Multiple jobs or spouse works',
  adjustments: 'Step 4 · Other adjustments',
  exempt: 'Exempt from withholding',
  review: 'Review your W-4',
  sign: 'Sign your W-4',
  receipt: 'W-4 received',
};

const ID = 'w4-link';

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : 'The request could not be completed.';
}

const isUnavailable = (error: unknown) => error instanceof ApiError && error.status === 404;
const isVerificationExpired = (error: unknown) => error instanceof ApiError && error.status === 401;

function pick(values: W4Entries, keys: readonly string[]): W4Entries {
  return Object.fromEntries(keys.filter((key) => values[key] !== undefined).map((key) => [key, values[key]]));
}

/** Only the answers on this page, the way the employee app sends them. */
function stepValues(step: W4Step, entries: W4Entries): W4Entries {
  const nra = entries.nonresident_alien === true;
  switch (step) {
    case 'identity': return pick(entries, [...IDENTITY_FIELDS.map(([name]) => name), 'nonresident_alien', 'exempt_intent']);
    case 'filing': return pick(entries, ['filing_status']);
    case 'jobs': return entries.exempt_intent ? {} : pick(entries,
      ['w4_step2_multiple_jobs', 'nra_notation', 'additional_withholding'].filter((field) => entries[field] !== null));
    case 'credits': return pick(entries, [...AMOUNT_FIELDS.credits.map(([name]) => name),
      ...(typeof entries.step3_total_manual === 'boolean' ? ['step3_total_manual'] : [])]);
    case 'adjustments': return pick(entries, AMOUNT_FIELDS.adjustments.map(([name]) => name));
    case 'exempt': return { withholding_exempt: !nra && entries.withholding_exempt === true };
    case 'review': return {};
  }
}

function nextPage(draft: W4Draft | null): W4Step {
  if (draft?.review) return 'review';
  return W4_STEPS.find((step) => !draft?.steps.includes(step)) ?? 'review';
}

function PageShell({ request, year, children }: { request?: PublicW4Request; year?: number; children: ReactNode }) {
  return (
    <main className="assisted-w4-scope min-h-screen bg-neutral-50 px-4 py-6 text-neutral-900 sm:py-10" data-ph-no-capture data-ph-no-autocapture>
      <div className="mx-auto w-full max-w-2xl space-y-5">
        <header className="space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            <p className="text-xl font-semibold text-neutral-900 sm:text-2xl">{year ? `${year} Form W-4` : 'Form W-4'}</p>
            {request?.demo_company && <Badge variant="warning">Demo</Badge>}
          </div>
          {request && (
            <p className="text-sm text-neutral-600">
              Requested by <strong className="text-neutral-900">{request.company_name}</strong>
            </p>
          )}
        </header>
        {children}
      </div>
    </main>
  );
}

/** Takes the token out of the address and keeps it in memory only. */
export function PublicW4SignPage(): ReactElement {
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
  if (link) return <W4Link key={link.opened} token={link.token} />;

  return (
    <PageShell>
      {!hashToken && <Alert tone="info" role="status">Open the link in your email again to continue.</Alert>}
    </PageShell>
  );
}

function W4Link({ token }: { token: string }): ReactElement {
  const linkSessionRef = useRef('');
  const openedRef = useRef(false);
  const inFlightRef = useRef(false);
  const ssnInputRef = useRef<HTMLInputElement | null>(null);
  const otpCodeRef = useRef<HTMLInputElement>(null);
  const headingRef = useRef<HTMLHeadingElement>(null);

  const [linkState, setLinkState] = useState<LinkState>('opening');
  const [linkError, setLinkError] = useState('');
  const [confirmingStop, setConfirmingStop] = useState(false);
  const [otpSent, setOtpSent] = useState(false);
  const [otpCode, setOtpCode] = useState('');
  const [sessionToken, setSessionToken] = useState('');
  const [request, setRequest] = useState<PublicW4Request>();
  const [state, setState] = useState<W4DraftState>();
  const [draft, setDraft] = useState<W4Draft | null>(null);
  const [year, setYear] = useState<number>();
  const [entries, setEntries] = useState<W4Entries>({});
  const [confirmation, setConfirmation] = useState<W4Confirmation | null>(null);
  const [typedName, setTypedName] = useState('');
  const [receipt, setReceipt] = useState<W4LinkReceipt>();
  const [screen, setScreen] = useState<Screen>('verify');
  const [verificationExpired, setVerificationExpired] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<{ code?: string; message: string } | null>(null);
  // The draft didn't load after verifying: where to resume when it's retried.
  const [draftLoadFailed, setDraftLoadFailed] = useState<{ resumeAt?: Screen } | null>(null);
  // What the worker typed on the page whose save the expired session refused,
  // put back once they verify again.
  const unsavedEntriesRef = useRef<W4Entries | null>(null);

  const edition = state?.editions.find((item) => item.year === year);
  const heading = screen === 'credits' ? w4CreditsHeading(edition?.year) : HEADINGS[screen];

  // "Send code" disappears once a code is sent: focus the field that replaces it.
  const otpWasSent = useRef(otpSent);
  useEffect(() => {
    if (otpSent && !otpWasSent.current) otpCodeRef.current?.focus();
    otpWasSent.current = otpSent;
  }, [otpSent]);

  useEffect(() => {
    document.title = `${heading} · Form W-4`;
    if (screen !== 'verify') {
      headingRef.current?.focus({ preventScroll: true });
      window.scrollTo?.(0, 0);
    }
  }, [heading, screen]);

  async function openLink() {
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setLinkState('opening');
    setLinkError('');
    try {
      const { data } = await publicW4Api.exchange(token);
      linkSessionRef.current = data.link_session;
      setLinkState('ready');
    } catch (caught) {
      setLinkError(errorMessage(caught));
      setLinkState(isUnavailable(caught) ? 'dead' : 'failed');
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
  async function withLinkSession<T>(call: (session: string) => Promise<T>): Promise<T> {
    if (linkSessionRef.current) {
      try {
        return await call(linkSessionRef.current);
      } catch (caught) {
        if (!isUnavailable(caught)) throw caught;
      }
    }
    const { data } = await publicW4Api.exchange(token);
    linkSessionRef.current = data.link_session;
    return call(data.link_session);
  }

  // One request at a time, so a double click can't send a second one. The
  // error handler runs inside it too, so a reload it starts isn't dropped.
  async function submit(action: () => Promise<void>, onError: (caught: unknown) => void | Promise<void> = showError) {
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    setError(null);
    try {
      await action();
    } catch (caught) {
      await onError(caught);
    } finally {
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  function showError(caught: unknown) {
    if (isUnavailable(caught)) {
      setLinkError(errorMessage(caught));
      setLinkState('dead');
      wipe();
    } else {
      setError({ code: w4LinkErrorCode(caught), message: errorMessage(caught) });
    }
  }

  function wipe() {
    if (ssnInputRef.current) ssnInputRef.current.value = '';
    setSessionToken('');
    setState(undefined);
    setDraft(null);
    setEntries({});
    setConfirmation(null);
    setTypedName('');
    unsavedEntriesRef.current = null;
  }

  function handleSendOtp() {
    return submit(async () => {
      await withLinkSession((session) => publicW4Api.sendOtp(session));
      setOtpCode('');
      setOtpSent(true);
    }, (caught) => {
      if (w4LinkErrorCode(caught) === 'otp_resend_cooldown') setOtpSent(true);
      showError(caught);
    });
  }

  function handleStopLink() {
    return submit(async () => {
      await withLinkSession((session) => publicW4Api.notMeantForMe(session));
      wipe();
      setRequest(undefined);
      setLinkState('stopped');
    });
  }

  // The draft lives on the server, so verifying again picks up where it was.
  async function loadDraft(sessionTokenValue: string, resumeAt?: Screen) {
    const { data } = await publicW4Api.draft(sessionTokenValue);
    const offered = data.draft?.year ?? data.editions[0]?.year;
    setState(data);
    setDraft(data.draft);
    setYear(offered);
    setEntries(data.draft?.entries ?? data.suggested_entries);
    setConfirmation(null);
    if (!offered || !data.ssn_on_file) {
      setScreen('paper');
    } else if (resumeAt && resumeAt !== 'sign' && W4_STEPS.includes(resumeAt as W4Step) && data.draft) {
      setScreen(resumeAt);
    } else {
      setScreen(nextPage(data.draft));
    }
  }

  // The session lapsed (401): back to the email code, resuming on `at`.
  // keepUnsaved: the refused request was this page's save, so its answers
  // (only this page's) are put back after verifying. Not for review, sign,
  // or the reload after a conflict, which had nothing unsaved to keep.
  function expireVerification(caught: unknown, at: Screen, { keepUnsaved = true } = {}) {
    const onStep = keepUnsaved && at !== 'review' && W4_STEPS.includes(at as W4Step);
    unsavedEntriesRef.current = onStep ? stepValues(at as W4Step, entries) : null;
    let message = 'Your verification expired. Verify your email again to continue. Your saved answers are kept.';
    if (onStep && at === 'identity') {
      message = 'Your verification expired. Verify your email again to continue. What you entered on this page stays filled in, '
        + 'but you’ll enter your Social Security number again.';
    } else if (onStep) {
      message = 'Your verification expired. Verify your email again to continue. What you entered on this page stays filled in.';
    }
    setVerificationExpired(true);
    setSessionToken('');
    setConfirmation(null);
    setDraftLoadFailed(null);
    setScreen(at);
    setError({ code: w4LinkErrorCode(caught), message });
  }

  // After verifying, the draft must load: a lapsed session asks for the code
  // again, a dead link says so, and anything else can be retried.
  async function openDraft(sessionTokenValue: string, resumeAt?: Screen) {
    setDraftLoadFailed(null);
    setScreen('loading');
    try {
      await loadDraft(sessionTokenValue, resumeAt);
    } catch (caught) {
      if (isVerificationExpired(caught)) {
        expireVerification(caught, resumeAt ?? 'verify');
      } else if (isUnavailable(caught)) {
        showError(caught);
      } else {
        setDraftLoadFailed({ resumeAt });
        setError({ code: w4LinkErrorCode(caught), message: errorMessage(caught) });
      }
      return;
    }
    const unsaved = unsavedEntriesRef.current;
    unsavedEntriesRef.current = null;
    if (unsaved && resumeAt && W4_STEPS.includes(resumeAt as W4Step)) setEntries((saved) => ({ ...saved, ...unsaved }));
  }

  function handleRetryDraft() {
    const resumeAt = draftLoadFailed?.resumeAt;
    return submit(() => openDraft(sessionToken, resumeAt));
  }

  function handleVerifyOtp(event: FormEvent) {
    event.preventDefault();
    const resumeAt = verificationExpired ? screen : undefined;
    return submit(async () => {
      const { data } = await withLinkSession((session) => publicW4Api.verifyOtp(session, otpCode.trim()));
      linkSessionRef.current = '';
      setSessionToken(data.session_token);
      setRequest(data.request);
      setVerificationExpired(false);
      setOtpCode('');
      setOtpSent(false);
      await openDraft(data.session_token, resumeAt);
    });
  }

  async function handleSigningError(caught: unknown) {
    const code = w4LinkErrorCode(caught);
    if (isVerificationExpired(caught)) {
      expireVerification(caught, screen);
      return;
    }
    if (code === 'w4_ssn_mismatch' && screen !== 'identity') setScreen('identity');
    if (code === 'w4_draft_changed' || code === 'w4_payload_changed') {
      // The token is gone from the address, so a refresh can't recover this:
      // reload the saved draft here, inside the request that failed.
      try {
        await loadDraft(sessionToken);
      } catch (reloadError) {
        if (isVerificationExpired(reloadError)) expireVerification(reloadError, screen, { keepUnsaved: false });
        else showError(reloadError);
        return;
      }
    }
    if ((code === 'w4_ceremony_changed' || code === 'w4_confirmation_required') && screen === 'sign') setScreen('review');
    showError(caught);
  }

  function handleStep(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!edition || screen === 'verify' || screen === 'loading' || screen === 'paper' || screen === 'receipt') return;

    if (screen === 'sign') {
      if (!draft || !confirmation) return;
      void submit(async () => {
        const { data } = await publicW4Api.sign(sessionToken, {
          draft_id: draft.id, w4_entries: confirmation.review.entries, payload_sha256: confirmation.review.payload_sha256,
          ceremony_version_id: confirmation.ceremony.id, ceremony_digest: confirmation.ceremony.digest, typed_name: typedName.trim(),
        });
        // The link is used up: nothing of the form stays in this page.
        wipe();
        setReceipt(data);
        setScreen('receipt');
      }, handleSigningError);
      return;
    }

    const step = screen;
    const ssn = step === 'identity' ? ssnInputRef.current?.value : undefined;
    if (ssnInputRef.current) ssnInputRef.current.value = '';
    const preview = draft?.review ?? draft?.preview;
    void submit(async () => {
      const { data: saved } = await publicW4Api.saveStep(sessionToken, {
        step, year: edition.year, draft_id: draft?.id, w4_entries: stepValues(step, entries),
        ...(ssn ? { ssn } : {}),
        ...(step === 'review' && preview ? { payload_sha256: preview.payload_sha256 } : {}),
      });
      setDraft(saved);
      setEntries(saved.entries);
      if (step === 'review' && saved.review) {
        // The email code already confirmed it's them: open the signing page.
        const { data: confirmed } = await publicW4Api.confirm(sessionToken, {
          draft_id: saved.id, payload_sha256: saved.review.payload_sha256,
        });
        setConfirmation(confirmed);
        setTypedName('');
        setScreen('sign');
      } else {
        setScreen(nextPage(saved));
      }
    }, handleSigningError);
  }

  function goBack() {
    setError(null);
    setTypedName('');
    if (screen === 'sign') {
      setConfirmation(null);
      setScreen('review');
      return;
    }
    const index = W4_STEPS.indexOf(screen as W4Step);
    if (index > 0) setScreen(W4_STEPS[index - 1]);
  }

  const ready = linkState === 'ready';
  const stepIndex = W4_STEPS.indexOf(screen as W4Step);
  const referenceStep = screen === 'filing' || screen === 'jobs' || screen === 'credits' || screen === 'adjustments' || screen === 'exempt'
    ? screen
    : null;
  const nra = entries.nonresident_alien === true;
  const errorCode = error?.code;
  const formOpen = ready && !verificationExpired && Boolean(sessionToken) && edition && (stepIndex >= 0 || screen === 'sign');
  const preview = draft?.review ?? draft?.preview;

  return (
    <PageShell request={request} year={edition?.year}>
      {linkState === 'opening' && <p role="status" className="text-sm text-neutral-600">Opening your Form W-4 link…</p>}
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

      {ready && (screen === 'verify' || verificationExpired) && (
        <Card>
          <CardHeader>
            <h1 className="font-display text-lg font-bold tracking-tight text-neutral-950">
              {verificationExpired ? 'Verify your email again' : 'Verify your email'}
            </h1>
          </CardHeader>
          <CardContent className="space-y-4">
            {error && <Alert tone={verificationExpired ? 'warning' : 'error'} role="alert">{error.message}</Alert>}
            {!otpSent ? (
              <>
                <p className="text-sm text-neutral-700">
                  We&apos;ll email a 6-digit code to the address this link was sent to. You don&apos;t need an account or a password.
                </p>
                <Button type="button" onClick={() => void handleSendOtp()} disabled={busy}>
                  {busy && !confirmingStop ? 'Sending code…' : 'Send code'}
                </Button>
              </>
            ) : (
              <form className="space-y-4" onSubmit={(event) => void handleVerifyOtp(event)}>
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
                  onChange={(event) => setOtpCode(event.target.value.replace(/\D/g, '').slice(0, 6))}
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
              Signing online is optional. You can give your employer a signed paper Form W-4 instead.
            </p>
            {!verificationExpired && (
              <div className="border-t border-neutral-200 pt-4">
                {confirmingStop ? (
                  <div className="space-y-3" role="group" aria-labelledby="w4-stop-link">
                    <p id="w4-stop-link" className="text-sm text-neutral-800">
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
            )}
          </CardContent>
        </Card>
      )}

      {ready && screen === 'loading' && !draftLoadFailed && (
        <p role="status" className="text-sm text-neutral-600">Opening your Form W-4…</p>
      )}
      {ready && screen === 'loading' && draftLoadFailed && (
        <div className="space-y-3">
          <Alert tone="error" role="alert">{error?.message ?? 'Your Form W-4 could not be opened.'}</Alert>
          <Button type="button" onClick={() => void handleRetryDraft()} disabled={busy}>Try again</Button>
        </div>
      )}

      {ready && screen === 'paper' && (
        <Card>
          <CardHeader>
            <h1 ref={headingRef} tabIndex={-1} className="font-display text-lg font-bold tracking-tight text-neutral-950 focus:outline-none">
              {heading}
            </h1>
          </CardHeader>
          <CardContent>
            <p className="text-sm leading-6 text-neutral-700">
              {state && !state.ssn_on_file
                ? 'Your Social Security number isn’t on file with your employer, so this W-4 can’t be signed online. Give your manager a signed paper Form W-4.'
                : 'Online W-4 signing isn’t available right now. You can give your employer a signed paper Form W-4.'}
            </p>
          </CardContent>
        </Card>
      )}

      {screen === 'receipt' && receipt && (
        <section className="space-y-3 rounded-2xl border border-emerald-200 bg-white p-5 shadow-xs sm:p-6" role="status">
          <div className="flex items-start gap-3">
            <CheckCircle2 className="mt-0.5 h-6 w-6 shrink-0 text-emerald-700" aria-hidden="true" />
            <div className="space-y-2 text-sm leading-6 text-neutral-800">
              <h1 ref={headingRef} tabIndex={-1} className="text-lg font-semibold text-neutral-950 focus:outline-none">
                W-4 received on {longDate(receipt.received_on)}
              </h1>
              <p>Cornerstone is reviewing your {receipt.year} Form W-4.</p>
              {receipt.expected_pay_date && <p>Cornerstone usually applies it to the payroll paid {longDate(receipt.expected_pay_date)}.</p>}
              <p>
                {receipt.apply_by_pay_date
                  ? `It should apply no later than the payroll paid ${longDate(receipt.apply_by_pay_date)}.`
                  : `It should apply no later than the first payroll paid on or after ${longDate(receipt.due_on)}.`}
              </p>
              <p>This link is used up. You can close this page. Your employer has your signed copy.</p>
            </div>
          </div>
        </section>
      )}

      {formOpen && state && edition && (
        <>
          <section className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-xs sm:p-6">
            <div className="mb-4 space-y-1">
              <h1 ref={headingRef} tabIndex={-1} className="text-xl font-bold tracking-tight text-neutral-950 focus:outline-none sm:text-2xl">
                {heading}
              </h1>
              {stepIndex >= 0 && <p className="text-sm text-neutral-600">Page {stepIndex + 1} of {W4_STEPS.length}</p>}
            </div>
            <form aria-label={heading} className="space-y-5" autoComplete="off" data-ph-no-capture data-ph-no-autocapture
              onSubmit={handleStep} aria-busy={busy}>
              {error && (
                <div id={`${ID}-error`} role="alert" className="rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-sm font-medium text-red-900">
                  {error.message}
                </div>
              )}
              <fieldset disabled={busy} className="min-w-0 space-y-5">
                {screen === 'identity' && (
                  <>
                    <p className="text-sm leading-6 text-neutral-700">
                      {request?.paper_alternative_notice}{' '}
                      <a href={edition.source_url} className="emp-link-inline" target="_blank" rel="noreferrer">View the official IRS form</a>.
                    </p>
                    <p className="text-sm text-neutral-700">Guam employers use the federal Form W-4 for Guam income tax withholding.</p>
                    {!draft && state.editions.length > 1 && (
                      <label className="block space-y-1.5 text-sm font-semibold text-neutral-900" htmlFor={`${ID}-year`}>
                        <span>Form year</span>
                        <select id={`${ID}-year`} className="emp-input" value={year} onChange={(event) => setYear(Number(event.target.value))}>
                          {state.editions.map((item) => <option key={item.year} value={item.year}>{item.year}</option>)}
                        </select>
                      </label>
                    )}
                    {IDENTITY_FIELDS.map(([key, label, required]) => (
                      <TextInputField
                        key={key}
                        id={`${ID}-${key}`}
                        label={label}
                        required={required}
                        value={textValue(entries, key)}
                        maxLength={key === 'middle_initial' ? 1 : key === 'state' ? 2 : key === 'zip' ? 10 : 80}
                        pattern={key === 'state' ? '[A-Za-z]{2}' : key === 'zip' ? '[0-9]{5}(\\x2D[0-9]{4})?' : undefined}
                        inputMode={key === 'zip' ? 'numeric' : undefined}
                        onChange={(value) => setEntries((old) => applyW4Entry(old, key, value))}
                      />
                    ))}
                    <TextInputField
                      id={`${ID}-ssn`}
                      inputRef={ssnInputRef}
                      label="Social Security number"
                      type="password"
                      inputMode="numeric"
                      required={!draft?.ssn_verified || errorCode === 'w4_ssn_mismatch'}
                      maxLength={16}
                      invalid={errorCode === 'w4_ssn_mismatch'}
                      errorId={`${ID}-error`}
                      hint={draft?.ssn_verified
                        ? 'Your Social Security number was verified. Enter it again if you need to recheck it.'
                        : 'Enter all nine digits so we can match your employer’s record.'}
                    />
                    <YesNoField
                      field="nonresident_alien"
                      label="Are you a nonresident alien for tax purposes?"
                      value={typeof entries.nonresident_alien === 'boolean' ? entries.nonresident_alien : null}
                      onChange={(answer) => setEntries((old) => applyW4Entry(old, 'nonresident_alien', answer))}
                    />
                    <p className="text-sm text-neutral-700">
                      See <IrsText text="Notice 1392" nra={nra} /> if you’re unsure. A treaty exemption uses paper Form 8233.
                    </p>
                    {!nra && (
                      <label className="flex min-h-11 cursor-pointer items-start gap-3 text-sm leading-6 text-neutral-900">
                        <input
                          type="checkbox"
                          className="mt-1 h-4 w-4 shrink-0"
                          checked={entries.exempt_intent === true}
                          onChange={(event) => setEntries((old) => applyW4Entry(old, 'exempt_intent', event.target.checked))}
                        />
                        <span>
                          I plan to claim exemption from withholding. Form W-4 allows this only if you had no federal income tax liability last year and expect none this year; the “Exempt from withholding” step shows the full conditions.
                        </span>
                      </label>
                    )}
                  </>
                )}

                {referenceStep && (
                  <StepFields
                    screen={referenceStep}
                    year={edition.year}
                    copy={edition.text}
                    entries={entries}
                    idPrefix={ID}
                    setEntry={(key, value) => setEntries((old) => applyW4Entry(old, key, value))}
                  />
                )}

                {screen === 'review' && (
                  <>
                    <W4Selections entries={preview?.entries ?? entries} ssnLast4={preview?.ssn_last4} />
                    <p className="text-sm text-neutral-700">
                      Review your entries carefully. Next, you&apos;ll read the perjury statement and type your full legal name to sign.
                    </p>
                  </>
                )}

                {screen === 'sign' && confirmation && (
                  <div className="space-y-5">
                    <p className="text-base text-neutral-900">Name on record: <strong>{confirmation.legal_name}</strong></p>
                    <W4Selections entries={confirmation.review.entries} ssnLast4={confirmation.review.ssn_last4} />
                    <div className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm leading-6 text-neutral-900">
                      {confirmation.ceremony.text.split(/\n\s*\n/).map((paragraph) => <p key={paragraph}>{paragraph}</p>)}
                    </div>
                    <TextInputField
                      id={`${ID}-typed-name`}
                      label="Type your full legal name"
                      maxLength={180}
                      required
                      value={typedName}
                      invalid={errorCode === 'w4_name_mismatch'}
                      errorId={`${ID}-error`}
                      onChange={setTypedName}
                    />
                  </div>
                )}

                <div className="flex flex-wrap items-center gap-3 pt-1">
                  <Button type="submit" disabled={busy || errorCode === 'w4_ssn_attempt_limit'}>
                    {busy ? 'Working…' : screen === 'review' ? 'Continue to sign' : screen === 'sign' ? 'Sign W-4' : 'Continue'}
                  </Button>
                  {(stepIndex > 0 || screen === 'sign') && (
                    <Button type="button" variant="outline" disabled={busy} onClick={goBack}>Back</Button>
                  )}
                </div>
              </fieldset>
            </form>
          </section>

          {referenceStep && (
            <W4References
              active={referenceStep}
              year={edition.year}
              copy={edition.text}
              nra={nra}
              disabled={entries.exempt_intent === true || busy}
              onUseJobs={(value) => setEntries((old) => ({ ...old, additional_withholding: value, w4_step2_multiple_jobs: false }))}
              onUseDeductions={(value) => setEntries((old) => applyW4Entry(old, 'w4_step4b_deductions', value))}
            />
          )}
        </>
      )}
    </PageShell>
  );
}
