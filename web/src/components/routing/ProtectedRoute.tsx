import { useEffect, type ReactElement, type ReactNode } from 'react';
import { Navigate, useLocation } from 'react-router';
import { AccountAccessNotice } from '@/components/auth/AccountAccessNotice';
import { SignOutScreen } from '@/components/auth/SignOutScreen';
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

  if (isLoading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50">
        <div className="text-center">
          <svg className="animate-spin h-8 w-8 text-primary-600 mx-auto" viewBox="0 0 24 24">
            <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" fill="none" />
            <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" />
          </svg>
          <p className="mt-4 text-gray-500">Loading...</p>
        </div>
      </div>
    );
  }

  if (!isAuthenticated) {
    return <Navigate to={loginRedirectPath(location)} replace />;
  }

  return <>{children}</>;
}
