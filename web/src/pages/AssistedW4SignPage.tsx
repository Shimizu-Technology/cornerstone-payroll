import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Lock, CheckCircle2, ShieldAlert } from 'lucide-react';
import { W4Selections } from '@/employee/withholding';
import { W4_STEPS, w4AmountInCents, w4CreditsHeading, w4PageLayout, type W4Copy, type W4Entries, type W4Review, type W4Step } from '@/employee/w4-contracts';
import { IrsText, W4References } from '@/employee/w4-worksheets';
import { longDate } from '@/employee/format';
import { stopAnalyticsForAssistedW4 } from '@/lib/analytics';
import {
  AssistedW4Error,
  assistedW4Navigation,
  takePendingLaunchGrant,
  verifyManagerSignedOut,
  w4AssistedApi,
  type AssistedW4Receipt,
  type AssistedW4RedeemedSession,
} from '@/services/w4-assisted';
import './assisted-w4.css';

type AssistedScreen = 'verifying' | W4Step | 'sign' | 'receipt' | 'ended';

const HEADINGS: Record<AssistedScreen, string> = {
  verifying: 'Opening Form W-4',
  identity: 'Step 1(a)–(b) · Personal information',
  filing: 'Step 1(c) · Filing status',
  jobs: 'Step 2 · Multiple jobs or spouse works',
  credits: 'Step 3 · Claim dependent and other credits',
  adjustments: 'Step 4 · Other adjustments',
  exempt: 'Exempt from withholding',
  review: 'Review your W-4',
  sign: 'Sign your W-4',
  receipt: 'W-4 received',
  ended: 'Session ended',
};

const IDENTITY_FIELDS = [
  ['first_name', 'First name', true],
  ['middle_initial', 'Middle initial', false],
  ['last_name', 'Last name', true],
  ['address_line1', 'Mailing address', true],
  ['address_line2', 'Apartment or unit', false],
  ['city', 'City or town', true],
  ['state', 'State or territory', true],
  ['zip', 'ZIP code', true],
] as const;

const AMOUNT_FIELDS = {
  credits: [
    ['step3_children_credit', 'Step 3(a) · Qualifying children amount'],
    ['step3_other_dependents_credit', 'Step 3(b) · Other dependents amount'],
    ['w4_dependent_credit', 'Step 3 · Total credits'],
  ],
  adjustments: [
    ['w4_step4a_other_income', 'Step 4(a) · Other income'],
    ['w4_step4b_deductions', 'Step 4(b) · Deductions'],
    ['additional_withholding', 'Step 4(c) · Extra withholding per pay period'],
  ],
} as const;

const RECEIPT_AUTO_CLOSE_SECONDS = 60;

interface SignPayload {
  review: W4Review;
  ceremony: { id: string; digest: string; text: string };
  legal_name: string;
  identity_note: string;
  assisted_notice: string;
}

function textValue(values: W4Entries, field: string): string {
  const value = values[field];
  return typeof value === 'string' ? value : '';
}

function dependentCredits(entries: W4Entries): number {
  return (w4AmountInCents(textValue(entries, 'step3_children_credit')) ?? 0)
    + (w4AmountInCents(textValue(entries, 'step3_other_dependents_credit')) ?? 0);
}

function YesNoField({
  field,
  label,
  value,
  onChange,
}: {
  field: string;
  label: string;
  value: boolean | null | undefined;
  onChange: (answer: boolean) => void;
}): ReactElement {
  return (
    <fieldset className="space-y-2">
      <legend className="text-sm font-semibold text-neutral-900">{label}</legend>
      {[true, false].map((answer) => (
        <label key={String(answer)} className="flex min-h-11 cursor-pointer items-center gap-3 text-base text-neutral-900">
          <input
            type="radio"
            name={field}
            required
            checked={value === answer}
            onChange={() => onChange(answer)}
            className="h-4 w-4"
          />
          <span>{answer ? 'Yes' : 'No'}</span>
        </label>
      ))}
    </fieldset>
  );
}

