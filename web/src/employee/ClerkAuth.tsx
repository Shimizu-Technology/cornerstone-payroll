import { AccountSecurityProfile } from '@/components/account/AccountSecurityProfile';
import { useCallback, useEffect, useMemo, useState, useSyncExternalStore, type ComponentProps, type ReactNode, type ReactElement } from 'react';
import { ClerkProvider, SignIn, SignUp, useAuth, useClerk, useUser, useReverification } from '@clerk/react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { beginStepUpOverlay } from '@/components/ui/dialog-overlay';
import { duplicatePhoneClerkErrors, firstSignInCopy, reverificationCopy } from '@/lib/clerkReverificationCopy';
import { isPhoneLogin, PHONE_LOGIN_HIDDEN_SECTIONS } from '@/lib/phoneLoginSections';
// Pinned so a Clerk CDN update can't change the sign-in markup our styles target.
import { ui as clerkUi } from '@clerk/ui';
import type { EmployeeBrand } from './brand';
import { EmployeeApiError, StepUpCancelledError, StepUpRequiredError } from './api';
import { beginClerkPhoneSignIn } from './clerkPhoneSignIn';
import { EmployeeAuthContext, type EmployeeAuthValue } from './contexts';
import { BootScreen, SignInLoadErrorScreen } from './StateScreens';

type ClerkProviderProps = ComponentProps<typeof ClerkProvider>;

const CLERK_BOOT_TIMEOUT_MS = 15_000;
const DISPLAY_FONT = '"Plus Jakarta Sans", "Source Sans 3", system-ui, sans-serif';
const BODY_FONT = '"Source Sans 3", system-ui, -apple-system, "Segoe UI", sans-serif';

// The sign-in and sign-up forms are part of the page, so their card has no
// background or edge. Only those two: Clerk's pop-ups need their own white card
// to be readable over the page behind them.
const FORM_ON_PAGE = {
  elements: {
    // Visible overflow and a little side padding keep field borders and focus rings from being clipped.
    cardBox: { width: '100%', maxWidth: '100%', overflow: 'visible', boxShadow: 'none', border: 'none', borderRadius: 0, background: 'transparent' },
    card: { boxShadow: 'none', border: 'none', background: 'transparent', padding: '8px 4px 16px' },
    footer: { background: 'transparent' },
  },
};

// Style objects rather than utility classes: Clerk's own styles sit outside
// Tailwind's layers, so only these reliably win.
function appearanceFor(brand: EmployeeBrand): ClerkProviderProps['appearance'] {
  return {
    variables: {
      colorPrimary: brand.action,
      colorForeground: '#0f172a',
      colorMutedForeground: '#475569',
      colorDanger: '#b91c1c',
      fontFamily: BODY_FONT,
      fontFamilyButtons: BODY_FONT,
      fontSize: '1rem',
      borderRadius: '0.875rem',
    },
    elements: {
      rootBox: { width: '100%' },
      header: { alignItems: 'flex-start', textAlign: 'left' },
      headerTitle: { fontFamily: DISPLAY_FONT, fontSize: '1.65rem', fontWeight: 800, lineHeight: 1.2, letterSpacing: '-0.01em' },
      headerSubtitle: { fontSize: '1.06rem', color: '#1e293b' },
      formFieldLabel: { fontSize: '1rem', fontWeight: 700 },
      // 16px or larger so iOS doesn't zoom into the field.
      formFieldInput: { minHeight: '52px', borderRadius: '14px', fontSize: 'max(16px, 1rem)' },
      formFieldInputGroup: { '& input': { paddingInlineEnd: '52px' } },
      formFieldInputShowPasswordButton: { minWidth: '44px', minHeight: '44px' },
      formButtonPrimary: { minHeight: '52px', borderRadius: '999px', fontSize: '1.06rem', fontWeight: 700, boxShadow: 'none', backgroundImage: 'none' },
      socialButtonsBlockButton: { minHeight: '52px', borderRadius: '999px' },
      socialButtonsBlockButtonText: { fontSize: '1.06rem', fontWeight: 700, color: '#0f172a' },
      // The account modal too: text codes are set up under Two-step
      // verification instead (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
      profileSection__phoneNumbers: { display: 'none' },
    },
    signIn: FORM_ON_PAGE,
    signUp: FORM_ON_PAGE,
  };
}

