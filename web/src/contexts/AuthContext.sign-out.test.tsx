// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { useEffect, type ReactElement } from 'react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi, type MockInstance } from 'vitest';
import { hasDraft, writeDraft } from '@/components/client-portal/messageDrafts';
import { readStoredAuthReturnPath, rememberAuthReturnPath } from '@/lib/auth-return-url';
import { takeEarlyCompanyList } from '@/lib/company-list-bootstrap';
import { ApiError, authApi, companiesApi, type CompanyListResponse } from '@/services/api';

type SignOutCallback = () => void | Promise<unknown>;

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

// Error reports still waiting for Sentry to load must not outlive the session.
const sentry = vi.hoisted(() => ({ clear: vi.fn() }));
vi.mock('@/lib/sentry', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/sentry')>()),
  clearPendingSentryReports: sentry.clear,
}));

// The firm contact a client reads (who to call) belongs to the account too.
const firmContact = vi.hoisted(() => ({ reset: vi.fn() }));
vi.mock('@/hooks/useFirmContact', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/hooks/useFirmContact')>()),
  resetFirmContactCache: firmContact.reset,
}));

/** clerk-js: ends the session, then runs the callback in place of its own page change. */
const confirmSignOut = async (callback: SignOutCallback): Promise<void> => {
  clerk.set({ isLoaded: false, isSignedIn: undefined });
  await callback();
};

