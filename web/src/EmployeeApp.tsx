// Employee surface entry (VITE_APP_SURFACE=employee). Vite resolves `./App`
// to this file, so none of the staff app is in this bundle.
import { useEffect, useMemo, useRef, useState, type CSSProperties, type ReactElement, type ReactNode } from 'react';
import { BrowserRouter, Navigate, Route, Routes, useLocation } from 'react-router';
import { brandFrom, brandStyle, employerBrand, fetchTenantBranding, type EmployeeBrand, type TenantBrandingResult } from './employee/brand';
import { ClerkAuthProvider } from './employee/ClerkAuth';
import { API_BASE_URL, CLERK_PUBLISHABLE_KEY, TENANT_HOST, TENANT_SLUG } from './employee/config';
import { BrandContext, useBrand, useEmployeeAuth, useEmployeeSession } from './employee/contexts';
import { DevPreviewAuthProvider } from './employee/DevPreviewAuth';
import { HideAmountsProvider } from './employee/HideAmounts';
import { useSignOut } from './employee/hooks';
import { useEmployeeInstallMetadata } from './employee/install';
import { isSigningOut } from './employee/routing';
import { EmployeeSessionProvider } from './employee/SessionProvider';
import { EmployeeShell } from './employee/Shell';
import { SignOutProvider } from './employee/SignOut';
import {
  AccessEndedScreen, BootScreen, ErrorState, LoadingState, NetworkErrorState, OfflineState, RateLimitedState, TemporarilyUnavailableState, TenantConnectionErrorScreen, TenantUnavailableScreen, TwoStepScreen, UnavailableScreen, UnlinkedAccountScreen, type TwoStepAuto,
} from './employee/StateScreens';
import { HelpTab } from './employee/help';
import { ClockScreen } from './employee/clock';
import { WorkLinesScreen } from './employee/work-lines';
import { WorkSummaryScreen } from './employee/work-summary';
import { KioskScreen } from './employee/kiosk';
import { LegalDocumentScreen, TermsUpdateScreen } from './employee/legal';
import { ScheduleScreen } from './employee/schedule';
import { MyInfoTab } from './employee/myinfo';
import { HomeTab, PayTab } from './employee/pay';
import { PaperlessStep } from './employee/paperless';
import { PAPERLESS_PATH } from './employee/paperlessState';
import { EmployerPicker } from './employee/picker';
import { SignInScreen, WelcomeScreen } from './employee/screens';
import { ActivateScreen, FinishSignUpScreen, LinkCheckScreen, SignedInInvite, SignInFirst, SignUpAccountScreen } from './employee/signup';
import { arrivedAt, signInReturn } from './employee/signupState';
import { SECURITY_PATH, SecurityScreen } from './employee/security';
import { TIME_ONLY_PATH, TimeOnlyScreen } from './employee/time-only';
import { NoEmployeeLinkScreen } from './employee/NoEmployeeLinkScreen';
import { TaxesTab } from './employee/taxes';
import { WithholdingScreen } from './employee/withholding';
import { W4FormScreen } from './employee/w4-form';
import type { ViewOnlyGrant } from './employee/ViewOnlyBanner';
import { parseLinks } from './employee/api';
import { PostHogPageView } from './providers/PostHogProvider';
import { supportToken } from './support/grant';
import { useSupportView } from './support/useSupportView';
import './employee/employee.css';

function useTenantBranding() {
  const [branding, setBranding] = useState<TenantBrandingResult>();
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    if (!TENANT_HOST) return;
    const controller = new AbortController();
    void fetchTenantBranding(TENANT_HOST, { baseUrl: API_BASE_URL, signal: controller.signal }).then((result) => {
      if (!controller.signal.aborted) setBranding(result);
    });
    return () => controller.abort();
  }, [attempt]);

  function retry() {
    setBranding(undefined);
    setAttempt(current => current + 1);
  }

  return { branding, retry };
}

