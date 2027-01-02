/* eslint-disable react-refresh/only-export-components */
import { createContext, useContext, useEffect, useRef, useState, useCallback } from 'react';
import { useAuth as useClerkAuth } from '@clerk/react';
import { ApiError, authApi, isMfaRequiredCode, MFA_REQUIRED_EVENT, setAuthToken, setAuthTokenProvider } from '@/services/api';
import { clearAllDrafts } from '@/components/client-portal/messageDrafts';
import { clearReviewFilters } from '@/lib/review-filter-memory';
import { clearClientBrandLogoCache } from '@/hooks/useClientBrandLogo';
import { resetFirmContactCache } from '@/hooks/useFirmContact';
import { resetAnalytics } from '@/lib/analytics';
import { setClerkImpersonating } from '@/lib/support-session';
import { clearPendingSentryReports } from '@/lib/sentry';
import { clearStoredAuthReturnPath } from '@/lib/auth-return-url';
import { confirmEarlyCompanyList, dropEarlyCompanyList, startEarlyCompanyList } from '@/lib/company-list-bootstrap';
import { isStaffEntitlements, type AuthEntitlements } from '@/services/platform-entitlements';
import { safeExternalUrl } from '@/lib/safe-url';
import { supportToken } from '@/support/grant';
import { practicePass, PRACTICE_STOP_EVENT } from '@/support/practice';

interface User {
  id: number;
  email: string;
  name: string;
  role: string;
  client_access_level?: 'manager' | 'viewer' | null;
  organization_id?: number;
  organization_name?: string;
  company_id: number | null;
  company_name: string | null;
  employee_app_url?: string | null;
  /** Time for costing in the employee app, when the firm granted it (p2.01). */
  time_entry_url?: string | null;
  employee_app_urls?: { company_id: number; company_name: string; url: string }[];
  tax_staff_entrance_url?: string | null;
  website_company_ids?: number[];
  website_companies?: Array<{ id: number; name: string }>;
  assigned_company_ids: number[];
  capabilities: string[];
  company_capabilities?: Record<string, string[]>;
  /** An active Tax staff grant (never in a support view): the Tax Practice workspace may open. */
  tax_staff?: boolean;
  /** Tax access and the organization's Tax Practice workspace is on, so it can open now. */
  tax_workspace_active?: boolean;
  /** Organization modules in the plan, for example org.tax_practice. */
  organization_modules?: string[];
  /** Branded Tax Client Portals where this login has a tax profile (#990), for the workspace switch. Never in a support view. */
  tax_portal_workspaces?: { organization_id: number; organization_name: string; portal_url: string }[];
}

/**
 * A sign-out that takes over the screen until the next page opens (or it
 * fails). 'reloading' covers a back-forward cache restore until the reload
 * replaces the page.
 */
export type SignOutStatus = 'idle' | 'signing_out' | 'failed' | 'reloading';

/** A sign-out Clerk hasn't answered by then is reported as failed, with a retry. */
export const SIGN_OUT_TIMEOUT_MS = 12_000;

/** Page changes after sign-out, kept apart so tests can watch them. */
export const signOutNavigation = {
  assign: (url: string): void => { window.location.assign(url); },
  reload: (): void => { window.location.reload(); },
};

/** Why the backend refused to open an account, kept so the sign-in screen can explain it. */
export interface AuthProblem {
  status: number | null;
  code?: string;
  message: string;
  signOutFailed?: boolean;
}

interface AuthContextType {
  user: User | null;
  /** /auth/me entitlements, role-scoped by the server (and for the viewed user in a support view). */
  entitlements?: AuthEntitlements | null;
  /** The company ID that `entitlements` was fetched for (needed for limited summaries that carry no company_id). */
  entitlementsCompanyId?: number | null;
  /** True while refreshEntitlements is waiting on /auth/me for a newly selected client. */
  entitlementsRefreshing?: boolean;
  authProblem: AuthProblem | null;
  isLoading: boolean;
  isAuthenticated: boolean;
  isAdmin: boolean;
  isSuperAdmin: boolean;
  isManager: boolean;
  isAccountant: boolean;
  isClient: boolean;
  /** A read-only client login: the API refuses every write (CLIENT_VIEW_ONLY_MESSAGE). */
  isClientViewer: boolean;
  /** True when Clerk's session carries an impersonation `act` claim. */
  isClerkImpersonating?: boolean;
  hasCapability: (capability: string) => boolean;
  /**
   * showSigningOut swaps the workspace for the "Signing out" screen until the
   * page changes, and keeps that screen (with a retry) if Clerk refuses.
   */
  signOut: (options?: { redirectUrl?: string; deferAccountClear?: boolean; showSigningOut?: boolean; onSignedOut?: () => void }) => Promise<void>;
  /** Set only by a showSigningOut sign-out; idle in dev mode, which has no Clerk session to end. */
  signOutStatus?: SignOutStatus;
  refreshUser: (options?: { skipTokenCache?: boolean }) => Promise<void>;
  /**
   * Re-read /auth/me entitlements for a newly selected client. A failure keeps
   * the signed-in user and the last summary (the API enforces every module).
   * Returns false when the latest request fails so callers can schedule a retry.
   */
  refreshEntitlements?: (companyId: number) => Promise<boolean | void>;
}