function TextInputField({
  id,
  label,
  value,
  onChange,
  required = false,
  disabled = false,
  type = 'text',
  inputMode,
  maxLength,
  pattern,
  hint,
  invalid = false,
  inputRef,
}: {
  id: string;
  label: string;
  value?: string;
  onChange?: (value: string) => void;
  required?: boolean;
  disabled?: boolean;
  type?: 'text' | 'password';
  inputMode?: 'numeric' | 'decimal' | 'text';
  maxLength?: number;
  pattern?: string;
  hint?: ReactElement | string;
  invalid?: boolean;
  inputRef?: React.RefObject<HTMLInputElement | null>;
}): ReactElement {
  const hintId = hint ? `${id}-hint` : undefined;
  return (
    <div className="space-y-1.5">
      <label htmlFor={id} className="block text-sm font-semibold text-neutral-900">
        {label}
      </label>
      <input
        ref={inputRef}
        id={id}
        type={type}
        required={required}
        disabled={disabled}
        inputMode={inputMode}
        maxLength={maxLength}
        pattern={pattern}
        autoComplete="off"
        autoCorrect="off"
        autoCapitalize="off"
        spellCheck={false}
        aria-describedby={hintId}
        aria-invalid={invalid || undefined}
        value={value}
        onChange={onChange ? (event) => onChange(event.target.value) : undefined}
        className="block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3.5 py-2.5 text-base text-neutral-950 focus:border-primary-600 focus:outline-none focus:ring-2 focus:ring-primary-500/30 disabled:bg-neutral-100 disabled:text-neutral-500"
      />
      {hint && (
        <p id={hintId} className="text-sm text-neutral-600">
          {hint}
        </p>
      )}
    </div>
  );
}

function StepFields({
  screen,
  year,
  copy,
  entries,
  setEntry,
}: {
  screen: 'filing' | 'jobs' | 'credits' | 'adjustments' | 'exempt';
  year: number;
  copy: W4Copy;
  entries: W4Entries;
  setEntry: (key: string, value: string | boolean) => void;
}): ReactElement {
  const nra = entries.nonresident_alien === true;
  const exempt = entries.exempt_intent === true;
  const pages = w4PageLayout(year);
  const official = (text: string): ReactElement => <IrsText text={text} nra={nra} pages={pages} />;

  if (screen === 'exempt') {
    return (
      <div className="space-y-4">
        <p className="text-base leading-6 text-neutral-800">{official(copy.exempt)}</p>
        {nra ? (
          <p className="text-base font-medium text-neutral-900">Notice 1392 says, “Do not claim that you are exempt.”</p>
        ) : (
          <YesNoField
            field="withholding_exempt"
            label="Do you claim exemption from withholding?"
            value={entries.withholding_exempt === true ? true : entries.withholding_exempt === false ? false : null}
            onChange={(checked) => setEntry('withholding_exempt', checked)}
          />
        )}
        <p className="text-sm text-neutral-600">Claiming exemption clears Steps 1(c) through 4.</p>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      {exempt && <p className="rounded-xl bg-neutral-100 px-3.5 py-2.5 text-sm text-neutral-700">These entries are blank when you claim exemption.</p>}
      {screen === 'filing' && (
        <>
          <fieldset className="space-y-2.5" disabled={exempt || nra}>
            <legend className="text-sm font-semibold text-neutral-900">Filing status</legend>
            {Object.entries(copy.filing.options).map(([value, label]) => (
              <label key={value} className="flex min-h-11 cursor-pointer items-start gap-3 text-base text-neutral-900">
                <input
                  type="radio"
                  name="filing_status"
                  required
                  value={value}
                  checked={entries.filing_status === value}
                  onChange={() => setEntry('filing_status', value)}
                  className="mt-1.5 h-4 w-4 shrink-0"
                />
                <span>{label}</span>
              </label>
            ))}
          </fieldset>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.filing.caution)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.filing.tip)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.filing.skip)}</p>
          {nra && (
            <p className="text-sm font-medium text-neutral-900">
              Notice 1392 requires Single or Married filing separately, regardless of your actual filing status.
            </p>
          )}
        </>
      )}
      {screen === 'jobs' && (
        <>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.intro)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.a)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.b)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.c)}</p>
          <label className="flex min-h-11 cursor-pointer items-center gap-3 text-base font-semibold text-neutral-900">
            <input
              type="checkbox"
              checked={entries.w4_step2_multiple_jobs === true}
              disabled={exempt}
              onChange={(event) => setEntry('w4_step2_multiple_jobs', event.target.checked)}
              className="h-4 w-4"
            />
            <span>Check the box in Step 2(c)</span>
          </label>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.end)}</p>
          {nra && (
            <>
              <p className="text-sm leading-6 text-neutral-700">
                Under {official('Notice 1392')}, Step 2 is for your own jobs only, not a spouse’s job. If you use Step 2(b), “Nonresident Alien” goes on only one Form W-4. If you use Step 2(c), which is for two jobs only, it goes only on the form for your highest paying job. Otherwise, it goes on your Form W-4.
              </p>
              <YesNoField
                field="nra_notation"
                label="Should “Nonresident Alien” appear on this Form W-4?"
                value={typeof entries.nra_notation === 'boolean' ? entries.nra_notation : null}
                onChange={(checked) => setEntry('nra_notation', checked)}
              />
            </>
          )}
        </>
      )}
      {screen === 'credits' && (
        <>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.credits.intro)}</p>
          {nra && (
            <p className="text-sm leading-6 text-neutral-700">
              See {official('Notice 1392')} for which nonresident aliens may claim credits in Step 3. Cornerstone reviews entries you make here.
            </p>
          )}
        </>
      )}
      {screen === 'adjustments' && nra && (
        <p className="text-sm leading-6 text-neutral-700">
          {official('Notice 1392')} explains limits on itemized deductions that may apply to you.
        </p>
      )}
      {(screen === 'credits' || screen === 'adjustments') && AMOUNT_FIELDS[screen].map(([key, label]) => (
        <TextInputField
          key={key}
          id={`assisted-w4-${key}`}
          label={label}
          hint={official(copy[screen][key])}
          inputMode="decimal"
          maxLength={11}
          pattern={'[0-9]{1,8}(\\.[0-9]{1,2})?'}
          disabled={exempt}
          value={textValue(entries, key)}
          onChange={(value) => setEntry(key, value)}
        />
      ))}
    </div>
  );
}

