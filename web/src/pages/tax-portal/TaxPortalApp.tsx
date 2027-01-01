import { useCallback, useEffect, useMemo, useState, type ReactElement, type ReactNode } from 'react';
import { Navigate, Route, Routes, useLocation } from 'react-router';
import { ClerkProvider, useAuth as useClerkAuth } from '@clerk/react';
import { ui as clerkUi } from '@clerk/ui';
import { lazyPage } from '@/components/routing/PageLoader';
import { TaxPortalSessionProvider, type TaxPortalAuth } from '@/components/tax-portal/TaxPortalSession';
import { reverificationCopy } from '@/lib/clerkReverificationCopy';
import { PORTAL_RETURNS_PATH } from '@/lib/tax-portal';
import { captureInviteToken } from '@/lib/tax-portal-invite';
import type { TaxPortalHost } from '@/lib/tax-portal-host';
import { taxPortalApi, type TaxPortalBranding } from '@/services/tax-portal';
import { TaxPortalFrame, TaxPortalShell, TaxPortalUnavailable } from './TaxPortalShell';

// The branded Tax Client Portal (#990), served on <label>.portal.<base
// domain>. App.tsx mounts it in place of the staff workspace on a portal host.
// It never mounts Payroll's AuthProvider, CompanyProvider or analytics: a
// portal sign-in is refused on every Payroll route, so it talks to
// /tax_portal only.

const TaxPortalReturns = lazyPage(() => import('./TaxPortalReturns').then((module) => ({ default: module.TaxPortalReturns })));
const TaxPortalReturnDetail = lazyPage(() => import('./TaxPortalReturnDetail').then((module) => ({ default: module.TaxPortalReturnDetail })));
const TaxPortalConsents = lazyPage(() => import('./TaxPortalConsents').then((module) => ({ default: module.TaxPortalConsents })));
const TaxPortalConsentSign = lazyPage(() => import('./TaxPortalConsentSign').then((module) => ({ default: module.TaxPortalConsentSign })));
const TaxPortalConsentDetail = lazyPage(() => import('./TaxPortalConsentDetail').then((module) => ({ default: module.TaxPortalConsentDetail })));
const TaxPortalSettings = lazyPage(() => import('./TaxPortalSettings').then((module) => ({ default: module.TaxPortalSettings })));
const TaxPortalInvite = lazyPage(() => import('./TaxPortalInvite').then((module) => ({ default: module.TaxPortalInvite })));

const clerkPubKey = import.meta.env.VITE_CLERK_PUBLISHABLE_KEY;

function PortalRoutes(): ReactElement {
  const { search } = useLocation();
  return (
    <Routes>
      <Route path="/invite" element={<TaxPortalInvite />} />
      <Route element={<TaxPortalShell />}>
        <Route path="/returns" element={<TaxPortalReturns />} />
        <Route path="/returns/:returnId" element={<TaxPortalReturnDetail />} />
        <Route path="/consents" element={<TaxPortalConsents />} />
        <Route path="/consents/sign/:formId" element={<TaxPortalConsentSign />} />
        <Route path="/consents/:consentId" element={<TaxPortalConsentDetail />} />
        <Route path="/settings" element={<TaxPortalSettings />} />
      </Route>
      <Route path="*" element={<Navigate to={`${PORTAL_RETURNS_PATH}${search}`} replace />} />
    </Routes>
  );
}

function ClerkPortalAuth({ children }: { children: (auth: TaxPortalAuth) => ReactNode }): ReactElement {
  const { isLoaded, isSignedIn, getToken, signOut } = useClerkAuth();
  const token = useCallback((options?: { skipCache?: boolean }) => getToken(options), [getToken]);
  const end = useCallback(async (redirectUrl?: string) => { await signOut({ redirectUrl: redirectUrl ?? PORTAL_RETURNS_PATH }); }, [signOut]);
  const auth = useMemo<TaxPortalAuth>(() => ({ loaded: isLoaded, signedIn: isSignedIn === true, getToken: token, signOut: end }), [isLoaded, isSignedIn, token, end]);
  return <>{children(auth)}</>;
}

// A local build without a Clerk key (mocked browser tests): every request goes
// without a token and the server decides.
const developmentAuth: TaxPortalAuth = {
  loaded: true,
  signedIn: true,
  getToken: async () => null,
  signOut: async (redirectUrl?: string) => { window.location.assign(redirectUrl ?? PORTAL_RETURNS_PATH); },
};

type BrandingState = { state: 'loading' } | { state: 'ready'; branding: TaxPortalBranding | null } | { state: 'failed' };

export default function TaxPortalApp({ host }: { host: TaxPortalHost }): ReactElement {
  // Before anything can change the URL, take an invitation token out of it.
  useState(captureInviteToken);
  const [branding, setBranding] = useState<BrandingState>({ state: 'loading' });
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setBranding({ state: 'loading' });
    taxPortalApi.branding(host.host, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setBranding({ state: 'ready', branding: value }); })
      .catch(() => { if (!controller.signal.aborted) setBranding({ state: 'failed' }); });
    return () => controller.abort();
  }, [host.host, attempt]);

  const firmName = branding.state === 'ready' ? branding.branding?.name ?? null : null;
  useEffect(() => {
    document.title = firmName ? `${firmName} · Tax portal` : 'Tax portal';
  }, [firmName]);

  if (branding.state === 'loading') return <TaxPortalFrame firmName={null} busy />;
  if (branding.state === 'failed') {
    return <TaxPortalUnavailable firmName={null} reason="The portal couldn’t be reached. Check your internet connection and try again." onRetry={() => setAttempt((value) => value + 1)} />;
  }
  if (!branding.branding) {
    return <TaxPortalUnavailable firmName={null} reason="This tax portal isn’t open. If you were sent this link, contact your tax preparer for the right one." />;
  }

  const firm = branding.branding;
  const session = (auth: TaxPortalAuth) => (
    <TaxPortalSessionProvider host={host} branding={firm} auth={auth}>
      <PortalRoutes />
    </TaxPortalSessionProvider>
  );
  if (!clerkPubKey) {
    return import.meta.env.DEV ? session(developmentAuth) : <TaxPortalUnavailable firmName={firm.name} reason="Sign-in isn’t set up for this portal yet. Contact your tax preparer." />;
  }
  return (
    <ClerkProvider
      publishableKey={clerkPubKey}
      ui={clerkUi}
      localization={{ reverification: reverificationCopy }}
      // A phone added under Profile would become a text-code sign-in (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
      appearance={{ elements: { profileSection__phoneNumbers: { display: 'none' }, formFieldInput: { fontSize: 'max(16px, 1rem)' } } }}
    >
      <ClerkPortalAuth>{session}</ClerkPortalAuth>
    </ClerkProvider>
  );
}