const AuthContext = createContext<AuthContextType | undefined>(undefined);

function authProblemFrom(err: unknown): AuthProblem {
  if (err instanceof ApiError) {
    const { data } = err;
    const code = data && typeof data === 'object' && 'code' in data && typeof data.code === 'string' ? data.code : undefined;
    return { status: err.status, code, message: err.message };
  }
  return { status: null, message: err instanceof Error ? err.message : 'Could not load your account' };
}
const mfaRequiredProblem: AuthProblem = {
  status: 403,
  code: 'mfa_required',
  message: 'Multi-factor authentication is required before accessing payroll.',
};

type AuthResponse = Extract<Awaited<ReturnType<typeof authApi.me>>, { user: unknown }>;

function taxPortalWorkspaces(response: AuthResponse): NonNullable<User['tax_portal_workspaces']> {
  // The server sends none in a support view; the support token makes sure.
  if (supportToken || practicePass || !Array.isArray(response.tax_portal_workspaces)) return [];
  return response.tax_portal_workspaces.flatMap((workspace) => {
    const url = safeExternalUrl(workspace.portal_url);
    return url ? [{ organization_id: workspace.organization_id, organization_name: workspace.organization_name, portal_url: url }] : [];
  });
}

function mapAuthUser(response: AuthResponse): User {
  const { user, roles, entitlements } = response;
  return {
    id: user.id,
    email: user.email,
    name: user.name,
    role: user.role,
    client_access_level: user.client_access_level ?? null,
    organization_id: user.organization_id,
    organization_name: user.organization_name,
    company_id: user.company_id,
    company_name: user.company_name,
    // A link to another site would open signed in as whoever uses this browser.
    employee_app_url: practicePass ? null : user.employee_app_url,
    time_entry_url: practicePass ? null : user.time_entry_url,
    employee_app_urls: practicePass ? [] : user.employee_app_urls,
    tax_staff_entrance_url: practicePass ? null : user.tax_staff_entrance_url,
    website_company_ids: user.website_company_ids,
    website_companies: user.website_companies,
    assigned_company_ids: user.assigned_company_ids || [],
    capabilities: user.capabilities || [],
    company_capabilities: user.company_capabilities || {},
    tax_staff: roles?.tax_staff === true,
    tax_workspace_active: roles?.tax_staff === true && roles.tax_workspace_active === true,
    organization_modules: (entitlements && 'organization_modules' in entitlements ? entitlements.organization_modules : null) ?? [],
    tax_portal_workspaces: taxPortalWorkspaces(response),
  };
}

// Dev mode bypass — when VITE_CLERK_PUBLISHABLE_KEY is not set
const isDevMode = !import.meta.env.VITE_CLERK_PUBLISHABLE_KEY;

function entitlementsCompanyIdFor(
  entitlements: AuthEntitlements | null | undefined,
  user?: { company_id?: number | null } | null,
  requestedCompanyId?: number,
): number | null {
  if (!entitlements) return null;
  if (isStaffEntitlements(entitlements)) return entitlements.company_id ?? null;
  return requestedCompanyId ?? user?.company_id ?? null;
}

