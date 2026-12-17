// Signing in with a phone number (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §3).
// Clerk's own form never takes a phone number: the API checks the number and
// password and returns a one-use ticket, then Clerk texts the code and
// finishes the sign-in (EmployeeAuthValue.beginPhoneSignIn).
import { useEffect, useMemo, useState, type FormEvent, type ReactElement } from 'react';
import { createEmployeeApi, EmployeeApiError } from './api';
import { API_BASE_URL } from './config';
import { useEmployeeAuth, type PhoneCodeProblem, type PhoneCodeStep } from './contexts';
import { rateLimitedText, signInPhone } from './signupState';
import { EmpButton, Field, FormMessage } from './ui';

const RESEND_WAIT_SECONDS = 30;
const NO_MATCH = "That phone number and password don't match. Check them and try again, or ask your manager for help.";
const TRY_LATER = "We couldn't sign you in right now. Try again in a minute.";

const codeProblems: Record<PhoneCodeProblem, string> = {
  wrong: "That code isn't right. Check the newest text and try again.",
  expired: 'That code no longer works. Send a new one.',
  too_many: 'Too many tries. Wait a minute, then send a new code.',
  failed: "We couldn't check that code. Try again, or start over.",
};

// Marks this device as one that gave the right password before, so other
// people's wrong guesses at the number can't stop it. It opens nothing.
const DEVICE_KEY = 'employee-phone-sign-in-device';

function readDeviceToken(): string | null {
  try {
    return localStorage.getItem(DEVICE_KEY);
  } catch {
    return null;
  }
}

function keepDeviceToken(token: string): void {
  try {
    localStorage.setItem(DEVICE_KEY, token);
  } catch {
    // Storage blocked: the shared limits apply to the next sign-in.
  }
}

function startProblem(error: unknown): string {
  if (!(error instanceof EmployeeApiError)) return TRY_LATER;
  if (error.kind === 'phone_sign_in_failed') return NO_MATCH;
  if (error.kind === 'rate_limited') return rateLimitedText(error.retryAfterSeconds);
  if (error.kind === 'offline' || error.kind === 'network') return "We couldn't connect. Check your internet and try again.";
  return TRY_LATER;
}

/**
 * Number and password, then the texted code. Once the code is right the
 * session is active and the signed-in routes take over. lastStep: the same
 * form finishing a sign-up.
 */