function SignedInApp({ viewAs }: { viewAs?: ViewOnlyGrant | null }): ReactElement {
  const { state } = useEmployeeSession();
  const brand = useBrand();
  // On the shared host, the chosen employer's name stands in for client branding.
  const shown = state.status === 'ready'
    ? employerBrand(brand, state.link.companyName, Boolean(state.link.demo || state.info.demo))
    : brand;
  return (
    <BrandContext.Provider value={shown}>
      <SignedInScreens viewAs={viewAs} />
    </BrandContext.Provider>
  );
}

function SignedInScreens({ viewAs }: { viewAs?: ViewOnlyGrant | null }): ReactElement {
  const { state, retry, chooseLink } = useEmployeeSession();
  const location = useLocation();
  const signOutAsync = useSignOut();
  const signOut = (): void => { void signOutAsync(); };
  const twoStepAuto = useRef<TwoStepAuto>({ verify: false, setup: false });

  if (viewAs && state.status === 'problem') return (
    <EmployeeShell viewAs={viewAs} showNav={false}>
      {state.problem === 'ended' || state.problem === 'unavailable' || state.problem === 'unlinked'
        ? <p role="status" className="p-4">This support view is unavailable or has ended.</p>
        : state.problem === 'employee_app_unavailable'
          ? <TemporarilyUnavailableState onRetry={retry} onSignOut={signOut} />
          : <ErrorState onRetry={retry} onSignOut={signOut} />}
    </EmployeeShell>
  );
  // No link here: time-only contributors go to time entry, and staff see the way to their console.
  if (state.status === 'problem' && state.problem === 'unavailable') return <NoEmployeeLinkScreen onRetry={retry} onSignOut={signOut} />;
  if (state.status === 'problem' && state.problem === 'unlinked') {
    return (
      <NoEmployeeLinkScreen
        onRetry={retry}
        onSignOut={signOut}
        fallback={(staffConsoleUrl) => <UnlinkedAccountScreen onRetry={retry} onSignOut={signOut} staffConsoleUrl={staffConsoleUrl} />}
      />
    );
  }
  if (state.status === 'problem' && state.problem === 'ended') return <AccessEndedScreen onSignOut={signOut} />;
  if (state.status === 'problem' && state.problem === 'signed_out') return <BootScreen />;
  if (state.status === 'problem' && state.problem === 'mfa_setup') return <TwoStepScreen kind="setup" onRetry={retry} onSignOut={signOut} auto={twoStepAuto.current} />;
  if (state.status === 'problem' && state.problem === 'mfa_required') return <TwoStepScreen kind="verify" onRetry={retry} onSignOut={signOut} auto={twoStepAuto.current} />;
  if (state.status === 'choose') return <EmployerPicker links={state.links} onChoose={chooseLink} onSignOut={signOut} />;
  // A new Terms or Privacy Notice version took effect since this employee last agreed.
  // A former employee keeps read-only access under the terms they agreed to.
  if (state.status === 'ready' && !viewAs && state.info.status !== 'former' && state.info.terms && !state.info.terms.accepted) {
    return <TermsUpdateScreen terms={state.info.terms} onSignOut={signOut} />;
  }

  if (state.status === 'problem') {
    const actions = { onRetry: retry, onSignOut: signOut };
    const content = state.problem === 'offline' ? <OfflineState {...actions} />
      : state.problem === 'network' ? <NetworkErrorState {...actions} />
        : state.problem === 'rate_limited' ? <RateLimitedState {...actions} />
          : state.problem === 'employee_app_unavailable' ? <TemporarilyUnavailableState {...actions} />
            : <ErrorState {...actions} />;
    // No tabs here: they would change the address without changing the screen.
    return <EmployeeShell viewAs={viewAs} showNav={false}>{content}</EmployeeShell>;
  }

  // The one-time "Go paperless?" step is a single question: no tabs.
  const onStep = (location.pathname.replace(/\/+$/, '') || '/') === PAPERLESS_PATH;
  return (
    <EmployeeShell viewAs={viewAs} showNav={!onStep}>
      {state.status === 'loading' ? <LoadingState /> : (
        <Routes>
          <Route index element={<HomeTab />} />
          <Route path="pay" element={<PayTab />} />
          <Route path="pay/all" element={<PayTab />} />
          <Route path="pay/:statementId" element={<PayTab />} />
          <Route path="taxes" element={<TaxesTab />} />
          <Route path="taxes/withholding" element={<WithholdingScreen />} />
          <Route path="taxes/withholding/form" element={<W4FormScreen />} />
          <Route path="my-info" element={<MyInfoTab />} />
          <Route path="help" element={<HelpTab />} />
          <Route path="clock" element={<ClockScreen />} />
          <Route path="clock/work" element={<WorkLinesScreen />} />
          <Route path="clock/summary" element={<WorkSummaryScreen />} />
          <Route path="schedule" element={<ScheduleScreen />} />
          <Route path={PAPERLESS_PATH.slice(1)} element={<PaperlessStep />} />
          <Route path="*" element={<Navigate to="/" replace />} />
        </Routes>
      )}
    </EmployeeShell>
  );
}

