import { useCallback, useEffect, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { CircleAlert, LoaderCircle, Lock, Power, RefreshCw, ShieldCheck, Timer, UserX, WifiOff, type LucideIcon } from 'lucide-react';
import { cn } from '@/lib/utils';
import {
  SECOND_FACTOR_REVERIFICATION_HINT,
  tokenShowsSecondFactorNotEnrolled,
  tokenShowsUnfinishedSecondFactor,
  waitForSecondFactorToken,
} from '@/lib/secondFactorSession';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError, StepUpCancelledError, StepUpRequiredError } from './api';
import { askManager } from './brand';
import { useBrand, useEmployeeAuth } from './contexts';
import { useDocumentTitle } from './hooks';
import { SECURITY_PATH } from './security';
import { EmpButton, EmpButtonLink } from './ui';

function StateIcon({ icon: Icon, tone = 'neutral' }: { icon: LucideIcon; tone?: 'neutral' | 'bad' }): ReactElement {
  return (
    <span aria-hidden="true" className={cn('grid size-[72px] place-items-center rounded-full', tone === 'bad' ? 'bg-danger-50 text-danger-700' : 'bg-neutral-200 text-neutral-800')}>
      <Icon className="size-[34px]" />
    </span>
  );
}

interface InlineStateProps {
  icon: LucideIcon;
  tone?: 'neutral' | 'bad';
  title: string;
  children: ReactNode;
  onRetry: () => void;
  onSignOut: () => void;
}

/**
 * A centered message inside the signed-in frame. The tabs are hidden while it
 * shows, so it always offers its own way out: Try again, Sign out, and who to ask.
 */
function InlineState({ icon, tone, title, children, onRetry, onSignOut }: InlineStateProps): ReactElement {
  useDocumentTitle(title);
  const brand = useBrand();
  return (
    <div className="emp-state" role="alert">
      <StateIcon icon={icon} tone={tone} />
      <h1 className="emp-h1">{title}</h1>
      <div className="space-y-2 text-neutral-600">{children}</div>
      <EmpButton className="mt-2 min-w-[200px]" onClick={onRetry}>
        <RefreshCw aria-hidden="true" className="size-6" />
        Try again
      </EmpButton>
      <EmpButton variant="quiet" onClick={onSignOut}>Sign out</EmpButton>
      <p className="text-[0.88rem] text-neutral-600">{askManager(brand, 'Still not working? Ask your manager')}</p>
    </div>
  );
}

interface StateActions {
  onRetry: () => void;
  onSignOut: () => void;
}

/** Laid out like Home: one column on a phone, two from 1024px. */
export function LoadingState(): ReactElement {
  useDocumentTitle('Loading');
  const bar = (className: string): ReactElement => <div className={cn('emp-skel', className)} />;
  const rows = (count: number): ReactElement[] => Array.from({ length: count }, (_, row) => (
    <div key={row} className="flex justify-between gap-4">
      {bar('h-4 w-1/2')}
      {bar('h-4 w-[22%]')}
    </div>
  ));
  return (
    <div className="emp-page" aria-busy="true">
      <span className="sr-only" role="status">Loading your pay…</span>
      {bar('h-8 w-[45%] max-w-64')}
      <div className="emp-home-grid">
        <div className="emp-column">
          <div className="emp-card space-y-4 p-4">
            {bar('h-4 w-[55%]')}
            {bar('h-12 w-[70%]')}
            {bar('h-4 w-[40%]')}
            {bar('h-12 w-full')}
          </div>
          <div className="emp-card space-y-4 p-4">{rows(4)}</div>
        </div>
        <div className="emp-column emp-wide-only">
          <div className="emp-card space-y-4 p-4">
            {bar('h-6 w-[60%]')}
            {bar('h-4 w-[40%]')}
          </div>
          <div className="emp-card space-y-4 p-4">{rows(3)}</div>
        </div>
      </div>
    </div>
  );
}

export function OfflineState(actions: StateActions): ReactElement {
  return (
    <InlineState icon={WifiOff} title="No internet connection" {...actions}>
      <p>For your privacy, your pay isn't saved on this phone. Connect to Wi-Fi or data to see it.</p>
    </InlineState>
  );
}

