import { Show, SignIn, SignUp, useClerk, useUser } from '@clerk/react';
import { useCallback, useEffect, useRef, useState, type ComponentProps, type ReactElement } from 'react';
import { Link, Navigate, useLocation, useParams } from 'react-router';
import { ShieldCheck, Clock3, Landmark } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { isMfaRequiredCode } from '@/services/api';
import { useVerifySecondFactor } from '@/lib/useVerifySecondFactor';
import {
  clearStoredAuthReturnPath,
  readStoredAuthReturnPath,
  rememberAuthReturnPath,
  sanitizeAuthReturnPath,
} from '@/lib/auth-return-url';
import { Button } from '@/components/ui/button';
import { Card, CardHeader, CardTitle, CardDescription } from '@/components/ui/card';
import { AccountAccessNotice } from '@/components/auth/AccountAccessNotice';

const clerkPubKey = import.meta.env.VITE_CLERK_PUBLISHABLE_KEY;

const touchTarget = { minHeight: '44px' };
const squareTouchTarget = { ...touchTarget, minWidth: '44px' };
const actionLink = {
  ...touchTarget, display: 'inline-flex', alignItems: 'center',
  color: 'var(--color-primary-700)', '&:hover': { color: 'var(--color-primary-800)' },
};
const clerkAppearance: ComponentProps<typeof SignIn>['appearance'] = {
  elements: {
    rootBox: 'mx-auto w-full max-w-full',
    cardBox: 'w-full max-w-full',
    card: {
      boxShadow: 'none', borderColor: 'var(--color-neutral-200)', borderRadius: '1rem',
      // Leave enough room for all six 44px verification-code slots on narrow phones.
      paddingInline: 'clamp(1px, calc((100vw - 320px) / 3), 2.5rem)',
    },
    headerTitle: 'text-neutral-900',
    headerSubtitle: 'text-neutral-500',
    // Clerk's unlayered styles can take precedence over Tailwind utilities.
    socialButtonsBlockButton: {
      ...touchTarget, borderRadius: '0.75rem', borderColor: 'var(--color-neutral-200)',
      transitionProperty: 'background-color, border-color',
      '&:hover': { backgroundColor: 'var(--color-neutral-50)' },
    },
    socialButtonsIconButton: touchTarget,
    alternativeMethodsBlockButton: touchTarget,
    formButtonPrimary: {
      ...touchTarget, borderRadius: '0.75rem', backgroundColor: 'var(--color-primary-600)', color: '#fff',
      boxShadow: '0 1px 2px rgb(0 0 0 / 0.05)', transitionProperty: 'background-color',
      '&:hover': { backgroundColor: 'var(--color-primary-700)' },
    },
    formButtonReset: touchTarget,
    formFieldInput: {
      ...touchTarget, borderRadius: '0.75rem', fontSize: '16px', borderColor: 'var(--color-neutral-300)',
      '&:focus': { borderColor: 'var(--color-primary-500)', boxShadow: '0 0 0 2px var(--color-primary-200)' },
    },
    formFieldInput__password: { paddingInlineEnd: '48px' },
    otpCodeFieldInputs: { gap: 'clamp(0px, calc((100% - 264px) / 5), 0.5rem)' },
    otpCodeFieldInput: { ...squareTouchTarget, fontSize: '16px' },
    formFieldInputShowPasswordButton: squareTouchTarget,
    identityPreviewEditButton: squareTouchTarget,
    headerBackLink: { ...actionLink, ...squareTouchTarget },
    backLink: { ...actionLink, ...squareTouchTarget },
    formFieldAction: actionLink,
    formResendCodeLink: actionLink,
    footerActionLink: actionLink,
    footerPagesLink: actionLink,
  },
};

const highlights = [
  {
    title: 'Guam-first payroll compliance',
    description: 'Built for W-2GU, Federal Form 941, and Guam filing workflows.',
    icon: <Landmark className="h-5 w-5" />,
  },
  {
    title: 'Secure operational controls',
    description: 'Role-based access and audit visibility for every workflow.',
    icon: <ShieldCheck className="h-5 w-5" />,
  },
  {
    title: 'Faster payroll execution',
    description: 'Run periods, print checks, and generate reports from one workspace.',
    icon: <Clock3 className="h-5 w-5" />,
  },
];

/** Whether the address carries a Clerk invitation ticket. */
function hasInvitationTicket(search: string): boolean {
  return Boolean(new URLSearchParams(search).get('__clerk_ticket')?.trim());
}

/**
 * Signs out from the sign-in page. On an invitation link it comes back to the
 * same link, so the ticket isn't lost; a failure there is reported here,
 * since AuthContext reports only the plain sign-out's.
 */
