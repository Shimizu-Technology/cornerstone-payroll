import { useCallback, useEffect, useRef, useState, type ComponentProps, type ReactElement } from 'react';
import { useLocation } from 'react-router';
import { SignIn, SignUp, useClerk, useUser } from '@clerk/react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { useVerifySecondFactor } from '@/lib/useVerifySecondFactor';
import { useTaxPortalSession } from './TaxPortalSession';

// Sign-in and two-step verification for the Tax Client Portal (#990). The
// portal always asks for a second step, whatever Payroll's own setting is.

const clerkPubKey = import.meta.env.VITE_CLERK_PUBLISHABLE_KEY;
const touchTarget = { minHeight: '44px' };

const appearance: ComponentProps<typeof SignIn>['appearance'] = {
  elements: {
    rootBox: 'mx-auto w-full max-w-full',
    cardBox: 'w-full max-w-full',
    card: { boxShadow: 'none', borderColor: 'var(--color-neutral-200)', borderRadius: '1rem', paddingInline: 'clamp(1px, calc((100vw - 320px) / 3), 2.5rem)' },
    formButtonPrimary: { ...touchTarget, borderRadius: '0.75rem', backgroundColor: 'var(--color-primary-700)', color: '#fff' },
    formFieldInput: { ...touchTarget, borderRadius: '0.75rem', fontSize: '16px' },
    socialButtonsBlockButton: touchTarget,
    otpCodeFieldInput: { ...touchTarget, minWidth: '44px', fontSize: '16px' },
    footerActionLink: { ...touchTarget, display: 'inline-flex', alignItems: 'center' },
  },
};

/** Clerk's sign-in, or its sign-up for an invited person who has no sign-in yet. Returns to this same page. */
export function TaxPortalSignIn({ firmName, invited = false }: { firmName: string | null; invited?: boolean }): ReactElement {
  const { pathname, search } = useLocation();
  const [creating, setCreating] = useState(false);
  const returnTo = `${pathname}${search}`;

  if (!clerkPubKey) return <Alert tone="warning">Sign-in isn’t set up for this portal yet. Contact your tax preparer.</Alert>;

  const formProps = { routing: 'hash' as const, forceRedirectUrl: returnTo, fallbackRedirectUrl: returnTo, appearance };
  return (
    <div className="mx-auto max-w-md space-y-4">
      <div className="space-y-2">
        <h1 className="font-display text-2xl font-extrabold text-neutral-950">
          {invited ? 'Accept your invitation' : `Sign in${firmName ? ` to ${firmName}` : ''}`}
        </h1>
        <p className="text-base leading-7 text-neutral-700">
          {invited
            ? 'Sign in, or create your sign-in with the email address the invitation went to. You’ll also add your phone for a second sign-in step.'
            : 'See your returns, send documents and manage who can see your tax information. Each sign-in also asks for a code from your phone.'}
        </p>
      </div>
      {creating ? <SignUp {...formProps} /> : <SignIn {...formProps} />}
      {invited && (
        <Button type="button" variant="ghost" className="w-full" onClick={() => setCreating((value) => !value)}>
          {creating ? 'I already have a sign-in' : 'I need to create a sign-in'}
        </Button>
      )}
    </div>
  );
}

type Notice = 'unverified' | 'not_enrolled' | 'failed' | null;

const NOTICE_TEXT: Record<Exclude<Notice, null>, string> = {
  unverified: 'That didn’t finish signing in. Tap Verify now to try again.',
  not_enrolled: 'Your phone is still being set up. Wait a moment, then tap Verify now.',
  failed: 'Something went wrong. Check your internet connection, then tap Verify now.',
};

function VerifyStep({ requireEnrollment, onDone }: { requireEnrollment: boolean; onDone?: () => Promise<void> }): ReactElement {
  const { reload } = useTaxPortalSession();
  const onVerified = useCallback(() => (onDone ? onDone() : reload({ skipTokenCache: true })), [onDone, reload]);
  const verify = useVerifySecondFactor(onVerified, { requireEnrollment });
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<Notice>(null);
  const started = useRef(false);

  const verifyNow = useCallback(async () => {
    started.current = true;
    setBusy(true);
    setNotice(null);
    try {
      const outcome = await verify();
      if (outcome === 'verified' || outcome === 'unverified') setNotice('unverified');
      if (outcome === 'not_enrolled') setNotice('not_enrolled');
    } catch {
      setNotice('failed');
    } finally {
      setBusy(false);
    }
  }, [verify]);

  useEffect(() => {
    if (!started.current) void verifyNow();
  }, [verifyNow]);

  return (
    <>
      <p role="status" className="text-base leading-7 text-neutral-800">
        {notice ? NOTICE_TEXT[notice] : 'Enter the code we send to your phone to finish signing in.'}
      </p>
      <Button type="button" size="lg" className="w-full sm:w-auto" loading={busy} onClick={() => { void verifyNow(); }}>Verify now</Button>
    </>
  );
}

function EnrollStep({ onDone }: { onDone?: () => Promise<void> }): ReactElement {
  const clerk = useClerk();
  const { user } = useUser();
  const [ready, setReady] = useState(false);
  useEffect(() => {
    if (user?.twoFactorEnabled) setReady(true);
  }, [user?.twoFactorEnabled]);
  if (ready) return <VerifyStep requireEnrollment onDone={onDone} />;
  return (
    <>
      <ol className="list-decimal space-y-2 pl-5 text-base leading-7 text-neutral-800">
        <li>Tap Set up now and add your mobile number. Enter the code we text you to confirm it.</li>
        <li>Save your backup codes somewhere safe.</li>
        <li>Close the window, then enter the next code we text you to finish signing in.</li>
      </ol>
      <Button type="button" size="lg" className="w-full sm:w-auto" onClick={() => clerk.openUserProfile({ __experimental_startPath: '/security' })}>
        Set up now
      </Button>
    </>
  );
}

/**
 * "One more step": the portal refused this sign-in until it finishes a second
 * step. onVerified runs after it (by default the portal loads again).
 */
export function TaxPortalTwoStep({ enrollment, onVerified }: { enrollment: boolean; onVerified?: () => Promise<void> }): ReactElement {
  const { auth } = useTaxPortalSession();
  return (
    <div className="mx-auto max-w-md space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <h1 className="font-display text-2xl font-extrabold text-neutral-950">
        {enrollment ? 'Add your phone to protect your tax information' : 'One more step to protect your tax information'}
      </h1>
      {!clerkPubKey
        ? <Alert tone="warning">Two-step sign-in isn’t set up for this portal yet. Contact your tax preparer.</Alert>
        : enrollment ? <EnrollStep onDone={onVerified} /> : <VerifyStep requireEnrollment={false} onDone={onVerified} />}
      <button
        type="button"
        onClick={() => { void auth.signOut(); }}
        className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-800"
      >
        Having trouble? Sign out and start over
      </button>
    </div>
  );
}
