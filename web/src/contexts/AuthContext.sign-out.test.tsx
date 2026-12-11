// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { useEffect } from 'react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { hasDraft, writeDraft } from '@/components/client-portal/messageDrafts';
import { readStoredAuthReturnPath, rememberAuthReturnPath } from '@/lib/auth-return-url';
import { authApi } from '@/services/api';

// Clerk's auth state as a small store, so a test can flip it mid-sign-out.
const clerk = vi.hoisted(() => {
  let state: { isLoaded: boolean; isSignedIn: boolean | undefined } = { isLoaded: true, isSignedIn: true };
  const listeners = new Set<() => void>();
  return {
    getToken: vi.fn(),
    signOut: vi.fn(),
    get: () => state,
    set(next: Partial<typeof state>) {
      state = { ...state, ...next };
      listeners.forEach((listener) => listener());
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => { listeners.delete(listener); };
    },
  };
});
vi.mock('@clerk/react', async () => {
  const { useSyncExternalStore } = await import('react');
  return {
    useAuth: () => ({ ...useSyncExternalStore(clerk.subscribe, clerk.get), getToken: clerk.getToken, signOut: clerk.signOut }),
  };
});

beforeEach(() => {
  clerk.set({ isLoaded: true, isSignedIn: true });
  clerk.getToken.mockReset().mockResolvedValue('synthetic-token');
  clerk.signOut.mockReset();
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  vi.stubEnv('VITE_AUTH_ENABLED', 'true');
  vi.spyOn(authApi, 'me').mockResolvedValue({
    user: { id: 1, name: 'Payroll User', email: 'payroll@example.test', role: 'admin', organization_id: 1, company_id: 1, company_name: 'Payroll QA', home_company_id: 1, assigned_company_ids: [1], capabilities: [] },
  });
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

/** Stands in for Login: it remembers return_to, as the real page does. */
function LoginPage() {
  const { search } = useLocation();
  useEffect(() => { rememberAuthReturnPath(new URLSearchParams(search).get('return_to')); }, [search]);
  return <p>Login page</p>;
}

// Imported after the env stubs: AuthContext picks Clerk or dev mode on load.
async function renderWorkspace() {
  const { AuthProvider, useAuth } = await import('./AuthContext');
  const { ProtectedRoute } = await import('@/components/routing/ProtectedRoute');
  const { useSignOutToLogin } = await import('@/hooks/useSignOutToLogin');
  function Workspace() {
    const signOutToLogin = useSignOutToLogin();
    return <button type="button" onClick={() => { void signOutToLogin(); }}>Log out</button>;
  }
  function Account() {
    const { user } = useAuth();
    return <output data-testid="account">{user?.name ?? 'signed out'}</output>;
  }
  function Path() { return <output data-testid="path">{useLocation().pathname}</output>; }
  render(
    <MemoryRouter initialEntries={['/app/employees']}>
      <AuthProvider>
        <Account />
        <Path />
        <Routes>
          <Route path="/login" element={<LoginPage />} />
          <Route path="/app/employees" element={<ProtectedRoute><Workspace /></ProtectedRoute>} />
        </Routes>
      </AuthProvider>
    </MemoryRouter>,
  );
  await screen.findByRole('button', { name: 'Log out' });
}

it('shows Signing out instead of routing to /login when Clerk reports signed out before the page changes', async () => {
  rememberAuthReturnPath('/app/payroll');
  // Clerk ends the session, then its page change is still on the way.
  clerk.signOut.mockImplementation(() => {
    clerk.set({ isSignedIn: false });
    return new Promise(() => {});
  });
  await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  expect(await screen.findByText('Signing out…')).toBeTruthy();
  await waitFor(() => expect(screen.getByTestId('account').textContent).toBe('signed out'));
  expect(clerk.signOut).toHaveBeenCalledExactlyOnceWith({ redirectUrl: '/login' });
  expect(screen.queryByText('Login page')).toBeNull();
  expect(screen.getByTestId('path').textContent).toBe('/app/employees');
  // Neither the earlier nor this page is kept for the next person to sign in.
  expect(readStoredAuthReturnPath()).toBeNull();
});

it('keeps the person signed in with their drafts and company when Clerk refuses, and retries', async () => {
  const logout = vi.spyOn(authApi, 'logout');
  writeDraft('thread:7', { subject: '', body: 'Unsent reply', attachments: [] });
  // A refused sign-out leaves Clerk's session unloaded, as clerk-js does.
  clerk.signOut.mockImplementationOnce(async () => {
    clerk.set({ isLoaded: false, isSignedIn: undefined });
    throw new Error('Synthetic sign-out failure');
  });
  await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  expect((await screen.findByRole('alert')).textContent).toContain('We couldn’t sign you out.');
  expect(screen.getByTestId('account').textContent).toBe('Payroll User');
  expect(logout).not.toHaveBeenCalled();
  expect(hasDraft('thread:7')).toBe(true);
  expect(screen.queryByText('Login page')).toBeNull();

  clerk.signOut.mockImplementationOnce(() => new Promise<void>((resolve) => { resolve(); }));
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));

  await waitFor(() => expect(logout).toHaveBeenCalledTimes(1));
  expect(hasDraft('thread:7')).toBe(false);
  expect(screen.getByText('Signing out…')).toBeTruthy();
  expect(screen.queryByText('Login page')).toBeNull();
});
