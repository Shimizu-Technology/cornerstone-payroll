import { useCallback } from 'react';
import { useNavigate } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';

/**
 * The one staff "Sign out" action. With Clerk, the workspace shows "Signing
 * out" and, once Clerk confirms, AuthContext clears this login's data and
 * opens /login as a fresh page: routing there in place needs the lazy sign-in
 * chunk, which a deploy removes. A refusal or timeout stays on that screen
 * with a retry (SignOutScreen). Dev mode opens no new page, so it routes to
 * /login itself.
 */
export function useSignOutToLogin(): () => Promise<void> {
  const { signOut } = useAuth();
  const navigate = useNavigate();
  return useCallback(async () => {
    try {
      await signOut({ redirectUrl: '/login', showSigningOut: true });
    } catch {
      return;
    }
    if (!import.meta.env.VITE_CLERK_PUBLISHABLE_KEY) navigate('/login', { replace: true });
  }, [navigate, signOut]);
}