// Shared by every sign-out control on the page, so a double click, or two
// buttons on one screen, can't start a second sign-out while one runs.
let signOutInFlight = false;

function useSignOutHere(): { signOutHere: () => void; signingOut: boolean; signOutFailed: boolean; clearSignOutFailed: () => void } {
  const { signOut } = useAuth();
  const { pathname, search } = useLocation();
  const [signingOut, setSigningOut] = useState(false);
  const [signOutFailed, setSignOutFailed] = useState(false);
  const signOutHere = useCallback(() => {
    if (signOutInFlight) return;
    signOutInFlight = true;
    setSignOutFailed(false);
    const ticket = hasInvitationTicket(search);
    if (ticket) setSigningOut(true);
    void (async () => {
      try {
        await (ticket ? signOut({ redirectUrl: `${pathname}${search}` }) : signOut());
      } catch {
        if (ticket) setSignOutFailed(true);
      } finally {
        signOutInFlight = false;
        setSigningOut(false);
      }
    })();
  }, [pathname, search, signOut]);
  const clearSignOutFailed = useCallback(() => setSignOutFailed(false), []);
  return { signOutHere, signingOut, signOutFailed, clearSignOutFailed };
}

/**
 * The recovery screen for an MFA denial, by its code: mfa_enrollment_required
 * means this login has no second step yet, so it shows how to add one, then
 * goes straight on to verify; mfa_required means one is set up but this
 * sign-in hasn't used it, so Clerk's "verify it's you" prompt opens on its own.
 */
function MfaPrompt() {
  const { authProblem } = useAuth();
  return authProblem?.code === 'mfa_enrollment_required' ? <MfaEnrollmentPrompt /> : <MfaVerifyStep />;
}

type VerifyNotice = 'unverified' | 'not_enrolled' | 'failed' | null;

const verifyNoticeText: Record<Exclude<VerifyNotice, null>, string> = {
  unverified: 'That didn’t finish signing in. Tap Verify now to try again, or sign out and start over below.',
  not_enrolled: 'Your phone is still being set up. Wait a moment, then tap Verify now.',
  failed: 'Something went wrong. Check your internet connection, then tap Verify now.',
};

/**
 * "One more step": opens Clerk's verify prompt by itself once per screen view,
 * then /auth/me again with a fresh token. If the prompt is closed, it shows a
 * single Verify now button to reopen it.
 */
function MfaVerifyStep({ requireEnrollment = false }: { requireEnrollment?: boolean }) {
  const { authProblem, refreshUser } = useAuth();
  const { signOutHere, signOutFailed } = useSignOutHere();
  const onVerified = useCallback(() => refreshUser({ skipTokenCache: true }), [refreshUser]);
  const verify = useVerifySecondFactor(onVerified, { requireEnrollment });
  const [verifying, setVerifying] = useState(false);
  const [notice, setNotice] = useState<VerifyNotice>(null);
  const started = useRef(false);

  const verifyNow = useCallback(async () => {
    started.current = true;
    setVerifying(true);
    setNotice(null);
    try {
      const outcome = await verify();
      // verified: Login opens payroll and unmounts this, so a notice only
      // shows if the API still refused. cancelled: just the button.
      if (outcome === 'verified' || outcome === 'unverified') setNotice('unverified');
      if (outcome === 'not_enrolled') setNotice(outcome);
    } catch {
      setNotice('failed');
    } finally {
      setVerifying(false);
    }
  }, [verify]);

  useEffect(() => {
    if (!started.current) void verifyNow();
  }, [verifyNow]);

  return (
    <div className="mb-6 space-y-4 rounded-2xl border border-neutral-200 bg-neutral-50/60 p-4 sm:p-5">
      <h2 className="text-xl font-semibold text-neutral-900">One more step to keep payroll secure.</h2>
      <p role="status" className="text-base leading-7 text-neutral-800">
        {notice ? verifyNoticeText[notice] : requireEnrollment ? 'Last step: enter the second code we text you.' : 'Tap Verify now to finish signing in.'}
      </p>

      {(authProblem?.signOutFailed || signOutFailed) && (
        <p role="alert" className="rounded-xl border border-danger-200 bg-danger-50 px-3.5 py-2.5 text-base text-danger-900">
          Could not sign out. Try again.
        </p>
      )}

      <Button
        type="button"
        variant="primary"
        size="lg"
        className="min-h-12 w-full sm:w-auto"
        loading={verifying}
        onClick={() => { void verifyNow(); }}
      >
        Verify now
      </Button>

      <TroubleLinks onSignOut={signOutHere} disabled={verifying} />
    </div>
  );
}