/** Latest-wins entitlement refresh: an older answer never replaces a newer client's summary. */
function useEntitlementRefresh(
  applyEntitlements: (
    value: AuthEntitlements | null | undefined,
    user?: { company_id?: number | null } | null,
    requestedCompanyId?: number,
  ) => void,
  setEntitlementsRefreshing: (value: boolean) => void,
) {
  const sequence = useRef(0);
  return useCallback(async (companyId: number): Promise<boolean> => {
    const request = sequence.current + 1;
    sequence.current = request;
    setEntitlementsRefreshing(true);
    try {
      const res = await authApi.me(undefined, companyId);
      if (request === sequence.current && res.user) {
        applyEntitlements(res.entitlements, res.user, companyId);
        return true;
      }
      return request !== sequence.current;
    } catch {
      // Keep the user and the previous summary; a transient failure must not sign anyone out.
      return false;
    } finally {
      if (request === sequence.current) {
        setEntitlementsRefreshing(false);
      }
    }
  }, [applyEntitlements, setEntitlementsRefreshing]);
}
const authEnabled = import.meta.env.VITE_AUTH_ENABLED === 'true';

function isAdminRole(role?: string) {
  return role === 'admin' || role === 'org_admin' || role === 'super_admin';
}

/** Sign-in without Clerk: local development, and a practice tab, which sends its practice pass. */
function DevAuthProvider({ children }: { children: React.ReactNode }) {
  const [user, setUser] = useState<User | null>(null);
  const [entitlements, setEntitlements] = useState<AuthEntitlements | null>(null);
  const [entitlementsCompanyId, setEntitlementsCompanyId] = useState<number | null>(null);
  const [entitlementsRefreshing, setEntitlementsRefreshing] = useState(false);
  const applyEntitlements = useCallback(
    (value: AuthEntitlements | null | undefined, nextUser?: { company_id?: number | null } | null, requestedCompanyId?: number) => {
      const resolved = value ?? null;
      setEntitlements(resolved);
      setEntitlementsCompanyId(entitlementsCompanyIdFor(resolved, nextUser, requestedCompanyId));
    },
    [],
  );
  const refreshEntitlements = useEntitlementRefresh(applyEntitlements, setEntitlementsRefreshing);
  const [authProblem, setAuthProblem] = useState<AuthProblem | null>(null);
  const [isLoading, setIsLoading] = useState(!authEnabled || Boolean(practicePass));
  const previousUserIdRef = useRef<number | null>(null);

  const updateUser = useCallback((nextUser: User | null) => {
    const nextUserId = nextUser?.id ?? null;
    if (previousUserIdRef.current !== null && previousUserIdRef.current !== nextUserId) {
      clearClientBrandLogoCache();
      resetFirmContactCache();
      clearPendingSentryReports();
      // Whoever signs in next (or nobody) never gets the last person's Review shifts filters:
      // this covers the MFA sign-outs and signing out in another tab, too.
      clearReviewFilters();
    }
    previousUserIdRef.current = nextUserId;
    if (!nextUser) dropEarlyCompanyList();
    setUser(nextUser);
  }, []);

  useEffect(() => {
    // Dev mode does not rely on Clerk token provider.
    setAuthTokenProvider(practicePass ? async () => practicePass : null);
    setAuthToken(practicePass);
  }, []);

  useEffect(() => {
    // If auth is enabled but Clerk is not configured, don't hammer /auth/me.
    // The UI should route to /login and show the missing configuration state.
    if (authEnabled && !practicePass) {
      return;
    }

    // In dev mode, just fetch /auth/me without a token. The client list starts
    // beside it and is used only once /auth/me confirms the user.
    startEarlyCompanyList(practicePass);
    authApi.me()
      .then((res) => {
        if (!res.user) throw new Error('Could not load your account');
        confirmEarlyCompanyList(practicePass, res.user.id);
        updateUser(mapAuthUser(res));
        applyEntitlements(res.entitlements, res.user);
        setAuthProblem(null);
      })
      .catch((err) => { updateUser(null); applyEntitlements(null); setAuthProblem(authProblemFrom(err)); })
      .finally(() => setIsLoading(false));
  }, [applyEntitlements, updateUser]);

  return (
    <AuthContext.Provider
      value={{
        user,
        entitlements,
        entitlementsCompanyId,
        entitlementsRefreshing,
        authProblem,
        isLoading,
        isAuthenticated: !!user,
        isAdmin: isAdminRole(user?.role),
        isSuperAdmin: user?.role === 'super_admin',
        isManager: user?.role === 'manager' || isAdminRole(user?.role),
        isAccountant: user?.role === 'accountant',
        isClient: user?.role === 'client',
        isClientViewer: user?.role === 'client' && user.client_access_level === 'viewer',
        isClerkImpersonating: false,
        hasCapability: (capability) => user?.capabilities.includes(capability) === true,
        signOutStatus: 'idle',
        signOut: async (options) => {
          if (practicePass) {
            window.dispatchEvent(new Event(PRACTICE_STOP_EVENT));
            return;
          }
          clearStoredAuthReturnPath();
          clearAllDrafts();
          clearReviewFilters();
          clearClientBrandLogoCache();
          resetFirmContactCache();
          authApi.logout();
          options?.onSignedOut?.();
          updateUser(null);
          applyEntitlements(null);
          setEntitlementsRefreshing(false);
        },
        refreshUser: async () => {
          const res = await authApi.me();
          if (!res.user) throw new Error('Could not load your account');
          updateUser(mapAuthUser(res));
          applyEntitlements(res.entitlements, res.user);
          setAuthProblem(null);
        },
        refreshEntitlements,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
}

function ClerkAuthProvider({ children }: { children: React.ReactNode }) {
  const { isSignedIn, isLoaded, actor, getToken, signOut: clerkSignOut } = useClerkAuth();
  useEffect(() => {
    setClerkImpersonating(Boolean(actor));
  }, [actor]);
  const [user, setUser] = useState<User | null>(null);
  const [entitlements, setEntitlements] = useState<AuthEntitlements | null>(null);
  const [entitlementsCompanyId, setEntitlementsCompanyId] = useState<number | null>(null);
  const [entitlementsRefreshing, setEntitlementsRefreshing] = useState(false);
  const applyEntitlements = useCallback(
    (value: AuthEntitlements | null | undefined, nextUser?: { company_id?: number | null } | null, requestedCompanyId?: number) => {
      const resolved = value ?? null;
      setEntitlements(resolved);
      setEntitlementsCompanyId(entitlementsCompanyIdFor(resolved, nextUser, requestedCompanyId));
    },
    [],
  );
  const refreshEntitlements = useEntitlementRefresh(applyEntitlements, setEntitlementsRefreshing);
  const [authProblem, setAuthProblem] = useState<AuthProblem | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const [signOutStatus, setSignOutStatus] = useState<SignOutStatus>('idle');
  const signOutInFlight = useRef<Promise<void> | null>(null);
  const signOutAttempt = useRef(0);
  // Set once any attempt has ended the session and opened the next page;
  // only a back-forward cache restore (a new generation) starts over.
  const signOutFinished = useRef(false);
  const signOutGeneration = useRef(0);
  const signOutStatusRef = useRef<SignOutStatus>('idle');
  signOutStatusRef.current = signOutStatus;
  const backendUnauthorized = useRef(false);
  const previousUserIdRef = useRef<number | null>(null);

  // Clear outgoing account logo cache BEFORE publishing the incoming account
  // so child effects for the new account never run ahead of a parent effect
  // that bumps the cache epoch and discards the incoming account's fetch.
  const updateUser = useCallback((nextUser: User | null) => {
    const nextUserId = nextUser?.id ?? null;
    if (previousUserIdRef.current !== null && previousUserIdRef.current !== nextUserId) {
      clearClientBrandLogoCache();
      resetFirmContactCache();
      clearPendingSentryReports();
      // Whoever signs in next (or nobody) never gets the last person's Review shifts filters:
      // this covers the MFA sign-outs and signing out in another tab, too.
      clearReviewFilters();
    }
    previousUserIdRef.current = nextUserId;
    setUser(nextUser);
    if (!nextUser) {
      dropEarlyCompanyList();
      applyEntitlements(null);
      setEntitlementsRefreshing(false);
    }
  }, [applyEntitlements]);

  useEffect(() => {
    if (!isSignedIn) {
      setAuthTokenProvider(null);
      setAuthToken(null);
      clearClientBrandLogoCache();
      resetFirmContactCache();
      return;
    }

    // Always fetch a fresh Clerk token before API requests.
    setAuthTokenProvider(() => getToken());
  }, [isSignedIn, getToken]);

  useEffect(() => {
    if (!isSignedIn) return;

    const requireMfa = (event: Event) => {
      const detail = (event as CustomEvent<{ code?: unknown; message?: unknown } | string | undefined>).detail;
      const code = typeof detail === 'object' && detail && isMfaRequiredCode(detail.code)
        ? detail.code
        : 'mfa_required';
      const message = typeof detail === 'object' && detail && typeof detail.message === 'string'
        ? detail.message
        : typeof detail === 'string'
          ? detail
          : mfaRequiredProblem.message;
      updateUser(null);
      setAuthProblem({ status: 403, code, message });
    };
    window.addEventListener(MFA_REQUIRED_EVENT, requireMfa);
    return () => window.removeEventListener(MFA_REQUIRED_EVENT, requireMfa);
  }, [isSignedIn, updateUser]);

  const refreshUser = useCallback(async (options?: { skipTokenCache?: boolean }) => {
    if (!isSignedIn) {
      updateUser(null);
      setAuthProblem((problem) => isMfaRequiredCode(problem?.code) ? null : problem);
      backendUnauthorized.current = false;
      setIsLoading(false);
      return;
    }

    if (backendUnauthorized.current) {
      setIsLoading(false);
      return;
    }

    try {
      const token = options?.skipTokenCache ? await getToken({ skipCache: true }) : await getToken();
      if (token) {
        // Set token for API calls
        setAuthToken(token);
      }

      // Before any account has loaded, the client list starts with the same
      // token so it doesn't wait a round trip behind /auth/me. It is used only
      // for the user /auth/me confirms for that token (see company-list-bootstrap).
      const startsCompanyList = Boolean(token) && !options?.skipTokenCache && previousUserIdRef.current === null;
      if (startsCompanyList) startEarlyCompanyList(token);
      const res = options?.skipTokenCache || startsCompanyList ? await authApi.me(token) : await authApi.me();
      if (res.mfa_required === true && res.mfa_verified === false) {
        // The bootstrap carries the same code as every MFA 403: set up a
        // second factor (mfa_enrollment_required) or finish it (mfa_required).
        updateUser(null);
        setAuthProblem(isMfaRequiredCode(res.code)
          ? { status: 403, code: res.code, message: typeof res.error === 'string' && res.error ? res.error : mfaRequiredProblem.message }
          : mfaRequiredProblem);
        return;
      }

      if (!res.user) throw new Error('Could not load your account');
      if (startsCompanyList) confirmEarlyCompanyList(token, res.user.id);
      updateUser(mapAuthUser(res));
      applyEntitlements(res.entitlements, res.user);
      setAuthProblem(null);
    } catch (err) {
      const problem = authProblemFrom(err);
      updateUser(null);
      if (err instanceof ApiError && err.status === 401) {
        // Suppress duplicate sign-outs while Clerk clears the rejected session.
        if (!backendUnauthorized.current) {
          backendUnauthorized.current = true;
          setAuthProblem(problem);
          clearAllDrafts();
          clearReviewFilters();
          clearClientBrandLogoCache();
          resetFirmContactCache();
          clearPendingSentryReports();
          authApi.logout();
          try {
            await clerkSignOut();
          } catch {
            backendUnauthorized.current = false;
            setAuthProblem({ ...problem, signOutFailed: true });
          }
        }
      } else {
        setAuthProblem(problem);
        if (problem.status !== 403 || !isMfaRequiredCode(problem.code)) {
          console.error('Failed to load user:', err);
        }
      }
    } finally {
      setIsLoading(false);
    }
  }, [applyEntitlements, isSignedIn, getToken, clerkSignOut, updateUser]);

  // Refresh user when Clerk auth state changes
  useEffect(() => {
    if (isLoaded) {
      refreshUser();
    }
  }, [isLoaded, isSignedIn, refreshUser]);

  const signOut = useCallback<AuthContextType['signOut']>((options) => {
    // A second click (Log out, Try again) joins the sign-out already running;
    // after one has finished the page is already leaving.
    if (signOutInFlight.current) return signOutInFlight.current;
    if (signOutFinished.current) return Promise.resolve();
    const attempt = signOutAttempt.current + 1;
    signOutAttempt.current = attempt;
    const generation = signOutGeneration.current;
    const clearAccount = (): void => {
      updateUser(null);
      setAuthProblem(null);
    };
    const deferClear = Boolean(options?.redirectUrl || options?.deferAccountClear);
    // Keeping the user until Clerk confirms sign-out keeps the screen
    // mounted so it can report a failed attempt or complete an isolated handoff.
    if (!deferClear) clearAccount();
    let settled = false;
    // Runs once Clerk has ended the session: from Clerk's callback, or after
    // it resolves without one (another tab already signed out). Everything
    // is cleared before this page leaves, so nothing reaches the next login.
    // A timed-out attempt that Clerk completes after a retry started still
    // counts, once, for every attempt.
    const finish = (): void => {
      if (signOutFinished.current || signOutGeneration.current !== generation) return;
      signOutFinished.current = true;
      if (options?.showSigningOut) setSignOutStatus('signing_out');
      clearStoredAuthReturnPath();
      clearAllDrafts();
      clearReviewFilters();
      clearClientBrandLogoCache();
      resetFirmContactCache();
      dropEarlyCompanyList();
      resetAnalytics();
      clearPendingSentryReports();
      authApi.logout();
      if (options?.onSignedOut) options.onSignedOut();
      else signOutNavigation.assign(options?.redirectUrl ?? '/');
    };
    const fail = (): void => {
      if (signOutFinished.current || signOutAttempt.current !== attempt || signOutGeneration.current !== generation) return;
      settled = true;
      signOutInFlight.current = null;
      if (options?.showSigningOut) setSignOutStatus('failed');
    };
    let timeout: ReturnType<typeof setTimeout> | undefined;
    if (options?.showSigningOut) {
      setSignOutStatus('signing_out');
      timeout = setTimeout(fail, SIGN_OUT_TIMEOUT_MS);
    }
    const run = (async () => {
      try {
        await clerkSignOut(finish);
      } catch (error) {
        // Clerk refused, so this person is still signed in: keep their
        // drafts, selected company, token and return page.
        fail();
        if (!deferClear && authProblem?.status === 403 && isMfaRequiredCode(authProblem.code)) {
          updateUser(null);
          setAuthProblem({ ...authProblem, signOutFailed: true });
        }
        throw error;
      } finally {
        clearTimeout(timeout);
      }
      finish();
      if (deferClear) clearAccount();
    })();
    // A synchronous refusal has already failed (and freed retries) by now.
    if (!settled) signOutInFlight.current = run;
    return run;
  }, [authProblem, clerkSignOut, updateUser]);

  // A page restored from the back-forward cache would come back mid-sign-out
  // with Clerk's state from before: start that page over instead. The screen
  // stays covered until the reload replaces it, so the workspace never
  // remounts and ProtectedRoute never routes to /login with a return_to.
  useEffect(() => {
    const restore = (event: PageTransitionEvent): void => {
      if (!event.persisted || (!signOutInFlight.current && signOutStatusRef.current === 'idle')) return;
      signOutInFlight.current = null;
      signOutFinished.current = false;
      signOutGeneration.current += 1;
      setSignOutStatus('reloading');
      signOutNavigation.reload();
    };
    window.addEventListener('pageshow', restore);
    return () => window.removeEventListener('pageshow', restore);
  }, []);

  // Keep token fresh
  useEffect(() => {
    if (!isSignedIn) return;

    const interval = setInterval(async () => {
      try {
        const token = await getToken();
        if (token) {
          setAuthToken(token);
        }
      } catch {
        // Clerk Core 3 throws while offline; the next tick or request retries.
      }
    }, 50000); // Refresh every 50s

    return () => clearInterval(interval);
  }, [isSignedIn, getToken]);

  return (
    <AuthContext.Provider
      value={{
        user,
        entitlements,
        entitlementsCompanyId,
        entitlementsRefreshing,
        authProblem,
        isLoading: !isLoaded || isLoading,
        isAuthenticated: !!user && isSignedIn === true,
        isAdmin: isAdminRole(user?.role),
        isSuperAdmin: user?.role === 'super_admin',
        isManager: user?.role === 'manager' || isAdminRole(user?.role),
        isAccountant: user?.role === 'accountant',
        isClient: user?.role === 'client',
        isClientViewer: user?.role === 'client' && user.client_access_level === 'viewer',
        isClerkImpersonating: Boolean(actor),
        hasCapability: (capability) => user?.capabilities.includes(capability) === true,
        signOutStatus,
        signOut,
        refreshUser,
        refreshEntitlements,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
}

export function AuthProvider({ children }: { children: React.ReactNode }) {
  if (isDevMode || practicePass) {
    return <DevAuthProvider>{children}</DevAuthProvider>;
  }
  return <ClerkAuthProvider>{children}</ClerkAuthProvider>;
}

export function useAuth() {
  const context = useContext(AuthContext);
  if (context === undefined) {
    throw new Error('useAuth must be used within an AuthProvider');
  }
  return context;
}

// For components that can also render outside the provider (embedded dialogs,
// isolated tests). Undefined there; callers must treat that as signed out.
export function useOptionalAuth() {
  return useContext(AuthContext);
}