export function NetworkErrorState(actions: StateActions): ReactElement {
  return (
    <InlineState icon={WifiOff} title="We couldn't reach the server" {...actions}>
      <p>We couldn't reach the server. Check your Wi-Fi or signal, then try again.</p>
    </InlineState>
  );
}

export function ErrorState(actions: StateActions): ReactElement {
  return (
    <InlineState icon={CircleAlert} tone="bad" title="Something went wrong" {...actions}>
      <p>It's a problem on our end. Your pay info is safe. Try again in a minute.</p>
    </InlineState>
  );
}

export function RateLimitedState(actions: StateActions): ReactElement {
  return (
    <InlineState icon={Timer} title="Too many tries, wait a minute" {...actions}>
      <p>We paused for a moment to keep your account safe. Wait a minute, then try again.</p>
    </InlineState>
  );
}

export function TemporarilyUnavailableState(actions: StateActions): ReactElement {
  return (
    <InlineState icon={CircleAlert} title="Temporarily unavailable" {...actions}>
      <p>{EMPLOYEE_APP_UNAVAILABLE_MESSAGE}</p>
    </InlineState>
  );
}

/** A full-screen message outside the shell: the app is off, or access has ended. */
function FullScreenState({ icon, title, children, actions, focusHeading = false }: {
  icon: LucideIcon;
  title: string;
  children?: ReactNode;
  actions?: ReactNode;
  focusHeading?: boolean;
}): ReactElement {
  useDocumentTitle(title);
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (focusHeading) heading.current?.focus();
  }, [focusHeading]);
  return (
    <main className="emp-auth">
      <div className="emp-auth-grow" role="alert">
        <StateIcon icon={icon} />
        <h1 className="emp-h1" ref={heading} tabIndex={focusHeading ? -1 : undefined}>{title}</h1>
        {children}
      </div>
      {actions && <div className="space-y-2">{actions}</div>}
    </main>
  );
}

export function TenantUnavailableScreen({ onRetry }: { onRetry: () => void }): ReactElement {
  return (
    <FullScreenState icon={Power} title="This employee app isn't available yet" focusHeading actions={
      <EmpButton block onClick={onRetry}>Try again</EmpButton>
    }>
      <p className="emp-lead">If you were expecting access, contact your employer.</p>
    </FullScreenState>
  );
}

export function TenantConnectionErrorScreen({ onRetry }: { onRetry: () => void }): ReactElement {
  return (
    <FullScreenState icon={WifiOff} title="We couldn't open the app" focusHeading actions={
      <EmpButton block onClick={onRetry}>Try again</EmpButton>
    }>
      {/* A switched-off company's address fails like a dropped connection in the browser, so this covers both. */}
      <p className="emp-lead">Check your connection and try again. If this keeps happening, contact your employer.</p>
    </FullScreenState>
  );
}

export function SignInLoadErrorScreen(): ReactElement {
  return (
    <FullScreenState icon={CircleAlert} title="We couldn't load sign-in" focusHeading actions={
      <EmpButton block onClick={() => window.location.reload()}>Try again</EmpButton>
    } />
  );
}

export function UnavailableScreen({ onRetry, onSignOut, staffConsoleUrl }: { onRetry?: () => void; onSignOut?: () => void; staffConsoleUrl?: string | null }): ReactElement {
  const brand = useBrand();
  return (
    <FullScreenState icon={Power} title="The employee app isn't available right now" actions={<>
      {staffConsoleUrl && <a href={staffConsoleUrl} className="emp-btn emp-btn-primary emp-btn-block">Open staff console</a>}
      {onRetry && (
        <EmpButton block onClick={onRetry}>
          <RefreshCw aria-hidden="true" className="size-6" />
          Try again
        </EmpButton>
      )}
      {onSignOut && <EmpButton block variant="quiet" onClick={onSignOut}>Sign out</EmpButton>}
    </>}>
      <p className="emp-lead">Your pay stubs still come the usual way.</p>
      <p className="text-neutral-600">{askManager(brand, 'Questions about your pay? Ask your manager')}</p>
    </FullScreenState>
  );
}