function TroubleLinks({ onSignOut, disabled = false }: { onSignOut: () => void; disabled?: boolean }) {
  return (
    <div className="space-y-1 text-sm leading-6 text-neutral-700">
      <button
        type="button"
        disabled={disabled}
        onClick={onSignOut}
        className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-800 disabled:opacity-50"
      >
        Having trouble? Sign out and start over
      </button>
      <p>Lost your phone? Use a backup code, or ask your Cornerstone administrator.</p>
    </div>
  );
}

const clerkModalShown = () => Boolean(document.querySelector('.cl-modalBackdrop'));

/** Whether one of Clerk's modals (account settings, or its verify prompt) is on screen. */
function useClerkModalOpen(): boolean {
  const [open, setOpen] = useState(clerkModalShown);
  useEffect(() => {
    const check = () => setOpen(clerkModalShown());
    check();
    const observer = new MutationObserver(check);
    observer.observe(document.body, { childList: true, subtree: true });
    return () => observer.disconnect();
  }, []);
  return open;
}

function MfaEnrollmentPrompt() {
  const clerk = useClerk();
  const { user } = useUser();
  const { authProblem } = useAuth();
  const { signOutHere, signOutFailed } = useSignOutHere();
  const modalOpen = useClerkModalOpen();
  const [setUp, setSetUp] = useState(false);

  // Once the phone is added and account settings close (closing them early
  // would hide the backup codes), move on to the last step for good: the
  // verify prompt is a Clerk modal too, and must not bring these steps back.
  useEffect(() => {
    if (user?.twoFactorEnabled && !modalOpen) setSetUp(true);
  }, [user?.twoFactorEnabled, modalOpen]);
  if (setUp) return <MfaVerifyStep requireEnrollment />;

  return (
    <div className="mb-6 space-y-4 rounded-2xl border border-neutral-200 bg-neutral-50/60 p-4 sm:p-5">
      <div className="space-y-1.5">
        <h2 className="text-xl font-semibold text-neutral-900">Add your phone to keep payroll secure.</h2>
        <p className="text-base leading-7 text-neutral-800">This first time, we&rsquo;ll text you two codes. After that, it&rsquo;s one code each time you sign in.</p>
      </div>

      <ol className="list-decimal space-y-2 pl-5 text-base leading-7 text-neutral-800">
        <li>Tap Set up now and add your mobile number. Enter the first code we text you to confirm it’s yours.</li>
        <li>Copy or print your backup codes, and keep them somewhere safe.</li>
        <li>Tap Finish and close the window. Enter the second code we text you to finish signing in.</li>
      </ol>

      {(authProblem?.signOutFailed || signOutFailed) && (
        <p role="alert" className="rounded-xl border border-danger-200 bg-danger-50 px-3.5 py-2.5 text-base text-danger-900">
          Could not sign out. Try again.
        </p>
      )}

      <Button
        type="button"
        variant="primary"
        size="lg"
        className="min-h-12 w-full sm:w-auto"
        onClick={() => clerk.openUserProfile({ __experimental_startPath: '/security' })}
      >
        Set up now
      </Button>

      <TroubleLinks onSignOut={signOutHere} />
    </div>
  );
}

/**
 * The invitation was sent to a different Payroll login than the one signed in.
 * One click signs out and comes straight back to this invitation.
 */
function SwitchAccountForInvitation({ returnTo }: { returnTo: string }): ReactElement {
  const { user } = useUser();
  const { signOut } = useAuth();
  const [signingOut, setSigningOut] = useState(false);
  const [signOutFailed, setSignOutFailed] = useState(false);
  const email = user?.primaryEmailAddress?.emailAddress;

  async function switchAccount(): Promise<void> {
    setSigningOut(true);
    setSignOutFailed(false);
    try {
      await signOut({ redirectUrl: returnTo });
    } catch {
      setSignOutFailed(true);
    } finally {
      setSigningOut(false);
    }
  }

  return (
    <div className="space-y-3 rounded-2xl border border-neutral-200 bg-neutral-50 p-4">
      <div role="alert">
        <h2 className="text-xl font-semibold text-neutral-900">This invitation is for a different account.</h2>
        <p className="mt-1 break-words text-sm text-neutral-700">
          {email ? <>You&rsquo;re signed in as {email}. </> : null}
          Switch accounts to accept it. You&rsquo;ll come straight back here.
        </p>
      </div>
      <Button type="button" onClick={() => { void switchAccount(); }} loading={signingOut} className="min-h-11">
        Switch account
      </Button>
      {signOutFailed && <p role="alert" className="text-sm text-danger-900">Could not sign out. Try again.</p>}
    </div>
  );
}

