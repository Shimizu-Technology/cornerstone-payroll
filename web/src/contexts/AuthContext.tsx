/* eslint-disable react-refresh/only-export-components */
import { createContext, useContext, useEffect, useRef, useState, useCallback } from 'react';
import { useAuth as useClerkAuth } from '@clerk/react';
import { ApiError, authApi, isMfaRequiredCode, MFA_REQUIRED_EVENT, setAuthToken, setAuthTokenProvider } from '@/services/api';
import { clearAllDrafts } from '@/components/client-portal/messageDrafts';
import { clearClientBrandLogoCache } from '@/hooks/useClientBrandLogo';
import { resetAnalytics } from '@/lib/analytics';
import type { AuthEntitlements } from '@/services/platform-entitlements';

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
  employee_app_urls?: { company_id: number; company_name: string; url: string }[];
  tax_staff_entrance_url?: string | null;
  assigned_company_ids: number[];
  capabilities: string[];
  company_capabilities?: Record<string, string[]>;
  /** An active Tax staff grant (never in a support view): the Tax Practice workspace may open. */
  tax_staff?: boolean;
  /** Tax access and the organization's Tax Practice workspace is on, so it can open now. */
  tax_workspace_active?: boolean;
  /** Organization modules in the plan, for example org.tax_practice. */
  organization_modules?: string[];
}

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
  hasCapability: (capability: string) => boolean;
  signOut: (options?: { redirectUrl?: string; deferAccountClear?: boolean; onSignedOut?: () => void }) => Promise<void>;
  refreshUser: (options?: { skipTokenCache?: boolean }) => Promise<void>;
  /**
   * Re-read /auth/me entitlements for a newly selected client. A failure keeps
   * the signed-in user and the last summary (the API enforces every module).
   */
  refreshEntitlements?: (companyId: number) => Promise<void>;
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

function mapAuthUser({ user, roles, entitlements }: AuthResponse): User {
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
    employee_app_url: user.employee_app_url,
    employee_app_urls: user.employee_app_urls,
    tax_staff_entrance_url: user.tax_staff_entrance_url,
    assigned_company_ids: user.assigned_company_ids || [],
    capabilities: user.capabilities || [],
    company_capabilities: user.company_capabilities || {},
    tax_staff: roles?.tax_staff === true,
    tax_workspace_active: roles?.tax_staff === true && roles.tax_workspace_active === true,
    organization_modules: (entitlements && 'organization_modules' in entitlements ? entitlements.organization_modules : null) ?? [],
  };
}

// Dev mode bypass — when VITE_CLERK_PUBLISHABLE_KEY is not set
const isDevMode = !import.meta.env.VITE_CLERK_PUBLISHABLE_KEY;

/** Latest-wins entitlement refresh: an older answer never replaces a newer client's summary. */
function useEntitlementRefresh(setEntitlements: (value: AuthEntitlements | null) => void) {
  const sequence = useRef(0);
  return useCallback(async (companyId: number) => {
    const request = sequence.current + 1;
    sequence.current = request;
    try {
      const res = await authApi.me(undefined, companyId);
      if (request === sequence.current && res.user) setEntitlements(res.entitlements ?? null);
    } catch {
      // Keep the user and the previous summary; a transient failure must not sign anyone out.
    }
  }, [setEntitlements]);
}
const authEnabled = import.meta.env.VITE_AUTH_ENABLED === 'true';

function isAdminRole(role?: string) {
  return role === 'admin' || role === 'org_admin' || role === 'super_admin';
}