function ClerkSignInForm({ redirectTo }: { redirectTo: string }): ReactElement {
  return (
    <SignIn
      routing="hash"
      withSignUp={false}
      forceRedirectUrl={redirectTo}
      fallbackRedirectUrl="/"
      // Clerk also uses footerAction for switching factors. Hide only its
      // SignInStart sign-up prompt, since employees start from an invite.
      appearance={{ elements: { footerAction__signIn: { display: 'none' } } }}
    />
  );
}

// Opened from the Clerk invitation the API returns (M4-2); Clerk reads the
// ticket from the address, so the email can't be changed here.
function ClerkSignUpForm({ redirectTo }: { redirectTo: string }): ReactElement {
  return <SignUp routing="hash" forceRedirectUrl={redirectTo} fallbackRedirectUrl={redirectTo} signInUrl="/sign-in" />;
}

type Attempt = () => Promise<unknown>;
interface StepUpOverlayState {
  reverified: boolean;
  releaseOverlay: (() => void) | null;
}

const POST_STEP_UP_RETRY_DELAYS_MS = [250, 600];

function waitStepUp(ms: number): Promise<void> {
  return new Promise((resolve) => globalThis.setTimeout(resolve, ms));
}

/** Exported for tests. */
export function ClerkAuthBridge({ children }: { children: ReactNode }): ReactElement {
  const { isSignedIn, getToken, signOut } = useAuth();
  // useAuth counts a pending session as signed out unless asked.
  const { isSignedIn: hasSession } = useAuth({ treatPendingAsSignedOut: false });
  const setupPending = Boolean(hasSession) && !isSignedIn;
  const { user } = useUser();
  // A phone sign-in login has no email: it is shown by its phone instead.
  const email = user?.primaryEmailAddress?.emailAddress ?? user?.primaryPhoneNumber?.phoneNumber ?? null;
  const secondStepSetUp = user?.twoFactorEnabled === true;
  const clerk = useClerk();
  const { openUserProfile } = clerk;
  // Clerk shows its "confirm it's you" prompt when the fetcher returns the
  // API's reverification hint, at the level the hint names (first_factor
  // while REQUIRE_MFA is off, second_factor once it's on), then runs the
  // same attempt again.
  const reverify = useReverification(async (state: StepUpOverlayState, attempt: Attempt) => {
    if (state.reverified) {
      state.releaseOverlay?.();
      state.releaseOverlay = null;
      const session = clerk?.session as { reload?: () => Promise<unknown> } | null | undefined;
      for (let retry = 0; retry <= POST_STEP_UP_RETRY_DELAYS_MS.length; retry += 1) {
        if (typeof session?.reload === 'function') {
          await session.reload().catch(() => undefined);
        }
        try {
          return { result: await attempt() };
        } catch (error) {
          if (error instanceof StepUpRequiredError) {
            if (retry < POST_STEP_UP_RETRY_DELAYS_MS.length) {
              await waitStepUp(POST_STEP_UP_RETRY_DELAYS_MS[retry]);
              continue;
            }
            return { clerk_error: error.hint };
          }
          throw error;
        }
      }
    }
    try {
      return { result: await attempt() };
    } catch (error) {
      if (error instanceof StepUpRequiredError) {
        state.reverified = true;
        state.releaseOverlay = beginStepUpOverlay();
        return { clerk_error: error.hint };
      }
      throw error;
    }
  });
  const stepUp = useCallback(async <T,>(attempt: () => Promise<T>): Promise<T> => {
    const state: StepUpOverlayState = { reverified: false, releaseOverlay: null };
    try {
      const outcome = await reverify(state, attempt as Attempt) as { result?: unknown; clerk_error?: unknown };
      // A hint that comes back again after reverifying means the API still refused.
      if ('clerk_error' in outcome) throw new EmployeeApiError('server', 403);
      return outcome.result as T;
    } catch (error) {
      if (isReverificationCancelledError(error)) throw new StepUpCancelledError();
      throw error;
    } finally {
      state.releaseOverlay?.();
      state.releaseOverlay = null;
    }
  }, [reverify]);
  // A phone sign-in login keeps the account it was linked with (lib/phoneLoginSections).
  const phoneLogin = isPhoneLogin(user);
  const value = useMemo<EmployeeAuthValue>(() => ({
    isSignedIn: Boolean(isSignedIn),
    setupPending,
    email,
    getToken: (options) => getToken(options?.fresh ? { skipCache: true } : undefined),
    secondStepSetUp,
    signOut: (redirectUrl = '/') => signOut({ redirectUrl }),
    SignInForm: ClerkSignInForm,
    beginPhoneSignIn: (ticket) => beginClerkPhoneSignIn(clerk, ticket),
    SignUpForm: ClerkSignUpForm,
    stepUp,
    openAccountSettings: () => openUserProfile(phoneLogin ? { appearance: { elements: PHONE_LOGIN_HIDDEN_SECTIONS } } : undefined),
    AccountSecurityPanel: AccountSecurityProfile,
  }), [isSignedIn, setupPending, email, secondStepSetUp, getToken, signOut, stepUp, openUserProfile, phoneLogin, clerk]);
  return <EmployeeAuthContext.Provider value={value}>{children}</EmployeeAuthContext.Provider>;
}