/**
 * A second step is due on an invitation link, and the API names no login
 * until it's done, so the session may be someone else's. Unless Clerk's own
 * invitation metadata shows it's the invited login, offer to use a different
 * account, coming back to this link. It only signs out: the invitee still
 * finishes the second step before anything opens.
 */
function InvitationAccountChoice({ invitedUserId }: { invitedUserId: number | null }): ReactElement | null {
  const { user } = useUser();
  const { signOutHere, signingOut, signOutFailed } = useSignOutHere();
  const email = user?.primaryEmailAddress?.emailAddress;
  if (invitedUserId !== null && user?.publicMetadata?.payroll_user_id === invitedUserId) return null;

  return (
    <div className="space-y-2 rounded-2xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-700">
      <p className="break-words">
        {email ? <>Signed in as {email}. </> : null}
        Not the account this invitation was sent to?
      </p>
      <Button type="button" variant="outline" onClick={signOutHere} loading={signingOut} className="min-h-11">
        Use a different account
      </Button>
      {signOutFailed && <p role="alert" className="text-sm text-danger-900">Could not sign out. Try again.</p>}
    </div>
  );
}

/** The invitee's own session, made or resumed from the invitation: /auth/me is binding it. */
function FinishingInvitation(): ReactElement {
  return (
    <p role="status" className="rounded-2xl border border-neutral-200 bg-neutral-50 p-4 text-base text-neutral-800">
      Finishing your invitation&hellip;
    </p>
  );
}

/** The login an invitation was sent to, from /login/invite/:inviteUserId (null for older links). */
function invitedUserIdFrom(value: string | undefined): number | null {
  const id = value && /^[1-9]\d*$/.test(value) ? Number(value) : NaN;
  return Number.isSafeInteger(id) ? id : null;
}