export function UnlinkedAccountScreen({ onRetry, onSignOut, staffConsoleUrl }: { onRetry?: () => void; onSignOut?: () => void; staffConsoleUrl?: string | null }): ReactElement {
  const brand = useBrand();
  return (
    <FullScreenState icon={UserX} title="This login isn't connected here" actions={<>
      {staffConsoleUrl && <a href={staffConsoleUrl} className="emp-btn emp-btn-primary emp-btn-block">Open staff console</a>}
      {onSignOut && <EmpButton block onClick={onSignOut}>Sign out</EmpButton>}
      {onRetry && (
        <EmpButton block variant="quiet" onClick={onRetry}>
          <RefreshCw aria-hidden="true" className="size-6" />
          Try again
        </EmpButton>
      )}
    </>}>
      <p className="emp-lead">
        {brand.isFallback
          ? "This login isn't connected to a worker account."
          : `This login isn't connected to a worker at ${brand.name}.`}
      </p>
      <p className="text-neutral-600">
        Ask your manager for an invite to connect your account, or sign out to use a different login.
      </p>
    </FullScreenState>
  );
}

export function AccessEndedScreen({ onSignOut }: { onSignOut: () => void }): ReactElement {
  const brand = useBrand();
  return (
    <FullScreenState icon={Lock} title="Your access has ended" actions={
      <EmpButton block variant="secondary" onClick={onSignOut}>Sign out</EmpButton>
    }>
      <p className="emp-lead">You can't see pay stubs here anymore.</p>
      <p className="text-neutral-600">
        {brand.isFallback ? 'Need a copy of an old pay stub or tax form? Ask your employer.' : `Need a copy of an old pay stub or tax form? Ask ${brand.name}.`}
      </p>
    </FullScreenState>
  );
}

/** What the two-step screens already did on their own, kept by the parent so a remount can't repeat it. */
export interface TwoStepAuto {
  /** The verify prompt opened by itself once. */
  verify: boolean;
  /** A just-finished setup was picked up and tried again once. */
  setup: boolean;
}

/**
 * The API wants two-step sign-in before it shows pay (MfaEnforceable, every
 * login once REQUIRE_MFA is on). Never "access ended".
 * - setup (mfa_enrollment_required): the login has no second step yet; set it
 *   up on Sign-in & security. Back here with it set up, it tries again by
 *   itself (with a fresh token), which lands on verify.
 * - verify (mfa_required): it has one, but this sign-in didn't use it. Clerk's
 *   "verify it's you" prompt opens by itself, then it tries again.
 */
export function TwoStepScreen({ kind, onRetry, onSignOut, auto }: {
  kind: 'setup' | 'verify';
  onRetry: () => void;
  onSignOut: () => void;
  auto?: TwoStepAuto;
}): ReactElement {
  if (kind === 'setup') return <SetUpTwoStepScreen onRetry={onRetry} onSignOut={onSignOut} auto={auto} />;
  return <VerifyTwoStepScreen onVerified={onRetry} onSignOut={onSignOut} auto={auto} />;
}

function TroubleLink({ onSignOut, disabled = false }: { onSignOut: () => void; disabled?: boolean }): ReactElement {
  return (
    <EmpButton block variant="quiet" onClick={onSignOut} disabled={disabled}>Having trouble? Sign out and start over</EmpButton>
  );
}