beforeEach(() => {
  sentry.clear.mockReset();
  firmContact.reset.mockReset();
  clerk.set({ isLoaded: true, isSignedIn: true });
  clerk.getToken.mockReset().mockResolvedValue('synthetic-token');
  clerk.signOut.mockReset();
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  vi.stubEnv('VITE_AUTH_ENABLED', 'true');
  // The client list starts beside /auth/me; nothing here may reach the network.
  vi.spyOn(companiesApi, 'list').mockResolvedValue({ companies: [], current_company_id: 1 } as unknown as CompanyListResponse);
  vi.stubGlobal('fetch', vi.fn(async () => Response.json({})));
  vi.spyOn(authApi, 'me').mockResolvedValue({
    user: { id: 1, name: 'Payroll User', email: 'payroll@example.test', role: 'admin', organization_id: 1, company_id: 1, company_name: 'Payroll QA', home_company_id: 1, assigned_company_ids: [1], capabilities: [] },
  });
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

/** Stands in for Login: it remembers return_to, as the real page does. */
function LoginPage(): ReactElement {
  const { search } = useLocation();
  useEffect(() => { rememberAuthReturnPath(new URLSearchParams(search).get('return_to')); }, [search]);
  return <p>Login page</p>;
}

// Imported after the env stubs: AuthContext picks Clerk or dev mode on load.
interface WorkspaceSpies {
  assign: MockInstance<(url: string) => void>;
  reload: MockInstance<() => void>;
  logout: MockInstance<typeof authApi.logout>;
}

async function renderWorkspace(): Promise<WorkspaceSpies> {
  const auth = await import('./AuthContext');
  const { ProtectedRoute } = await import('@/components/routing/ProtectedRoute');
  const { useSignOutToLogin } = await import('@/hooks/useSignOutToLogin');
  const assign = vi.spyOn(auth.signOutNavigation, 'assign').mockImplementation(() => {});
  const reload = vi.spyOn(auth.signOutNavigation, 'reload').mockImplementation(() => {});
  // A return page left from before sign-in, which ProtectedRoute clears once the account loads.
  rememberAuthReturnPath('/app/reports');
  function Workspace(): ReactElement {
    const signOutToLogin = useSignOutToLogin();
    return (
      <>
        <button type="button" onClick={() => { void signOutToLogin(); }}>Log out</button>
        <button type="button" onClick={() => { void signOutToLogin(); void signOutToLogin(); }}>Log out twice</button>
      </>
    );
  }
  function Account(): ReactElement {
    const { user } = auth.useAuth();
    return <output data-testid="account">{user?.name ?? 'signed out'}</output>;
  }
  render(
    <MemoryRouter initialEntries={['/app/employees']}>
      <auth.AuthProvider>
        <Account />
        <Routes>
          <Route path="/login" element={<LoginPage />} />
          <Route path="/app/employees" element={<ProtectedRoute><Workspace /></ProtectedRoute>} />
        </Routes>
      </auth.AuthProvider>
    </MemoryRouter>,
  );
  await screen.findByRole('button', { name: 'Log out' });
  // ProtectedRoute clears it in an effect that can run after the button shows; wait for that,
  // so a page stored now is this tab's own, made after sign-in, and nothing clears it later.
  await waitFor(() => expect(readStoredAuthReturnPath()).toBeNull());
  rememberAuthReturnPath('/app/payroll');
  expect(readStoredAuthReturnPath()).toBe('/app/payroll');
  return { assign, reload, logout: vi.spyOn(authApi, 'logout') };
}

it('shows Signing out instead of routing to /login when Clerk reports signed out before the page changes', async () => {
  clerk.signOut.mockImplementation(() => {
    clerk.set({ isSignedIn: false });
    return new Promise(() => {});
  });
  const { assign } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  expect(await screen.findByText('Signing out…')).toBeTruthy();
  await waitFor(() => expect(screen.getByTestId('account').textContent).toBe('signed out'));
  expect(screen.queryByText('Login page')).toBeNull();
  // No return_to for this page was remembered for the next person.
  expect(readStoredAuthReturnPath()).toBe('/app/payroll');
  expect(assign).not.toHaveBeenCalled();
});

it('drops the sign-in client list with the other caches when Clerk confirms', async () => {
  clerk.signOut.mockImplementation(confirmSignOut);
  const { assign } = await renderWorkspace();
  expect(companiesApi.list).toHaveBeenCalledOnce();
  // Confirmed for user 1 and never taken (no CompanyProvider here). It must be
  // gone by the time the page changes, like every other per-account cache.
  const listAtNavigation: unknown[] = [];
  assign.mockImplementation(() => { listAtNavigation.push(takeEarlyCompanyList(1)); });

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  await waitFor(() => expect(assign).toHaveBeenCalledTimes(1));
  expect(listAtNavigation).toEqual([null]);
  expect(fetch).not.toHaveBeenCalled();
});

it('clears everything, then opens /login itself, once Clerk confirms', async () => {
  writeDraft('thread:7', { subject: '', body: 'Unsent reply', attachments: [] });
  clerk.signOut.mockImplementation(confirmSignOut);
  const { assign, logout } = await renderWorkspace();
  const seenAtNavigation: unknown[] = [];
  assign.mockImplementation((url) => {
    seenAtNavigation.push(url, hasDraft('thread:7'), readStoredAuthReturnPath(), logout.mock.calls.length, sentry.clear.mock.calls.length > 0,
      firmContact.reset.mock.calls.length > 0);
  });

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  await waitFor(() => expect(assign).toHaveBeenCalledTimes(1));
  expect(seenAtNavigation).toEqual(['/login', false, null, 1, true, true]);
  expect(clerk.signOut).toHaveBeenCalledExactlyOnceWith(expect.any(Function));
  expect(screen.queryByText('Login page')).toBeNull();
});

it('still clears and opens /login once when Clerk resolves without ending a session', async () => {
  writeDraft('thread:7', { subject: '', body: 'Unsent reply', attachments: [] });
  // clerk-js returns early when this tab has no session left (signed out elsewhere).
  clerk.signOut.mockResolvedValue(undefined);
  const { assign, logout } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  await waitFor(() => expect(assign).toHaveBeenCalledExactlyOnceWith('/login'));
  expect(logout).toHaveBeenCalledTimes(1);
  expect(hasDraft('thread:7')).toBe(false);
  expect(readStoredAuthReturnPath()).toBeNull();
});

it('keeps the person signed in with their drafts, company and return page when Clerk refuses, and retries', async () => {
  writeDraft('thread:7', { subject: '', body: 'Unsent reply', attachments: [] });
  // A refused sign-out leaves Clerk's session unloaded, as clerk-js does.
  clerk.signOut.mockImplementationOnce(async () => {
    clerk.set({ isLoaded: false, isSignedIn: undefined });
    throw new Error('Synthetic sign-out failure');
  });
  const { assign, logout } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));

  expect((await screen.findByRole('alert')).textContent).toContain('We couldn’t sign you out.');
  expect(screen.getByRole('button', { name: 'Reload page' })).toBeTruthy();
  expect(screen.getByTestId('account').textContent).toBe('Payroll User');
  expect(logout).not.toHaveBeenCalled();
  expect(hasDraft('thread:7')).toBe(true);
  expect(sentry.clear).not.toHaveBeenCalled();
  expect(readStoredAuthReturnPath()).toBe('/app/payroll');
  expect(assign).not.toHaveBeenCalled();
  expect(screen.queryByText('Login page')).toBeNull();

  clerk.signOut.mockImplementationOnce(confirmSignOut);
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));

  await waitFor(() => expect(assign).toHaveBeenCalledExactlyOnceWith('/login'));
  expect(logout).toHaveBeenCalledTimes(1);
  expect(hasDraft('thread:7')).toBe(false);
  expect(sentry.clear).toHaveBeenCalled();
});

it('drops error reports waiting for Sentry when the API rejects the session and signs it out', async () => {
  vi.spyOn(authApi, 'me').mockRejectedValue(new ApiError('Session expired', 401));
  clerk.signOut.mockResolvedValue(undefined);
  const auth = await import('./AuthContext');
  render(<MemoryRouter><auth.AuthProvider><p>App</p></auth.AuthProvider></MemoryRouter>);

  await waitFor(() => expect(clerk.signOut).toHaveBeenCalled());
  expect(sentry.clear).toHaveBeenCalled();
});