export function Login() {
  const { user, isAuthenticated, isLoading, authProblem, refreshUser } = useAuth();
  const { signOutHere, signingOut, signOutFailed, clearSignOutFailed } = useSignOutHere();
  const { pathname, search } = useLocation();
  const { inviteUserId } = useParams();
  // A sign-out failure belongs to the notice it came from; a new one starts clean.
  useEffect(() => { clearSignOutFailed(); }, [authProblem, clearSignOutFailed]);
  const params = new URLSearchParams(search);
  const hasTicket = hasInvitationTicket(search);
  const queryReturnTo = hasTicket ? null : sanitizeAuthReturnPath(params.get('return_to'));

  useEffect(() => {
    if (hasTicket) {
      clearStoredAuthReturnPath();
    } else if (queryReturnTo && queryReturnTo !== '/app' && queryReturnTo !== '/') {
      rememberAuthReturnPath(queryReturnTo);
    }
  }, [hasTicket, queryReturnTo]);

  if (isLoading) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-transparent">
        <p className="text-sm text-neutral-500">Loading Cornerstone Payroll...</p>
      </div>
    );
  }

  if (!clerkPubKey) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-transparent px-4">
        <Card className="w-full max-w-xl">
          <CardHeader className="text-center">
            <CardTitle className="text-xl">Cornerstone Payroll</CardTitle>
            <CardDescription>
              Clerk is not configured in <code>web/.env</code>. Add <code>VITE_CLERK_PUBLISHABLE_KEY</code> to enable sign in.
            </CardDescription>
          </CardHeader>
        </Card>
      </div>
    );
  }

  // Invitations always ignore any stale return_to and land on /app.
  const returnTo = hasTicket ? '/app' : (queryReturnTo ?? readStoredAuthReturnPath() ?? '/app');
  // A session on the invitation page is normally the invitee's own: made by
  // the sign-up just finished, or resumed after leaving mid-way. /auth/me has
  // already bound it, so it goes straight in. Only a session for another
  // Payroll login is asked to switch. The API binds by the invitation's own
  // metadata either way; this id only chooses what the page shows.
  const invitedUserId = hasTicket ? invitedUserIdFrom(inviteUserId) : null;
  const invitationForAnotherAccount = isAuthenticated && invitedUserId !== null && user?.id !== invitedUserId;
  if (isAuthenticated && !invitationForAnotherAccount) {
    return <Navigate to={returnTo} replace />;
  }

  // Clerk reads the ticket from the current URL in either embedded form.
  const needsInviteSignUp = hasTicket && params.get('__clerk_status') === 'sign_up';
  const clerkFormProps = {
    routing: 'hash',
    forceRedirectUrl: returnTo,
    fallbackRedirectUrl: returnTo,
    appearance: clerkAppearance,
  } as const;
  const mfaRequired = authProblem?.status === 403 && isMfaRequiredCode(authProblem.code);
  const accessNotice = mfaRequired ? (
    <MfaPrompt />
  ) : authProblem && (
    <AccountAccessNotice
      className="mb-6"
      problem={authProblem}
      onRetry={authProblem.status !== 401 || authProblem.signOutFailed ? () => { clearSignOutFailed(); void refreshUser().catch(() => undefined); } : undefined}
      onSignOut={authProblem.status === 401 ? undefined : signOutHere}
      signingOut={signingOut}
    />
  );
  // The notice's own sign-out button stays put, so clicking it again retries.
  const accessNoticeSignOutFailed = !mfaRequired && authProblem && authProblem.status !== 401 && signOutFailed && (
    <p role="alert" className="mb-6 text-sm text-danger-900">Could not sign out. Try again.</p>
  );

  return (
    <div className="min-h-screen bg-transparent px-3 py-4 sm:px-4 sm:py-10 lg:px-8">
      <div className="mx-auto grid w-full max-w-6xl gap-5 lg:grid-cols-2 lg:gap-8">
        <section className="relative order-2 overflow-hidden rounded-3xl border border-neutral-200/80 bg-gradient-to-br from-primary-950 via-primary-900 to-primary-700 p-5 text-white shadow-xl shadow-primary-900/20 sm:p-8 lg:order-1 lg:p-10">
          <div className="absolute right-0 top-0 h-56 w-56 translate-x-1/3 -translate-y-1/3 rounded-full bg-white/10 blur-2xl" />
          <div className="absolute bottom-0 left-0 h-52 w-52 -translate-x-1/4 translate-y-1/3 rounded-full bg-success-500/20 blur-2xl" />

          <div className="relative">
            <div className="mb-8 inline-flex items-center gap-3 rounded-2xl border border-white/20 bg-white/10 px-4 py-2 backdrop-blur-sm">
              <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-white/20 font-bold">CP</div>
              <span className="text-sm font-semibold tracking-tight">Cornerstone Payroll</span>
            </div>

            <h1 className="max-w-md text-3xl font-semibold leading-tight tracking-tight lg:text-4xl">
              Payroll operations built for Guam teams.
            </h1>
            <p className="mt-4 max-w-lg text-sm leading-relaxed text-primary-100 lg:text-base">
              Cornerstone staff and client managers can use this workspace to review payroll, find reports, and keep
              employee records up to date.
            </p>

            <div className="mt-8 hidden space-y-4 sm:block lg:mt-10">
              {highlights.map((item) => (
                <div
                  key={item.title}
                  className="flex items-start gap-3 rounded-2xl border border-white/15 bg-white/10 p-4 backdrop-blur-sm"
                >
                  <div className="mt-0.5 rounded-lg bg-white/20 p-2 text-white">{item.icon}</div>
                  <div>
                    <p className="text-sm font-semibold">{item.title}</p>
                    <p className="mt-1 text-sm text-primary-100/95">{item.description}</p>
                  </div>
                </div>
              ))}
            </div>
          </div>
        </section>

        <section className="cornerstone-sign-in order-1 min-w-0 overflow-hidden rounded-3xl border border-neutral-200/80 bg-white/90 px-3 py-4 shadow-xl shadow-neutral-200/50 backdrop-blur-sm sm:p-6 lg:order-2 lg:p-8">
          {accessNotice}
          {accessNoticeSignOutFailed}
          <Show
            when="signed-out"
            fallback={hasTicket && (invitationForAnotherAccount
              ? <SwitchAccountForInvitation returnTo={`${pathname}${search}`} />
              : mfaRequired
                ? <InvitationAccountChoice invitedUserId={invitedUserId} />
                : !authProblem && <FinishingInvitation />)}
          >
            {needsInviteSignUp ? <SignUp {...clerkFormProps} signInUrl="/login" /> : <SignIn {...clerkFormProps} />}
            {hasTicket && (
              <p className="mt-3 text-sm text-neutral-700">
                Invitation links work once and expire. If this one doesn&rsquo;t work, ask Cornerstone to resend your invitation.
              </p>
            )}
          </Show>
          <div className="mt-3 flex flex-wrap items-center justify-center text-xs text-neutral-500">
            <Link to="/privacy" className="inline-flex min-h-11 items-center px-2 font-semibold hover:text-primary-700">Privacy Policy</Link>
            <span aria-hidden="true">·</span>
            <Link to="/terms" className="inline-flex min-h-11 items-center px-2 font-semibold hover:text-primary-700">Terms of Service</Link>
          </div>
        </section>
      </div>
    </div>
  );
}