function DevAuthProvider({ children }: { children: React.ReactNode }) {
  const [user, setUser] = useState<User | null>(null);
  const [entitlements, setEntitlements] = useState<AuthEntitlements | null>(null);
  const refreshEntitlements = useEntitlementRefresh(setEntitlements);
  const [authProblem, setAuthProblem] = useState<AuthProblem | null>(null);
  const [isLoading, setIsLoading] = useState(!authEnabled);
  const previousUserIdRef = useRef<number | null>(null);

  const updateUser = useCallback((nextUser: User | null) => {
    const nextUserId = nextUser?.id ?? null;
    if (previousUserIdRef.current !== null && previousUserIdRef.current !== nextUserId) {
      clearClientBrandLogoCache();
    }
    previousUserIdRef.current = nextUserId;
    setUser(nextUser);
  }, []);

  useEffect(() => {
    // Dev mode does not rely on Clerk token provider.
    setAuthTokenProvider(null);
    setAuthToken(null);
  }, []);

  useEffect(() => {
    // If auth is enabled but Clerk is not configured, don't hammer /auth/me.
    // The UI should route to /login and show the missing configuration state.
    if (authEnabled) {
      return;
    }

    // In dev mode, just fetch /auth/me without a token
    authApi.me()
      .then((res) => {
        if (!res.user) throw new Error('Could not load your account');
        updateUser(mapAuthUser(res));
        setEntitlements(res.entitlements ?? null);
        setAuthProblem(null);
      })
      .catch((err) => { updateUser(null); setEntitlements(null); setAuthProblem(authProblemFrom(err)); })
      .finally(() => setIsLoading(false));
  }, [updateUser]);

  return (
    <AuthContext.Provider
      value={{
        user,
        entitlements,
        authProblem,
        isLoading,
        isAuthenticated: !!user,
        isAdmin: isAdminRole(user?.role),
        isSuperAdmin: user?.role === 'super_admin',
        isManager: user?.role === 'manager' || isAdminRole(user?.role),
        isAccountant: user?.role === 'accountant',
        isClient: user?.role === 'client',
        isClientViewer: user?.role === 'client' && user.client_access_level === 'viewer',
        hasCapability: (capability) => user?.capabilities.includes(capability) === true,
        signOut: async (options) => {
          clearAllDrafts();
          clearClientBrandLogoCache();
          authApi.logout();
          options?.onSignedOut?.();
          updateUser(null);
          setEntitlements(null);
        },
        refreshUser: async () => {
          const res = await authApi.me();
          if (!res.user) throw new Error('Could not load your account');
          updateUser(mapAuthUser(res));
          setEntitlements(res.entitlements ?? null);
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
  const { isSignedIn, isLoaded, getToken, signOut: clerkSignOut } = useClerkAuth();
  const [user, setUser] = useState<User | null>(null);
  const [entitlements, setEntitlements] = useState<AuthEntitlements | null>(null);
  const refreshEntitlements = useEntitlementRefresh(setEntitlements);
  const [authProblem, setAuthProblem] = useState<AuthProblem | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const backendUnauthorized = useRef(false);
  const previousUserIdRef = useRef<number | null>(null);

  // Clear outgoing account logo cache BEFORE publishing the incoming account
  // so child effects for the new account never run ahead of a parent effect
  // that bumps the cache epoch and discards the incoming account's fetch.
  const updateUser = useCallback((nextUser: User | null) => {
    const nextUserId = nextUser?.id ?? null;
    if (previousUserIdRef.current !== null && previousUserIdRef.current !== nextUserId) {
      clearClientBrandLogoCache();
    }
    previousUserIdRef.current = nextUserId;
    setUser(nextUser);
    if (!nextUser) setEntitlements(null);
  }, []);

  useEffect(() => {
    if (!isSignedIn) {
      setAuthTokenProvider(null);
      setAuthToken(null);
      clearClientBrandLogoCache();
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

      const res = options?.skipTokenCache ? await authApi.me(token) : await authApi.me();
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
      updateUser(mapAuthUser(res));
      setEntitlements(res.entitlements ?? null);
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
          clearClientBrandLogoCache();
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
  }, [isSignedIn, getToken, clerkSignOut, updateUser]);

  // Refresh user when Clerk auth state changes
  useEffect(() => {
    if (isLoaded) {
      refreshUser();
    }
  }, [isLoaded, isSignedIn, refreshUser]);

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
        authProblem,
        isLoading: !isLoaded || isLoading,
        isAuthenticated: !!user && isSignedIn === true,
        isAdmin: isAdminRole(user?.role),
        isSuperAdmin: user?.role === 'super_admin',
        isManager: user?.role === 'manager' || isAdminRole(user?.role),
        isAccountant: user?.role === 'accountant',
        isClient: user?.role === 'client',
        isClientViewer: user?.role === 'client' && user.client_access_level === 'viewer',
        hasCapability: (capability) => user?.capabilities.includes(capability) === true,
        signOut: async (options) => {
          const clearAccount = () => {
            updateUser(null);
            setAuthProblem(null);
          };
          const deferClear = Boolean(options?.redirectUrl || options?.deferAccountClear);
          // Keeping the user until Clerk confirms sign-out keeps the screen
          // mounted so it can report a failed attempt or complete an isolated handoff.
          if (!deferClear) clearAccount();
          clearAllDrafts();
          clearClientBrandLogoCache();
          resetAnalytics();
          authApi.logout();
          try {
            await clerkSignOut(options?.redirectUrl ? { redirectUrl: options.redirectUrl } : undefined);
            options?.onSignedOut?.();
            if (deferClear) clearAccount();
          } catch (error) {
            if (!deferClear && authProblem?.status === 403 && isMfaRequiredCode(authProblem.code)) {
              updateUser(null);
              setAuthProblem({ ...authProblem, signOutFailed: true });
            }
            throw error;
          }
        },
        refreshUser,
        refreshEntitlements,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
}

export function AuthProvider({ children }: { children: React.ReactNode }) {
  if (isDevMode) {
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