const SIGN_UP_PATHS = new Set(['/activate', '/sign-up', '/sign-up/done', '/claim', '/add-access', '/reactivate']);

function AppRoutes({ viewAs }: { viewAs?: ViewOnlyGrant | null }): ReactElement {
  const { isSignedIn } = useEmployeeAuth();
  const location = useLocation();

  const path = location.pathname.replace(/\/+$/, '') || '/';
  if (supportToken) return isSignedIn ? <EmployeeSupportView token={supportToken} /> : <SupportSignIn />;
  if (path === '/kiosk' && !viewAs) return <KioskScreen />;
  // A published Terms or Privacy Notice version, readable signed in or not.
  if (/^\/legal\/(terms|privacy)\/[^/]+$/.test(path)) {
    return <Routes><Route path="/legal/:kind/:version" element={<LegalDocumentScreen />} /></Routes>;
  }

  // The invite links (EmployeeLinks::AppUrl) are /activate, /claim and
  // /reactivate, each with #token=…; Clerk's invitation lands on /sign-up.
  if (!isSignedIn) {
    if (path === '/sign-in') return <SignInScreen />;
    if (path === '/') return <WelcomeScreen />;
    if (path === '/activate') return <ActivateScreen />;
    if (path === '/sign-up') return <SignUpAccountScreen />;
    // Both need the person's existing login: keep the token, sign in, come back.
    if (path === '/claim' || path === '/add-access') return <SignInFirst to="/claim" />;
    if (path === '/reactivate') return <SignInFirst to="/reactivate" />;
    if (isSigningOut()) return <Navigate to="/" replace />;
    // A deep link (for example from a "pay stub ready" email) signs in first, then opens.
    return <Navigate to="/sign-in" replace state={{ from: `${location.pathname}${location.search}` }} />;
  }
  if (path === '/sign-in') return <Navigate to={signInReturn(location.state)} replace />;
  arrivedAt(path);
  // A view-only "Sign in as" never signs anyone up or adds access to a login.
  if (viewAs && SIGN_UP_PATHS.has(path)) return <Navigate to="/" replace />;
  // Before the employee session, which the API refuses until two-step sign-in
  // is set up once REQUIRE_MFA is on. Never in a view-only support view: those
  // would be the staff member's own account settings.
  if (path === SECURITY_PATH) return viewAs ? <Navigate to="/" replace /> : <SecurityScreen />;
  // Time for costing needs a time-only grant, never an employee link (p2.01).
  if (path === TIME_ONLY_PATH) return viewAs ? <Navigate to="/" replace /> : <TimeOnlyScreen />;
  // Signed in, before the employee session: sign-up's last step, and invites for a login that already exists.
  if (path === '/activate') return <SignedInInvite />;
  if (path === '/sign-up') return <Navigate to="/sign-up/done" replace />;
  if (path === '/sign-up/done') return <FinishSignUpScreen />;
  if (path === '/claim' || path === '/add-access') return <LinkCheckScreen mode="claim" />;
  if (path === '/reactivate') return <LinkCheckScreen mode="reactivate" />;
  // After /claim or /reactivate, open the employer just added (chooseLink still
  // checks it's one of this login's usable links).
  const claimedLinkId = (location.state as { linkId?: unknown } | null)?.linkId;
  return (
    <EmployeeSessionProvider viewOnly={Boolean(viewAs)} initialLinkId={!viewAs && typeof claimedLinkId === 'string' ? claimedLinkId : null}>
      <SignedInApp viewAs={viewAs} />
    </EmployeeSessionProvider>
  );
}