function ClerkBoot({ children }: { children: ReactNode }): ReactElement {
  const clerk = useClerk();
  const { isLoaded } = useAuth();
  const subscribe = useCallback((onChange: () => void) => {
    clerk.on('status', onChange);
    return () => clerk.off('status', onChange);
  }, [clerk]);
  // Status only describes this gate while Clerk is starting up. Keep the app
  // mounted when a loaded session sees a later service interruption.
  const status = useSyncExternalStore(subscribe, () => isLoaded ? undefined : clerk.status);
  const loadFailed = status === 'error' || status === 'degraded';
  const [timedOut, setTimedOut] = useState(false);

  useEffect(() => {
    if (isLoaded || loadFailed) return;
    const timer = window.setTimeout(() => setTimedOut(true), CLERK_BOOT_TIMEOUT_MS);
    return () => window.clearTimeout(timer);
  }, [isLoaded, loadFailed]);

  if (loadFailed) return <SignInLoadErrorScreen />;
  if (isLoaded) return <ClerkAuthBridge>{children}</ClerkAuthBridge>;
  if (timedOut) return <SignInLoadErrorScreen />;
  return <BootScreen />;
}

export function ClerkAuthProvider({ publishableKey, brand, children }: { publishableKey: string; brand: EmployeeBrand; children: ReactNode }): ReactElement {
  const appearance = useMemo(() => appearanceFor(brand), [brand]);
  const localization = useMemo<ClerkProviderProps['localization']>(() => ({
    signIn: {
      start: {
        title: 'Sign in',
        titleCombined: 'Sign in',
        subtitle: brand.isFallback ? 'See your pay stubs and tax forms.' : `See your pay from ${brand.name}.`,
        subtitleCombined: brand.isFallback ? 'See your pay stubs and tax forms.' : `See your pay from ${brand.name}.`,
      },
      emailCode: { subtitle: `to continue to ${brand.name}` },
      emailCodeMfa: { subtitle: `to continue to ${brand.name}` },
      emailLink: { subtitle: `to continue to ${brand.name}` },
      emailLinkMfa: { subtitle: `to continue to ${brand.name}` },
      phoneCode: { subtitle: `to continue to ${brand.name}` },
      phoneCodeMfa: { subtitle: `to continue to ${brand.name}` },
    },
    signUp: {
      ...firstSignInCopy.signUp,
      start: {
        title: 'Create your account',
        subtitle: 'Choose how you want to sign in.',
      },
    },
    taskSetupMfa: firstSignInCopy.taskSetupMfa,
    reverification: reverificationCopy,
    unstable__errors: duplicatePhoneClerkErrors,
  }), [brand]);
  return (
    <ClerkProvider
      publishableKey={publishableKey}
      ui={clerkUi}
      appearance={appearance}
      localization={localization}
      signInUrl="/sign-in"
      signUpUrl="/sign-up"
      afterSignOutUrl="/"
    >
      <ClerkBoot>{children}</ClerkBoot>
    </ClerkProvider>
  );
}