export function AssistedW4SignPage(): ReactElement {
  const [screen, setScreen] = useState<AssistedScreen>('verifying');
  const [session, setSession] = useState<AssistedW4RedeemedSession | null>(null);
  const [entries, setEntries] = useState<W4Entries>({});
  const [ssnVerified, setSsnVerified] = useState(false);
  const [ssnLast4, setSsnLast4] = useState<string | null>(null);
  const [signPayload, setSignPayload] = useState<SignPayload | null>(null);
  const [typedName, setTypedName] = useState('');
  const [receipt, setReceipt] = useState<AssistedW4Receipt | null>(null);
  const [deadlines, setDeadlines] = useState<{ idleExpiresAt: string; expiresAt: string } | null>(null);
  const [countdown, setCountdown] = useState(RECEIPT_AUTO_CLOSE_SECONDS);
  const [endedMessage, setEndedMessage] = useState('Sign in again to return to Payroll.');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<{ code?: string; message: string } | null>(null);

  const sessionTokenRef = useRef<string | null>(null);
  const pendingGrantRef = useRef<string | null>(null);
  const sessionEpochRef = useRef(0);
  const requestAbortRef = useRef<AbortController | null>(null);
  const ssnInputRef = useRef<HTMLInputElement | null>(null);
  const headingRef = useRef<HTMLHeadingElement | null>(null);

  const wipeAllMemory = useCallback(() => {
    sessionEpochRef.current += 1;
    requestAbortRef.current?.abort();
    requestAbortRef.current = null;
    sessionTokenRef.current = null;
    pendingGrantRef.current = null;
    if (ssnInputRef.current) ssnInputRef.current.value = '';
    setDeadlines(null);
    setSession(null);
    setEntries({});
    setSsnVerified(false);
    setSsnLast4(null);
    setSignPayload(null);
    setTypedName('');
    setBusy(false);
    setError(null);
  }, []);

  const endAndRevoke = useCallback((message: string, keepalive = false) => {
    const token = sessionTokenRef.current;
    const grant = pendingGrantRef.current;
    wipeAllMemory();
    setReceipt(null);
    setEndedMessage(message);
    setScreen('ended');
    if (token) {
      void w4AssistedApi.cancelSession(token, { keepalive }).catch(() => {});
    } else if (grant) {
      void w4AssistedApi.abortGrant(grant, 'cancelled').catch(() => {});
    }
  }, [wipeAllMemory]);

  // Set page title and focus heading on screen changes.
  const formYear = session?.edition.year;
  const heading = screen === 'credits' ? w4CreditsHeading(formYear) : HEADINGS[screen];
  useEffect(() => {
    document.title = `${heading} · Form W-4`;
    headingRef.current?.focus({ preventScroll: true });
    window.scrollTo?.(0, 0);
  }, [heading]);

  // Redeem the one-time launch grant on mount AFTER confirming
  // manager sign-out in the browser (and letting the server confirm Clerk revocation).
  useEffect(() => {
    stopAnalyticsForAssistedW4();
    const controller = new AbortController();
    const epoch = sessionEpochRef.current;
    requestAbortRef.current = controller;
    if (!pendingGrantRef.current) {
      pendingGrantRef.current = takePendingLaunchGrant();
    }
    const grant = pendingGrantRef.current;
    if (!grant) {
      setEndedMessage('This assisted W-4 session has ended or was reloaded. Ask your manager to sign in and start a new session.');
      setScreen('ended');
      return () => {
        if (requestAbortRef.current === controller) requestAbortRef.current = null;
        controller.abort();
      };
    }

    void (async () => {
      let redeemStarted = false;
      let redeemedToken: string | null = null;
      try {
        const signedOut = await verifyManagerSignedOut();
        if (controller.signal.aborted || sessionEpochRef.current !== epoch) return;
        if (!signedOut) {
          await w4AssistedApi.abortGrant(grant, 'signout_failed').catch(() => {});
          if (pendingGrantRef.current === grant) pendingGrantRef.current = null;
          if (controller.signal.aborted || sessionEpochRef.current !== epoch) return;
          setEndedMessage('Manager sign-out could not be confirmed. The handoff was cancelled and no employee screen was opened.');
          setScreen('ended');
          return;
        }

        // The launch handle can cancel an in-flight or lost redeem response.
        redeemStarted = true;
        const redeemed = await w4AssistedApi.redeemGrant(grant, controller.signal);
        if (!redeemed || typeof redeemed.session_token !== 'string' || !redeemed.session_token) {
          throw new AssistedW4Error('invalid_response', 'Could not open this assisted W-4 session.', 200);
        }
        redeemedToken = redeemed.session_token;
        if (controller.signal.aborted || sessionEpochRef.current !== epoch) {
          void w4AssistedApi.cancelSession(redeemed.session_token, { keepalive: true }).catch(() => {});
          return;
        }

        // ACK can commit while the page is leaving. From this point on, exit
        // cleanup must use the rotated token even while the form is still hidden.
        sessionTokenRef.current = redeemedToken;
        pendingGrantRef.current = null;
        const acked = await w4AssistedApi.acknowledgeSession(redeemed.session_token, controller.signal);
        if (controller.signal.aborted || sessionEpochRef.current !== epoch) {
          if (sessionTokenRef.current === redeemedToken) {
            sessionTokenRef.current = null;
            void w4AssistedApi.cancelSession(redeemedToken, { keepalive: true }).catch(() => {});
          }
          return;
        }

        setDeadlines({
          idleExpiresAt: acked?.idle_expires_at ?? redeemed.idle_expires_at,
          expiresAt: acked?.expires_at ?? redeemed.expires_at,
        });
        setSession(redeemed);
        setEntries(redeemed.suggested_entries);
        setScreen('identity');
      } catch (caught) {
        const abortedLocally = controller.signal.aborted || sessionEpochRef.current !== epoch;
        if (redeemedToken) {
          if (sessionTokenRef.current === redeemedToken) {
            sessionTokenRef.current = null;
            void w4AssistedApi.cancelSession(redeemedToken, { keepalive: true }).catch(() => {});
          }
        } else if (redeemStarted && pendingGrantRef.current === grant) {
          const isAmbiguous =
            abortedLocally
            || !(caught instanceof AssistedW4Error)
            || caught.status >= 500
            || caught.status < 400
            || caught.code === 'invalid_response'
            || caught.code === `http_${caught.status}`;
          if (isAmbiguous) {
            void w4AssistedApi.abortGrant(grant, 'cancelled').catch(() => {});
          }
        }
        if (pendingGrantRef.current === grant) pendingGrantRef.current = null;
        if (abortedLocally) return;
        const message = caught instanceof Error
          ? caught.message
          : 'This assisted W-4 handoff link is no longer valid. Ask your manager to start a new session.';
        setEndedMessage(message);
        setScreen('ended');
      }
    })();

    return () => {
      if (requestAbortRef.current === controller) requestAbortRef.current = null;
      controller.abort();
    };
  }, []);

  // Wipe and revoke synchronously on pagehide, beforeunload, Back/Forward, and bfcache restore.
  useEffect(() => {
    const handlePageHide = () => {
      endAndRevoke('This assisted W-4 session ended when you left the page. Sign in again to return to Payroll.', true);
    };

    const handlePageShow = (event: PageTransitionEvent) => {
      if (event.persisted) {
        endAndRevoke('This assisted W-4 session ended when you left the page. Sign in again to return to Payroll.', true);
      }
    };

    const handlePopState = () => {
      endAndRevoke('This assisted W-4 session ended when browser navigation was used. Sign in again to return to Payroll.', true);
    };

    window.addEventListener('pagehide', handlePageHide);
    window.addEventListener('beforeunload', handlePageHide);
    window.addEventListener('pageshow', handlePageShow);
    window.addEventListener('popstate', handlePopState);
    return () => {
      window.removeEventListener('pagehide', handlePageHide);
      window.removeEventListener('beforeunload', handlePageHide);
      window.removeEventListener('pageshow', handlePageShow);
      window.removeEventListener('popstate', handlePopState);
    };
  }, [endAndRevoke]);

  // Enforce idle and hard deadlines client-side so an abandoned shared device
  // blanks employee data immediately instead of leaving it on screen until click.
  useEffect(() => {
    if (!deadlines || screen === 'verifying' || screen === 'receipt' || screen === 'ended') return;
    const idleMs = Date.parse(deadlines.idleExpiresAt);
    const hardMs = Date.parse(deadlines.expiresAt);
    const valid = [idleMs, hardMs].filter((ts) => Number.isFinite(ts));
    if (valid.length === 0) return;

    const earliest = Math.min(...valid);
    const delay = Math.min(Math.max(0, earliest - Date.now()), 2_147_483_647);
    const timer = window.setTimeout(() => {
      endAndRevoke('This assisted W-4 session timed out. Ask your manager to start a new session.', true);
    }, delay);
    return () => window.clearTimeout(timer);
  }, [deadlines, screen, endAndRevoke]);

  // 60-second automatic transition from plain receipt to clean signed-out screen.
  useEffect(() => {
    if (screen !== 'receipt') return;
    setCountdown(RECEIPT_AUTO_CLOSE_SECONDS);
    const interval = window.setInterval(() => {
      setCountdown((remaining) => {
        if (remaining <= 1) {
          window.clearInterval(interval);
          setReceipt(null);
          setEndedMessage('Sign in again to return to Payroll.');
          setScreen('ended');
          return 0;
        }
        return remaining - 1;
      });
    }, 1000);
    return () => window.clearInterval(interval);
  }, [screen]);

  function setEntry(key: string, value: string | boolean): void {
    setEntries((old) => {
      const updated = { ...old, [key]: value };
      if (key === 'w4_dependent_credit') return { ...updated, step3_total_manual: true };
      if (key !== 'step3_children_credit' && key !== 'step3_other_dependents_credit') return updated;

      const savedTotal = w4AmountInCents(textValue(old, 'w4_dependent_credit'));
      const manual = typeof old.step3_total_manual === 'boolean'
        ? old.step3_total_manual
        : savedTotal !== null && savedTotal !== dependentCredits(old);
      const total = dependentCredits(updated);
      const hasComponent = textValue(updated, 'step3_children_credit') || textValue(updated, 'step3_other_dependents_credit');
      return {
        ...updated,
        step3_total_manual: manual,
        w4_dependent_credit: manual ? old.w4_dependent_credit : hasComponent ? (total / 100).toFixed(2) : '',
      };
    });
  }

  function handleStepError(caught: unknown): void {
    if (caught instanceof AssistedW4Error) {
      if (caught.status === 410 || caught.status === 401) {
        endAndRevoke(caught.message);
        return;
      }
      if (caught.code === 'w4_ssn_mismatch' && screen !== 'identity') {
        setScreen('identity');
      }
      setError({ code: caught.code, message: caught.message });
      return;
    }
    setError({ message: caught instanceof Error ? caught.message : 'We couldn’t finish that step. Try again.' });
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (busy || !session || !sessionTokenRef.current) return;

    const token = sessionTokenRef.current;
    const epoch = sessionEpochRef.current;
    requestAbortRef.current?.abort();
    const requestController = new AbortController();
    requestAbortRef.current = requestController;
    setBusy(true);
    setError(null);
    try {
      if (screen === 'sign' && signPayload) {
        const result = await w4AssistedApi.sign(token, {
          w4_entries: signPayload.review.entries,
          payload_sha256: signPayload.review.payload_sha256,
          ceremony_version_id: signPayload.ceremony.id,
          ceremony_digest: signPayload.ceremony.digest,
          typed_name: typedName,
        }, requestController.signal);
        if (sessionEpochRef.current !== epoch) return;
        // Wipe all entries, identity info, and session token immediately on sign.
        wipeAllMemory();
        setReceipt(result);
        setScreen('receipt');
        return;
      }

      if (W4_STEPS.includes(screen as W4Step)) {
        const currentStep = screen as W4Step;
        const ssnValue = currentStep === 'identity' ? ssnInputRef.current?.value : undefined;
        if (ssnInputRef.current) ssnInputRef.current.value = '';

        const payloadEntries: W4Entries = { ...entries };
        if (currentStep === 'exempt') {
          payloadEntries.withholding_exempt = entries.nonresident_alien === true ? false : entries.withholding_exempt === true;
        }

        const saved = await w4AssistedApi.saveStep(token, {
          step: currentStep,
          w4_entries: payloadEntries,
          ...(ssnValue ? { ssn: ssnValue } : {}),
        }, requestController.signal);
        if (sessionEpochRef.current !== epoch) return;
        setDeadlines({ idleExpiresAt: saved.idle_expires_at, expiresAt: saved.expires_at });
        setEntries(saved.entries);
        setSsnVerified(saved.ssn_verified);
        setSsnLast4(saved.ssn_last4);

        if (currentStep === 'review' && saved.review && saved.ceremony) {
          setSignPayload({
            review: saved.review,
            ceremony: saved.ceremony,
            legal_name: saved.legal_name ?? session.legal_name,
            identity_note: saved.identity_note ?? session.identity_note,
            assisted_notice: saved.assisted_notice ?? session.assisted_notice,
          });
          setTypedName('');
          setScreen('sign');
        } else {
          const nextStep = W4_STEPS.find((step) => !saved.steps.includes(step)) ?? 'review';
          setScreen(nextStep);
        }
      }
    } catch (caught) {
      if (sessionEpochRef.current !== epoch || requestController.signal.aborted) return;
      handleStepError(caught);
    } finally {
      if (requestAbortRef.current === requestController) {
        requestAbortRef.current = null;
      }
      if (sessionEpochRef.current === epoch) {
        setBusy(false);
      }
    }
  }

  const stepIndex = W4_STEPS.indexOf(screen as W4Step);
  const referenceStep = screen === 'filing' || screen === 'jobs' || screen === 'credits' || screen === 'adjustments' || screen === 'exempt'
    ? screen
    : null;
  const nra = entries.nonresident_alien === true;
  const errorCode = error?.code;

  return (
    <div
      className="assisted-w4-scope min-h-screen bg-neutral-50 text-neutral-900"
      data-ph-no-capture
      data-ph-no-autocapture
    >
      <header className="border-b border-neutral-200 bg-white">
        <div className="mx-auto flex max-w-2xl items-center justify-between gap-3 px-4 py-3.5 sm:px-6">
          <div className="flex min-w-0 items-center gap-2.5">
            <span className="flex h-8 w-8 shrink-0 items-center justify-center rounded-lg bg-primary-50 text-primary-700" aria-hidden="true">
              <Lock className="h-4 w-4" />
            </span>
            <div className="min-w-0">
              <p className="truncate text-sm font-semibold text-neutral-950">
                {session ? `${session.company_name} · ${session.form_year} Form W-4` : 'Assisted Form W-4'}
              </p>
              <p className="text-xs text-neutral-600">Employee-only signing screen</p>
            </div>
          </div>
          {session && screen !== 'receipt' && screen !== 'ended' && (
            <button
              type="button"
              disabled={busy}
              onClick={() => endAndRevoke('Assisted W-4 signing was cancelled. Sign in again to return to Payroll.')}
              className="inline-flex min-h-10 shrink-0 items-center rounded-lg border border-neutral-300 bg-white px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-50 disabled:opacity-50"
            >
              Cancel and close
            </button>
          )}
        </div>
      </header>

      <main className="mx-auto max-w-2xl space-y-5 px-4 py-6 sm:px-6 sm:py-8">
        <div className="space-y-1">
          <h1
            ref={headingRef}
            tabIndex={-1}
            className="text-2xl font-bold tracking-tight text-neutral-950 focus:outline-none sm:text-3xl"
          >
            {heading}
          </h1>
          {stepIndex >= 0 && (
            <p className="text-sm text-neutral-600">
              Page {stepIndex + 1} of {W4_STEPS.length}
            </p>
          )}
        </div>

        {screen === 'verifying' && (
          <section className="rounded-2xl border border-neutral-200 bg-white p-6 shadow-xs" role="status">
            <p className="text-base text-neutral-700">Confirming sign-out and preparing your Form W-4…</p>
          </section>
        )}

        {screen === 'ended' && (
          <section className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-6 shadow-xs">
            <div className="flex items-start gap-3">
              <ShieldAlert className="mt-0.5 h-5 w-5 shrink-0 text-neutral-600" aria-hidden="true" />
              <div className="space-y-1.5">
                <p className="text-base font-semibold text-neutral-950">This device is signed out.</p>
                <p className="text-sm leading-6 text-neutral-700">{endedMessage}</p>
              </div>
            </div>
            <div>
              <a
                href="/login"
                onClick={(event) => {
                  event.preventDefault();
                  assistedW4Navigation.replace('/login');
                }}
                className="inline-flex min-h-11 items-center justify-center rounded-xl bg-primary-700 px-5 text-sm font-semibold text-white hover:bg-primary-800"
              >
                Sign in to Payroll
              </a>
            </div>
          </section>
        )}

        {screen === 'receipt' && receipt && (
          <section className="space-y-5 rounded-2xl border border-emerald-200 bg-white p-6 shadow-xs" role="status">
            <div className="flex items-start gap-3">
              <CheckCircle2 className="mt-0.5 h-6 w-6 shrink-0 text-emerald-700" aria-hidden="true" />
              <div className="space-y-2">
                <p className="text-lg font-semibold text-neutral-950">
                  W-4 received on {longDate(receipt.received_on)}. You can hand this device back to {receipt.facilitator_name}.
                </p>
                <p className="text-sm leading-6 text-neutral-700">
                  Cornerstone is reviewing your Form W-4. For your privacy, your withholding entries and Social Security number are not shown here.
                </p>
                <p className="text-xs text-neutral-600">
                  This screen closes automatically in {countdown} seconds.
                </p>
              </div>
            </div>
            <div>
              <button
                type="button"
                onClick={() => {
                  setReceipt(null);
                  setEndedMessage('Sign in again to return to Payroll.');
                  setScreen('ended');
                }}
                className="inline-flex min-h-11 items-center justify-center rounded-xl bg-primary-700 px-5 text-sm font-semibold text-white hover:bg-primary-800"
              >
                Finish &amp; close
              </button>
            </div>
          </section>
        )}

        {session && screen !== 'verifying' && screen !== 'receipt' && screen !== 'ended' && (
          <>
            <section className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs sm:p-6">
              <form
                aria-label={heading}
                className="space-y-5"
                autoComplete="off"
                data-ph-no-capture
                data-ph-no-autocapture
                onSubmit={(event) => void handleSubmit(event)}
                aria-busy={busy}
              >
                {error && (
                  <div
                    role="alert"
                    className="rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-sm font-medium text-red-900"
                  >
                    {error.message}
                  </div>
                )}

                <fieldset disabled={busy} className="min-w-0 space-y-5">
                  {screen === 'identity' && (
                    <>
                      <div className="space-y-2 rounded-xl border border-primary-100 bg-primary-50/70 p-4 text-sm leading-6 text-neutral-900">
                        <p className="font-semibold">{session.identity_note}</p>
                        <p>{session.assisted_notice}</p>
                      </div>
                      <p className="text-sm text-neutral-700">
                        <a
                          href={session.edition.source_url}
                          className="emp-link-inline"
                          target="_blank"
                          rel="noreferrer"
                        >
                          View the official IRS Form W-4
                        </a>
                        {' · '}Guam employers use the federal Form W-4 for Guam income tax withholding.
                      </p>
                      <p className="text-base text-neutral-900">
                        Name on record: <strong>{session.legal_name}</strong>
                      </p>

                      {IDENTITY_FIELDS.map(([key, label, required]) => (
                        <TextInputField
                          key={key}
                          id={`assisted-w4-${key}`}
                          label={label}
                          required={required}
                          value={textValue(entries, key)}
                          maxLength={key === 'middle_initial' ? 1 : key === 'state' ? 2 : key === 'zip' ? 10 : 80}
                          pattern={key === 'state' ? '[A-Za-z]{2}' : key === 'zip' ? '[0-9]{5}(\\x2D[0-9]{4})?' : undefined}
                          inputMode={key === 'zip' ? 'numeric' : undefined}
                          onChange={(value) => setEntry(key, value)}
                        />
                      ))}

                      <TextInputField
                        id="assisted-w4-ssn"
                        inputRef={ssnInputRef}
                        label="Social Security number"
                        type="password"
                        inputMode="numeric"
                        required={!ssnVerified || errorCode === 'w4_ssn_mismatch'}
                        maxLength={16}
                        invalid={errorCode === 'w4_ssn_mismatch'}
                        hint={
                          ssnVerified
                            ? 'Your Social Security number was verified for this session. Enter it again if you need to recheck it.'
                            : 'Enter all nine digits so we can match your employer’s record.'
                        }
                      />

                      <YesNoField
                        field="nonresident_alien"
                        label="Are you a nonresident alien for tax purposes?"
                        value={typeof entries.nonresident_alien === 'boolean' ? entries.nonresident_alien : null}
                        onChange={(answer) => setEntry('nonresident_alien', answer)}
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
                            onChange={(event) => setEntry('exempt_intent', event.target.checked)}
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
                      year={session.edition.year}
                      copy={session.edition.text}
                      entries={entries}
                      setEntry={setEntry}
                    />
                  )}

                  {screen === 'review' && (
                    <>
                      <W4Selections entries={entries} ssnLast4={ssnLast4 ?? undefined} />
                      <p className="text-sm text-neutral-700">
                        Review your entries carefully. Next, you will read the perjury statement and type your full legal name to sign.
                      </p>
                    </>
                  )}

                  {screen === 'sign' && signPayload && (
                    <div className="space-y-5" data-testid="assisted-w4-sign-screen">
                      {/* 1. Identity verification note & assisted general copy ABOVE selections */}
                      <div
                        data-testid="assisted-w4-identity-notice"
                        className="space-y-2 rounded-xl border border-primary-100 bg-primary-50/70 p-4 text-sm leading-6 text-neutral-900"
                      >
                        <p className="font-semibold">{signPayload.identity_note}</p>
                        <p>{signPayload.assisted_notice}</p>
                      </div>
                      <p className="text-base text-neutral-900">
                        Name on record: <strong>{signPayload.legal_name}</strong>
                      </p>

                      {/* 2. Review of W-4 selections */}
                      <div data-testid="assisted-w4-selections">
                        <W4Selections
                          entries={signPayload.review.entries}
                          ssnLast4={signPayload.review.ssn_last4}
                        />
                      </div>

                      {/* 3. Verbatim jurat & signing instruction IMMEDIATELY BELOW selections */}
                      <div
                        data-testid="assisted-w4-jurat"
                        className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm leading-6 text-neutral-900"
                      >
                        {signPayload.ceremony.text.split(/\n\s*\n/).map((paragraph) => (
                          <p key={paragraph}>{paragraph}</p>
                        ))}
                      </div>

                      {/* 4. Typed full legal name as the final entry immediately below the jurat */}
                      <div data-testid="assisted-w4-signature-entry">
                        <TextInputField
                          id="assisted-w4-typed-name"
                          label="Type your full legal name"
                          maxLength={180}
                          required
                          value={typedName}
                          invalid={errorCode === 'w4_name_mismatch'}
                          onChange={(value) => setTypedName(value)}
                        />
                      </div>
                    </div>
                  )}

                  <div className="flex flex-wrap items-center gap-3 pt-1">
                    <button
                      type="submit"
                      disabled={busy || errorCode === 'w4_ssn_attempt_limit'}
                      className="inline-flex min-h-11 items-center justify-center rounded-xl bg-primary-700 px-5 text-sm font-semibold text-white hover:bg-primary-800 disabled:cursor-not-allowed disabled:opacity-55"
                    >
                      {busy
                        ? 'Working…'
                        : screen === 'review'
                          ? 'Continue to sign'
                          : screen === 'sign'
                            ? 'Sign W-4'
                            : 'Continue'}
                    </button>

                    {(stepIndex > 0 || screen === 'sign') && (
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => {
                          setError(null);
                          setTypedName('');
                          setScreen(screen === 'sign' ? 'review' : W4_STEPS[stepIndex - 1]);
                        }}
                        className="inline-flex min-h-11 items-center justify-center rounded-xl border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:bg-neutral-50 disabled:opacity-55"
                      >
                        Back
                      </button>
                    )}
                  </div>
                </fieldset>
              </form>
            </section>

            {referenceStep && (
              <W4References
                active={referenceStep}
                year={session.edition.year}
                copy={session.edition.text}
                nra={nra}
                disabled={entries.exempt_intent === true || busy}
                onUseJobs={(value) => setEntries((old) => ({ ...old, additional_withholding: value, w4_step2_multiple_jobs: false }))}
                onUseDeductions={(value) => setEntry('w4_step4b_deductions', value)}
              />
            )}
          </>
        )}
      </main>
    </div>
  );
}
