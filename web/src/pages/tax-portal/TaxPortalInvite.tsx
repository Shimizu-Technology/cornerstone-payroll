import { useCallback, useState, type ReactElement } from 'react';
import { Link, useNavigate } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { TaxPortalSignIn, TaxPortalTwoStep } from '@/components/tax-portal/TaxPortalSignIn';
import { useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { PORTAL_INVITE_PATH, PORTAL_RETURNS_PATH, portalPath } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import { taxPortalApi } from '@/services/tax-portal';
import { captureInviteToken, forgetInviteToken, storedInviteToken } from '@/lib/tax-portal-invite';
import { supportToken } from '@/support/grant';
import { TaxPortalFrame } from './TaxPortalShell';

// Accepting a single-use portal invitation (#990). TaxPortalApp moves the
// token from the link into tab storage before anything else runs.

type Step =
  | { kind: 'ready' } | { kind: 'redeeming' } | { kind: 'mfa'; enrollment: boolean }
  | { kind: 'problem'; message: string; signOut?: boolean; openPortal?: boolean; deadLink?: boolean };

function problemFor(error: unknown): Step {
  if (!(error instanceof ApiError)) return { kind: 'problem', message: 'The invitation couldn’t be accepted. Check your internet connection and try again.' };
  const code = error.data && typeof error.data === 'object' ? (error.data as { code?: unknown }).code : undefined;
  switch (code) {
    case 'mfa_required': return { kind: 'mfa', enrollment: false };
    case 'mfa_enrollment_required': return { kind: 'mfa', enrollment: true };
    case 'invite_email_mismatch':
      return { kind: 'problem', message: 'This invitation went to a different email address. Sign out, then sign in with the email the invitation was sent to.', signOut: true };
    case 'portal_link_already_active':
      return { kind: 'problem', message: 'You already have access to this profile.', openPortal: true };
    case 'authorization_basis_required':
    case 'authorization_consent_required':
      return { kind: 'problem', message: 'This invitation can’t be accepted yet. Your tax preparer still needs to record why you’re allowed access. Contact them.' };
    case 'portal_invite_replaced':
      return { kind: 'problem', message: 'This link was replaced by a newer invitation. Check your email for the latest invitation from your tax preparer and open the link in it.', deadLink: true };
    case 'account_already_bound':
    case 'email_already_in_use':
      return { kind: 'problem', message: 'That email address already belongs to another sign-in. Sign out and sign in with that one, or contact your tax preparer.', signOut: true };
  }
  if (error.status === 404) return { kind: 'problem', message: 'This invitation has expired, was already used, or was cancelled. Ask your tax preparer for a new one.', deadLink: true };
  return { kind: 'problem', message: error.message || 'The invitation couldn’t be accepted. Try again.' };
}

export function TaxPortalInvite(): ReactElement {
  const { branding, auth } = useTaxPortalSession();
  const navigate = useNavigate();
  const [token] = useState(() => { captureInviteToken(); return storedInviteToken(); });
  const [step, setStep] = useState<Step>({ kind: 'ready' });
  const firmName = branding?.name ?? null;

  const accept = useCallback(async () => {
    if (!token) return;
    setStep({ kind: 'redeeming' });
    try {
      const result = await taxPortalApi.redeemInvite(token);
      forgetInviteToken();
      const linkId = (result.link as { id?: unknown } | undefined)?.id;
      navigate(portalPath(PORTAL_RETURNS_PATH, typeof linkId === 'number' ? linkId : null), { replace: true });
    } catch (error) {
      const next = problemFor(error);
      // A used-up invitation, or one for a profile already open, is no longer needed in this tab.
      if (next.kind === 'problem' && (next.openPortal || (!next.signOut && error instanceof ApiError && error.status === 404))) forgetInviteToken();
      setStep(next);
    }
  }, [token, navigate]);

  let body: ReactElement;
  if (supportToken) {
    body = <Alert tone="warning">Support views can’t accept a client’s invitation.</Alert>;
  } else if (!token) {
    body = <Alert tone="warning">This invitation link is incomplete. Open the link from your invitation email again, or ask your tax preparer to send a new one.</Alert>;
  } else if (!auth.loaded) {
    return <TaxPortalFrame firmName={firmName} busy />;
  } else if (!auth.signedIn) {
    body = <TaxPortalSignIn firmName={firmName} invited />;
  } else if (step.kind === 'mfa') {
    body = <TaxPortalTwoStep enrollment={step.enrollment} onVerified={accept} />;
  } else {
    body = (
      <div className="mx-auto max-w-xl space-y-4">
        <h1 className="font-display text-2xl font-extrabold text-neutral-950">Accept your invitation</h1>
        <p className="text-base leading-7 text-neutral-700">
          {firmName ?? 'Your tax preparer'} invited you to see your taxes online. Accepting adds this tax profile to your sign-in.
        </p>
        {step.kind === 'problem' && <Alert tone={step.openPortal ? 'info' : 'error'}>{step.message}</Alert>}
        <div className="flex flex-col gap-2 sm:flex-row">
          {step.kind === 'problem' && step.openPortal ? (
            <Link to={PORTAL_RETURNS_PATH} className="inline-flex min-h-11 items-center justify-center rounded-full bg-primary-700 px-4 text-sm font-semibold text-white hover:bg-primary-800">Open your taxes</Link>
          ) : step.kind === 'problem' && step.deadLink ? null : (
            <Button type="button" size="lg" loading={step.kind === 'redeeming'} loadingLabel="Accepting…" onClick={() => { void accept(); }}>Accept invitation</Button>
          )}
          {step.kind === 'problem' && step.signOut && <Button type="button" variant="outline" size="lg" onClick={() => { void auth.signOut(PORTAL_INVITE_PATH); }}>Sign out</Button>}
        </div>
      </div>
    );
  }

  return <TaxPortalFrame firmName={firmName}>{body}</TaxPortalFrame>;
}
