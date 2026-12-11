import { useCallback } from 'react';
import { useNavigate } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';

/**
 * The one staff "Sign out" action. With Clerk, the workspace shows "Signing
 * out" and Clerk opens /login as a fresh page: routing there in place needs
 * the lazy sign-in chunk, which a deploy removes. A refusal stays on that
 * screen with a retry (SignOutScreen). Dev mode has no Clerk page change, so
 * it routes to /login itself.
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