function SupportSignIn(): ReactElement {
  const { SignInForm } = useEmployeeAuth();
  return (
    <main className="emp-auth emp-auth-top">
      <p className="mb-4 font-semibold">Sign in with your staff account to open the support view.</p>
      <SignInForm redirectTo="/" />
    </main>
  );
}

function EmployeeSupportView({ token }: { token: string }): ReactElement {
  const { getToken } = useEmployeeAuth();
  const { grant, loadError, endError, ending, end, retry, leave } = useSupportView(API_BASE_URL, getToken, '/');
  const support = useMemo(() => {
    const link = parseLinks([grant?.link])[0];
    return link ? { token, link } : null;
  }, [grant, token]);

  if (grant && support) return (
    <EmployeeSessionProvider support={support}>
      <SignedInApp viewAs={{ name: grant.name, onEnd: () => { void end(); }, ending, error: endError }} />
    </EmployeeSessionProvider>
  );
  return (
    <main className="emp-auth emp-auth-top space-y-4">
      <p role="status">{loadError || (grant ? 'This support view is unavailable.' : 'Loading support view…')}</p>
      {(loadError || grant) && (
        <div className="flex flex-wrap gap-2">
          <button type="button" className="emp-btn" onClick={retry}>Try again</button>
          <button type="button" className="emp-btn" onClick={leave}>Leave support view</button>
        </div>
      )}
    </main>
  );
}

function AuthProvider({ brand, children }: { brand: EmployeeBrand; children: ReactNode }): ReactElement {
  if (CLERK_PUBLISHABLE_KEY) return <ClerkAuthProvider publishableKey={CLERK_PUBLISHABLE_KEY} brand={brand}>{children}</ClerkAuthProvider>;
  if (import.meta.env.DEV) return <DevPreviewAuthProvider>{children}</DevPreviewAuthProvider>;
  return <UnavailableScreen />;
}

// Development only: `?previewViewAs=Name` shows the view-only banner until
// M4-9 wires it to a real grant.
const PREVIEW_VIEW_AS = import.meta.env.DEV && typeof window !== 'undefined'
  ? new URLSearchParams(window.location.search).get('previewViewAs') : null;

export default function EmployeeApp({ viewAs }: { viewAs?: ViewOnlyGrant | null }): ReactElement {
  const { branding, retry } = useTenantBranding();
  const brand = useMemo(() => brandFrom(branding?.status === 'enabled' ? branding.branding : null), [branding]);
  useEmployeeInstallMetadata(brand, !supportToken && (!TENANT_HOST || branding?.status === 'enabled'), TENANT_SLUG);
  const grant = viewAs ?? (PREVIEW_VIEW_AS ? { name: PREVIEW_VIEW_AS, minutesLeft: 27, onEnd: () => window.location.assign('/') } : null);
  // The neutral brand still supplies --action, so the retry buttons on the
  // startup error screens don't render white on white.
  const style = brandStyle(brand) as CSSProperties;
  if (TENANT_HOST && !branding) return <BootScreen />;
  if (branding?.status === 'disabled') {
    return <div className="employee-app" style={style}><TenantUnavailableScreen onRetry={retry} /></div>;
  }
  if (branding?.status === 'error') {
    return <div className="employee-app" style={style}><TenantConnectionErrorScreen onRetry={retry} /></div>;
  }
  return (
    <BrandContext.Provider value={brand}>
      <div className="employee-app" style={style}>
        <BrowserRouter>
          {!supportToken && !grant && <PostHogPageView surface="employee" />}
          <AuthProvider brand={brand}>
            <SignOutProvider>
              <HideAmountsProvider>
                <AppRoutes viewAs={grant} />
              </HideAmountsProvider>
            </SignOutProvider>
          </AuthProvider>
        </BrowserRouter>
      </div>
    </BrandContext.Provider>
  );
}