it('reports a sign-out Clerk never answers as failed, with a retry', async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true });
  const { SIGN_OUT_TIMEOUT_MS } = await import('./AuthContext');
  clerk.signOut.mockImplementationOnce(() => new Promise(() => {}));
  const { assign, logout } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
  expect(await screen.findByText('Signing out…')).toBeTruthy();

  act(() => { vi.advanceTimersByTime(SIGN_OUT_TIMEOUT_MS); });

  expect((await screen.findByRole('alert')).textContent).toContain('We couldn’t sign you out.');
  expect(logout).not.toHaveBeenCalled();
  expect(assign).not.toHaveBeenCalled();

  clerk.signOut.mockImplementationOnce(confirmSignOut);
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  await waitFor(() => expect(assign).toHaveBeenCalledExactlyOnceWith('/login'));
  expect(clerk.signOut).toHaveBeenCalledTimes(2);
});

it('keeps the screen covered while a back-forward cache restore reloads the page', async () => {
  let lateFinish: SignOutCallback | undefined;
  // Clerk has ended the session but its page change never landed.
  clerk.signOut.mockImplementationOnce((callback: SignOutCallback) => {
    lateFinish = callback;
    clerk.set({ isSignedIn: false });
    return new Promise(() => {});
  });
  const { assign, reload } = await renderWorkspace();
  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
  expect(await screen.findByText('Signing out…')).toBeTruthy();

  // A fresh visit (not from the cache) changes nothing.
  act(() => { window.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: false })); });
  expect(reload).not.toHaveBeenCalled();

  act(() => { window.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true })); });

  expect(reload).toHaveBeenCalledTimes(1);
  expect(screen.getByText('Loading…')).toBeTruthy();
  // Neither the workspace nor /login renders before the reload lands, so no
  // return_to for this page is remembered for the next person.
  expect(screen.queryByRole('button', { name: 'Log out' })).toBeNull();
  expect(screen.queryByText('Login page')).toBeNull();
  expect(readStoredAuthReturnPath()).toBe('/app/payroll');

  // The attempt from before the restore can no longer open a page.
  await act(async () => { await lateFinish?.(); });
  expect(assign).not.toHaveBeenCalled();
});

it('opens the next page once when a timed-out attempt finishes after Try again', async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true });
  const { SIGN_OUT_TIMEOUT_MS } = await import('./AuthContext');
  const callbacks: SignOutCallback[] = [];
  clerk.signOut.mockImplementation((callback: SignOutCallback) => {
    callbacks.push(callback);
    return new Promise(() => {});
  });
  const { assign, logout } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
  act(() => { vi.advanceTimersByTime(SIGN_OUT_TIMEOUT_MS); });
  fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
  expect(clerk.signOut).toHaveBeenCalledTimes(2);

  // Clerk finishes the first, timed-out attempt after all.
  await act(async () => { await callbacks[0](); });
  expect(assign).toHaveBeenCalledExactlyOnceWith('/login');
  expect(screen.getByText('Signing out…')).toBeTruthy();

  // The retry's own finish and timeout change nothing while the page leaves.
  await act(async () => { await callbacks[1](); });
  act(() => { vi.advanceTimersByTime(SIGN_OUT_TIMEOUT_MS); });
  expect(assign).toHaveBeenCalledTimes(1);
  expect(logout).toHaveBeenCalledTimes(1);
  expect(screen.queryByRole('alert')).toBeNull();
  expect(screen.getByText('Signing out…')).toBeTruthy();
});

it('replaces the failure screen when the timed-out attempt finishes after all', async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true });
  const { SIGN_OUT_TIMEOUT_MS } = await import('./AuthContext');
  let lateFinish: SignOutCallback | undefined;
  clerk.signOut.mockImplementationOnce((callback: SignOutCallback) => {
    lateFinish = callback;
    return new Promise(() => {});
  });
  const { assign } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
  act(() => { vi.advanceTimersByTime(SIGN_OUT_TIMEOUT_MS); });
  expect((await screen.findByRole('alert')).textContent).toContain('We couldn’t sign you out.');

  await act(async () => { await lateFinish?.(); });

  expect(assign).toHaveBeenCalledExactlyOnceWith('/login');
  expect(screen.queryByRole('alert')).toBeNull();
  expect(screen.getByText('Signing out…')).toBeTruthy();
  // Try again can't start another sign-out while this page leaves.
  expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
});

it('still retries after Clerk refuses synchronously', async () => {
  clerk.signOut.mockImplementationOnce(() => { throw new Error('Synthetic synchronous refusal'); });
  const { assign } = await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
  expect((await screen.findByRole('alert')).textContent).toContain('We couldn’t sign you out.');

  clerk.signOut.mockImplementationOnce(confirmSignOut);
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));

  await waitFor(() => expect(assign).toHaveBeenCalledExactlyOnceWith('/login'));
  expect(clerk.signOut).toHaveBeenCalledTimes(2);
});

it('runs one Clerk sign-out for a double click', async () => {
  clerk.signOut.mockImplementation(() => new Promise(() => {}));
  await renderWorkspace();

  fireEvent.click(screen.getByRole('button', { name: 'Log out twice' }));

  expect(await screen.findByText('Signing out…')).toBeTruthy();
  expect(clerk.signOut).toHaveBeenCalledTimes(1);
});
