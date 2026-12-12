import { useEffect, type ReactElement, type ReactNode } from 'react';
import { Navigate, useLocation } from 'react-router';
import { AccountAccessNotice } from '@/components/auth/AccountAccessNotice';
import { SignOutScreen } from '@/components/auth/SignOutScreen';
import { AppShellLoader } from '@/components/routing/PageLoader';
import { useAuth } from '@/contexts/AuthContext';
import { clearStoredAuthReturnPath, loginRedirectPath } from '@/lib/auth-return-url';
import { isMfaRequiredCode } from '@/services/api';

// Environment flag to bypass auth in development
const AUTH_ENABLED = import.meta.env.VITE_AUTH_ENABLED === 'true';

// Protected route wrapper
export function ProtectedRoute({ children }: { children: ReactNode }): ReactElement {
  const { isAuthenticated, isLoading, user, authProblem, signOutStatus } = useAuth();
  const location = useLocation();
  const mfaBlocked = authProblem?.status === 403 && isMfaRequiredCode(authProblem.code);

  useEffect(() => {
    if (isAuthenticated && !mfaBlocked) {
      clearStoredAuthReturnPath();
    }
  }, [isAuthenticated, mfaBlocked]);

  // While Clerk signs out it can report signed out before the page changes.
  // Routing to /login here would load the lazy sign-in page in place and
  // remember this page for whoever signs in next.
  if (signOutStatus && signOutStatus !== 'idle') {
    return <SignOutScreen status={signOutStatus} />;
  }

  if (mfaBlocked) {
    return <Navigate to={loginRedirectPath(location)} replace />;
  }

  // Skip auth check if disabled. A refused account still gets an explanation
  // instead of an empty staff-style workspace.
  if (!AUTH_ENABLED) {
    if (!isLoading && !user && authProblem) {
      return (
        <div className="flex min-h-screen items-center justify-center bg-gray-50 px-4 py-12">
          <AccountAccessNotice className="w-full max-w-lg" problem={authProblem} onRetry={() => window.location.reload()} />
        </div>
      );
    }
    return <>{children}</>;
  }

  if (isLoading) return <AppShellLoader />;

  if (!isAuthenticated) {
    return <Navigate to={loginRedirectPath(location)} replace />;
  }

  return <>{children}</>;
}