function SetUpTwoStepScreen({ onRetry, onSignOut, auto }: { onRetry: () => void; onSignOut: () => void; auto?: TwoStepAuto }): ReactElement {
  const brand = useBrand();
  const { secondStepSetUp, getToken } = useEmployeeAuth();

  // A fresh token carries the new setup; the cached one may not, and Clerk can
  // take a moment to put a just-added phone in the token, so try a few times.
  const retryFresh = useCallback((): void => {
    const settled = (token: string | null): boolean => !tokenShowsSecondFactorNotEnrolled(token);
    void waitForSecondFactorToken(() => getToken({ fresh: true }).catch(() => null), undefined, settled)
      .catch(() => false)
      .then(() => onRetry());
  }, [getToken, onRetry]);

  useEffect(() => {
    if (!secondStepSetUp || !auto || auto.setup) return;
    auto.setup = true;
    retryFresh();
  }, [secondStepSetUp, auto, retryFresh]);

  return (
    <FullScreenState icon={ShieldCheck} title="Set up two-step sign-in to keep your pay secure" actions={<>
      <EmpButtonLink block to={SECURITY_PATH}>Set up now</EmpButtonLink>
      <EmpButton block variant="secondary" onClick={retryFresh}>I've set it up</EmpButton>
      <TroubleLink onSignOut={onSignOut} />
    </>}>
      <p className="emp-lead">Choose text codes on your mobile phone or an authenticator app (like Apple Passwords, Google Authenticator, or 1Password).</p>
      <p className="text-neutral-700">Tap Set up now, open Two-step verification, and choose SMS code or Authenticator application.</p>
      <p className="text-neutral-700">Copy or print your backup codes, and keep them somewhere safe.</p>
      <p className="text-neutral-700">When you're done, tap Done and enter a code to finish signing in.</p>
      <p className="text-neutral-600">{askManager(brand, 'Lost your phone? Use a backup code, or ask your manager')}</p>
    </FullScreenState>
  );
}

function VerifyTwoStepScreen({ onVerified, onSignOut, auto }: { onVerified: () => void; onSignOut: () => void; auto?: TwoStepAuto }): ReactElement {
  const brand = useBrand();
  const { stepUp, getToken } = useEmployeeAuth();
  const [verifying, setVerifying] = useState(false);
  // 'unfinished': the API still refused after the prompt; 'other': anything
  // else, most often the connection.
  const [failure, setFailure] = useState<'unfinished' | 'other' | null>(null);

  const verifyNow = useCallback(async (): Promise<void> => {
    setVerifying(true);
    setFailure(null);
    let asked = false;
    try {
      // The first attempt only asks for the prompt: this sign-in is known to
      // lack the second step. After it, a fresh token must show it before the
      // API is asked again; stepUp retries a few times while Clerk catches up.
      await stepUp(async () => {
        if (!asked) {
          asked = true;
          throw new StepUpRequiredError(SECOND_FACTOR_REVERIFICATION_HINT);
        }
        if (tokenShowsUnfinishedSecondFactor(await getToken({ fresh: true }))) {
          throw new StepUpRequiredError(SECOND_FACTOR_REVERIFICATION_HINT);
        }
      });
    } catch (error) {
      setVerifying(false);
      if (!(error instanceof StepUpCancelledError)) {
        setFailure(error instanceof EmployeeApiError && error.status === 403 ? 'unfinished' : 'other');
      }
      return;
    }
    onVerified();
  }, [stepUp, getToken, onVerified]);

  useEffect(() => {
    if (!auto || auto.verify) return;
    auto.verify = true;
    void verifyNow();
  }, [auto, verifyNow]);

  return (
    <FullScreenState icon={ShieldCheck} title="One more step to keep your pay secure" actions={<>
      <EmpButton block onClick={() => { void verifyNow(); }} disabled={verifying} aria-busy={verifying}>
        {verifying ? 'Verifying…' : 'Verify now'}
      </EmpButton>
      <TroubleLink onSignOut={onSignOut} disabled={verifying} />
    </>}>
      <p className="emp-lead" role="status">
        {failure === 'unfinished'
          ? 'That didn’t finish signing in. Tap Verify now to try again, or sign out and start over below.'
          : failure === 'other'
            ? 'That didn’t finish signing in. Check your internet connection, then tap Verify now.'
            : 'Tap Verify now to finish signing in.'}
      </p>
      <p className="text-neutral-600">{askManager(brand, 'Lost your phone? Use a backup code, or ask your manager')}</p>
    </FullScreenState>
  );
}

/** While sign-in and branding load. */
export function BootScreen(): ReactElement {
  return (
    <main className="emp-boot" aria-busy="true">
      <LoaderCircle aria-hidden="true" className="size-8 animate-spin text-neutral-400 motion-reduce:animate-none" />
      <span className="sr-only" role="status">Loading</span>
    </main>
  );
}