export function PhoneSignInForm({ phoneNumber, lastStep = false, onUseEmail }: { phoneNumber?: string; lastStep?: boolean; onUseEmail?: () => void }): ReactElement {
  const { beginPhoneSignIn } = useEmployeeAuth();
  const api = useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken: async () => null }), []);
  const [phone, setPhone] = useState(phoneNumber ?? '');
  const [password, setPassword] = useState('');
  const [problems, setProblems] = useState<{ phone?: string; password?: string }>({});
  const [code, setCode] = useState('');
  const [codeError, setCodeError] = useState<string | undefined>();
  const [step, setStep] = useState<PhoneCodeStep | null>(null);
  const [message, setMessage] = useState<{ tone: 'bad' | 'good'; text: string } | null>(null);
  const [working, setWorking] = useState(false);
  const [wait, setWait] = useState(0);
  const onCodeStep = step !== null;

  useEffect(() => {
    if (wait <= 0) return;
    const timer = window.setTimeout(() => setWait((left) => left - 1), 1000);
    return () => window.clearTimeout(timer);
  }, [wait]);

  useEffect(() => {
    if (onCodeStep) document.scrollingElement?.scrollTo?.(0, 0);
  }, [onCodeStep]);

  const start = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (working) return;
    const number = signInPhone(phone);
    const found: { phone?: string; password?: string } = {};
    if (!number) found.phone = 'Enter your mobile number, like 671 555 0123.';
    if (!password) found.password = 'Enter your password.';
    setProblems(found);
    setMessage(null);
    if (!number || !password) return;
    setWorking(true);
    try {
      const started = await api.startPhoneSignIn(number, password, readDeviceToken());
      if (started.deviceToken) keepDeviceToken(started.deviceToken);
      const next = await beginPhoneSignIn(started.ticket);
      setPassword('');
      setCode('');
      setCodeError(undefined);
      setStep(next);
      setWait(RESEND_WAIT_SECONDS);
    } catch (error) {
      setMessage({ tone: 'bad', text: startProblem(error) });
    } finally {
      setWorking(false);
    }
  };

  const verify = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!step || working) return;
    const digits = code.replace(/\D/g, '');
    setMessage(null);
    if (digits.length !== 6) {
      setCodeError('Enter the 6-digit code from the text.');
      return;
    }
    setCodeError(undefined);
    setWorking(true);
    const problem = await step.verify(digits);
    if (problem) setCodeError(codeProblems[problem]);
    setWorking(false);
  };

  const resend = async (): Promise<void> => {
    if (!step || working || wait > 0) return;
    setWorking(true);
    setCodeError(undefined);
    const problem = await step.resend();
    setMessage(problem
      ? { tone: 'bad', text: problem === 'too_many' ? 'Too many tries. Wait a minute, then try again.' : "We couldn't send a new code. Try again, or start over." }
      : { tone: 'good', text: 'We sent a new code.' });
    setCode('');
    setWait(RESEND_WAIT_SECONDS);
    setWorking(false);
  };

  if (step) {
    return (
      <form className="emp-form emp-auth-form" onSubmit={(event) => { void verify(event); }} noValidate>
        <div className="space-y-2">
          {lastStep && <p className="emp-step">Last step</p>}
          <h1 className="emp-h1">Enter the code</h1>
          <p className="emp-lead">We sent a 6-digit code to the phone ending in {phone.replace(/\D/g, '').slice(-4)}.</p>
        </div>
        <Field
          label="Code"
          inputMode="numeric"
          autoComplete="one-time-code"
          maxLength={8}
          value={code}
          onChange={(event) => setCode(event.target.value)}
          error={codeError}
          autoFocus
        />
        {message && <FormMessage tone={message.tone}>{message.text}</FormMessage>}
        <EmpButton type="submit" block disabled={working} aria-busy={working}>{working ? 'Checking…' : 'Sign in'}</EmpButton>
        <EmpButton variant="quiet" block disabled={working || wait > 0} onClick={() => { void resend(); }}>
          {wait > 0 ? `Send a new code in ${wait} seconds` : 'Send a new code'}
        </EmpButton>
        <EmpButton variant="quiet" block onClick={() => { setStep(null); setCode(''); setMessage(null); }}>Start over</EmpButton>
      </form>
    );
  }

  return (
    <form className="emp-form emp-auth-form" onSubmit={(event) => { void start(event); }} noValidate>
      <div className="space-y-2">
        {lastStep && <p className="emp-step">Last step</p>}
        <h1 className="emp-h1">Sign in with your phone</h1>
        {lastStep && <p className="emp-lead">Use the password you just chose. Then enter the code we text you to finish setting up.</p>}
      </div>
      <Field
        label="Mobile number"
        type="tel"
        inputMode="tel"
        autoComplete="username"
        value={phone}
        onChange={(event) => setPhone(event.target.value)}
        error={problems.phone}
      />
      <Field
        label="Password"
        type="password"
        autoComplete="current-password"
        value={password}
        onChange={(event) => setPassword(event.target.value)}
        error={problems.password}
      />
      {message && <FormMessage tone={message.tone}>{message.text}</FormMessage>}
      <EmpButton type="submit" block disabled={working} aria-busy={working}>{working ? 'Checking…' : 'Continue'}</EmpButton>
      <p className="emp-hint text-center">Next we'll text you a code. Forgot your password? Ask your manager.</p>
      {onUseEmail && <EmpButton variant="quiet" block onClick={onUseEmail}>Use my email instead</EmpButton>}
    </form>
  );
}
