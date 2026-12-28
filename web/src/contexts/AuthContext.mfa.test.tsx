// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import type { ReactNode } from 'react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ClerkRuntimeError } from '@clerk/react/errors';
import { apiClient, ApiError, authApi, setAuthTokenProvider } from '@/services/api';

const clerk = vi.hoisted(() => ({
  getToken: vi.fn<(options?: { skipCache: boolean }) => Promise<string>>(),
  isSignedIn: true,
  signOut: vi.fn().mockResolvedValue(undefined),
  openUserProfile: vi.fn(),
  sessionReload: vi.fn().mockResolvedValue(undefined),
  // Clerk's "verify it's you" prompt: resolves when finished, rejects when closed.
  reverify: vi.fn<(level: unknown) => Promise<void>>(),
  user: { twoFactorEnabled: false } as { twoFactorEnabled: boolean },
}));
vi.mock('@clerk/react', () => ({
  useAuth: () => ({ isSignedIn: clerk.isSignedIn, isLoaded: true, getToken: clerk.getToken, signOut: clerk.signOut }),
  useClerk: () => ({ openUserProfile: clerk.openUserProfile, session: { reload: clerk.sessionReload } }),
  useUser: () => ({ user: clerk.user }),
  // Like Clerk's hook: a reverification hint opens the prompt, then the fetcher runs again.
  useReverification: <Args extends unknown[]>(fetcher: (...args: Args) => Promise<unknown>) => async (...args: Args) => {
    const first = await fetcher(...args) as { clerk_error?: { reason?: string; metadata?: { reverification?: { level?: string } } } };
    if (first?.clerk_error?.reason !== 'reverification-error') return first;
    await clerk.reverify(first.clerk_error.metadata?.reverification?.level);
    return fetcher(...args);
  },
  SignIn: () => <div data-testid="clerk-sign-in" />,
  Show: ({ when, children }: { when: string; children: ReactNode }) => (when === 'signed-out' && !clerk.isSignedIn ? children : null),
}));

function jwt(claims: Record<string, unknown>): string {
  const part = (value: unknown) => btoa(JSON.stringify(value)).replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
  return `${part({ alg: 'RS256' })}.${part(claims)}.signature`;
}
const unverifiedToken = jwt({ sid: 'sess_synthetic', two_factor_enabled: true, fva: [2880, -1] });
const verifiedToken = jwt({ sid: 'sess_synthetic', two_factor_enabled: true, fva: [2880, 0] });
const unenrolledToken = jwt({ sid: 'sess_synthetic', two_factor_enabled: false, fva: [0, -1] });
// The client list starts beside /auth/me (company-list-bootstrap). These
// tests follow /auth/me, so the list read gets its own empty answer.
function stubAuthMeFetch(fetch: (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>) {
  vi.stubGlobal('fetch', (input: RequestInfo | URL, init?: RequestInit) => (
    new URL(String(input)).pathname.endsWith('/companies')
      ? Promise.resolve(Response.json({ companies: [], current_company_id: null }))
      : fetch(input, init)
  ));
}
const cancelled = () => new ClerkRuntimeError('User cancelled attempted verification', { code: 'reverification_cancelled' });

const account = {
  user: {
    id: 1, name: 'Payroll User', email: 'payroll@example.test', role: 'admin', organization_id: 1,
    company_id: 1, company_name: 'Payroll QA', home_company_id: 1, assigned_company_ids: [1], capabilities: [],
  },
};
// The /auth/me bootstrap for each MFA denial, as the API sends it.
const mfaSetup = {
  mfa_required: true, mfa_verified: false, code: 'mfa_enrollment_required', error: 'Set up two-step sign-in before accessing payroll.',
} as const;
const mfaSignIn = {
  mfa_required: true, mfa_verified: false, code: 'mfa_required', error: 'Multi-factor authentication is required before accessing payroll.',
} as const;
const setupTitle = 'Add your phone to keep payroll secure.';
const verifyTitle = 'One more step to keep payroll secure.';
const troubleLink = 'Having trouble? Sign out and start over';

beforeEach(() => {
  clerk.isSignedIn = true;
  clerk.getToken.mockReset().mockImplementation(async (options) => options?.skipCache ? 'fresh-token' : 'cached-token');
  clerk.sessionReload.mockReset().mockResolvedValue(undefined);
  clerk.reverify.mockReset().mockRejectedValue(cancelled());
  clerk.user = { twoFactorEnabled: false };
  document.querySelectorAll('.cl-modalBackdrop').forEach((node) => node.remove());
});

afterEach(() => {
  cleanup();
  setAuthTokenProvider(null);
  vi.restoreAllMocks();
  vi.clearAllMocks();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

async function renderLogin() {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  const { AuthProvider } = await import('./AuthContext');
  const { Login } = await import('@/pages/Login');
  const ui = () => (
    <MemoryRouter initialEntries={['/login']}>
      <AuthProvider>
        <Routes>
          <Route path="/login" element={<Login />} />
          <Route path="/app" element={<h1>Payroll workspace</h1>} />
        </Routes>
      </AuthProvider>
    </MemoryRouter>
  );
  const { rerender } = render(ui());
  return () => rerender(ui());
}

it('opens the verify step by itself for an enrolled sign-in, then opens payroll with a fresh token', async () => {
  clerk.getToken.mockImplementation(async (options) => options?.skipCache ? verifiedToken : unverifiedToken);
  clerk.reverify.mockResolvedValue(undefined);
  const fetch = vi.fn<typeof globalThis.fetch>()
    .mockResolvedValueOnce(Response.json(mfaSignIn))
    .mockResolvedValueOnce(Response.json({ ...account, mfa_required: true, mfa_verified: true }));
  stubAuthMeFetch(fetch);
  await renderLogin();

  expect(await screen.findByRole('heading', { name: 'Payroll workspace' }, { timeout: 5000 })).toBeTruthy();
  expect(clerk.reverify).toHaveBeenCalledExactlyOnceWith('second_factor');
  expect(clerk.sessionReload).toHaveBeenCalled();
  expect(fetch).toHaveBeenCalledTimes(2);
  expect(fetch.mock.calls.map(([, init]) => new Headers(init?.headers).get('Authorization')))
    .toEqual([`Bearer ${unverifiedToken}`, `Bearer ${verifiedToken}`]);
  expect(clerk.signOut).not.toHaveBeenCalled();
});

it('leaves one Verify now button when the prompt is closed, and asks the API nothing until it finishes', async () => {
  clerk.getToken.mockImplementation(async (options) => options?.skipCache ? verifiedToken : unverifiedToken);
  const fetch = vi.fn<typeof globalThis.fetch>()
    .mockResolvedValueOnce(Response.json(mfaSignIn))
    .mockResolvedValueOnce(Response.json({ ...account, mfa_required: true, mfa_verified: true }));
  stubAuthMeFetch(fetch);
  await renderLogin();

  expect(await screen.findByRole('heading', { name: verifyTitle }, { timeout: 5000 })).toBeTruthy();
  await waitFor(() => expect((screen.getByRole('button', { name: 'Verify now' }) as HTMLButtonElement).disabled).toBe(false));
  expect(clerk.reverify).toHaveBeenCalledTimes(1);
  expect(screen.getByRole('status').textContent).toBe('Tap Verify now to finish signing in.');
  expect(screen.getAllByRole('button').map((button) => button.textContent)).toEqual(['Verify now', troubleLink]);
  expect(screen.queryByText(/Check verification/i)).toBeNull();
  expect(fetch).toHaveBeenCalledTimes(1);

  clerk.reverify.mockResolvedValueOnce(undefined);
  fireEvent.click(screen.getByRole('button', { name: 'Verify now' }));
  expect(await screen.findByRole('heading', { name: 'Payroll workspace' }, { timeout: 5000 })).toBeTruthy();
  expect(clerk.reverify).toHaveBeenCalledTimes(2);
  expect(fetch).toHaveBeenCalledTimes(2);
});

it('says so in one line, without asking the API, when the prompt ends but the second step does not show', async () => {
  clerk.getToken.mockResolvedValue(unverifiedToken);
  clerk.reverify.mockResolvedValue(undefined);
  const fetch = vi.fn<typeof globalThis.fetch>().mockResolvedValue(Response.json(mfaSignIn));
  stubAuthMeFetch(fetch);
  await renderLogin();

  await waitFor(() => expect(screen.getByRole('status').textContent).toMatch(/didn.t finish signing in/));
  expect(screen.getByRole('heading', { name: verifyTitle })).toBeTruthy();
  expect(fetch).toHaveBeenCalledTimes(1);
  // Fresh tokens were tried a few times while Clerk caught up.
  expect(clerk.getToken.mock.calls.filter(([options]) => options?.skipCache)).toHaveLength(3);
});

it('says so in one line when the API still refuses after the prompt finished', async () => {
  clerk.getToken.mockImplementation(async (options) => options?.skipCache ? verifiedToken : unverifiedToken);
  clerk.reverify.mockResolvedValue(undefined);
  const fetch = vi.fn<typeof globalThis.fetch>(async () => Response.json(mfaSignIn));
  stubAuthMeFetch(fetch);
  await renderLogin();

  await waitFor(() => expect(screen.getByRole('status').textContent).toMatch(/didn.t finish signing in/), { timeout: 3000 });
  expect(fetch).toHaveBeenCalledTimes(2);
  expect(screen.getByRole('button', { name: 'Verify now' })).toBeTruthy();
});

it('keeps sign-out as the fallback on the verify step', async () => {
  vi.spyOn(authApi, 'me').mockRejectedValue(
    new ApiError('Multi-factor authentication is required before accessing payroll.', 403, undefined, { code: 'mfa_required' }),
  );
  await renderLogin();

  expect(await screen.findByRole('heading', { name: verifyTitle }, { timeout: 5000 })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Set up now' })).toBeNull();
  await waitFor(() => expect((screen.getByRole('button', { name: troubleLink }) as HTMLButtonElement).disabled).toBe(false));
  expect(clerk.signOut).not.toHaveBeenCalled();

  fireEvent.click(screen.getByRole('button', { name: troubleLink }));
  expect(clerk.signOut).toHaveBeenCalledTimes(1);
});

it('shows short setup steps, keeps them while account settings are open, then verifies by itself once they close', async () => {
  clerk.getToken.mockImplementation(async (options) => options?.skipCache ? verifiedToken : unenrolledToken);
  clerk.reverify.mockResolvedValue(undefined);
  const fetch = vi.fn<typeof globalThis.fetch>()
    .mockResolvedValueOnce(Response.json(mfaSetup))
    .mockResolvedValueOnce(Response.json({ ...account, mfa_required: true, mfa_verified: true }));
  stubAuthMeFetch(fetch);
  const rerender = await renderLogin();

  expect(await screen.findByRole('heading', { name: setupTitle })).toBeTruthy();
  expect(screen.getAllByRole('listitem').map((item) => item.textContent)).toEqual([
    'Tap Set up now and add your mobile number. Enter the first code we text you to confirm it’s yours.',
    'Copy or print your backup codes, and keep them somewhere safe.',
    'Tap Finish and close the window. Enter the second code we text you to finish signing in.',
  ]);
  expect(screen.getByText(/ask your Cornerstone administrator/i)).toBeTruthy();
  expect(screen.getAllByRole('button').map((button) => button.textContent)).toEqual(['Set up now', troubleLink]);
  expect(screen.queryByTestId('clerk-sign-in')).toBeNull();

  // Account settings open on Security, over the page; the phone gets added inside them.
  const modal = document.createElement('div');
  modal.className = 'cl-modalBackdrop';
  fireEvent.click(screen.getByRole('button', { name: 'Set up now' }));
  expect(clerk.openUserProfile).toHaveBeenCalledExactlyOnceWith({ __experimental_startPath: '/security' });
  await act(async () => { document.body.appendChild(modal); });
  clerk.user = { twoFactorEnabled: true };
  rerender();

  // Still the setup steps behind the open window, and no prompt over the backup codes.
  expect(screen.getByRole('heading', { name: setupTitle })).toBeTruthy();
  expect(clerk.reverify).not.toHaveBeenCalled();

  await act(async () => { modal.remove(); });
  expect(await screen.findByRole('heading', { name: 'Payroll workspace' }, { timeout: 5000 })).toBeTruthy();
  expect(clerk.reverify).toHaveBeenCalledExactlyOnceWith('second_factor');
  expect(fetch).toHaveBeenCalledTimes(2);
  expect(clerk.signOut).not.toHaveBeenCalled();
});

it('waits for account settings already open when the setup screen appears', async () => {
  clerk.user = { twoFactorEnabled: true };
  clerk.getToken.mockImplementation(async (options) => options?.skipCache ? verifiedToken : unenrolledToken);
  const modal = document.createElement('div');
  modal.className = 'cl-modalBackdrop';
  document.body.appendChild(modal);
  stubAuthMeFetch(vi.fn<typeof globalThis.fetch>().mockResolvedValue(Response.json(mfaSetup)));
  await renderLogin();

  expect(await screen.findByRole('heading', { name: setupTitle })).toBeTruthy();
  expect(clerk.reverify).not.toHaveBeenCalled();

  await act(async () => { modal.remove(); });
  expect(await screen.findByRole('heading', { name: verifyTitle }, { timeout: 5000 })).toBeTruthy();
  await waitFor(() => expect(clerk.reverify).toHaveBeenCalledTimes(1));
  expect(screen.getByRole('status').textContent).toBe('Last step: enter the second code we text you.');
});

it('does not open the verify step while the fresh token still shows no phone set up', async () => {
  clerk.user = { twoFactorEnabled: true };
  clerk.getToken.mockResolvedValue(unenrolledToken);
  const fetch = vi.fn<typeof globalThis.fetch>().mockResolvedValue(Response.json(mfaSetup));
  stubAuthMeFetch(fetch);
  await renderLogin();

  await waitFor(() => expect(screen.getByRole('status').textContent).toMatch(/still being set up/), { timeout: 5000 });
  expect(clerk.getToken.mock.calls.filter(([options]) => options?.skipCache)).toHaveLength(3);
  expect(clerk.reverify).not.toHaveBeenCalled();
  expect(fetch).toHaveBeenCalledTimes(1);
});

it('keeps the MFA prompt available when Clerk sign-out fails', async () => {
  clerk.signOut.mockRejectedValueOnce(new Error('Synthetic sign-out failure'));
  vi.spyOn(authApi, 'me').mockResolvedValue(mfaSetup);
  await renderLogin();

  await screen.findByRole('heading', { name: setupTitle });
  fireEvent.click(screen.getByRole('button', { name: troubleLink }));

  expect((await screen.findByRole('alert')).textContent).toContain('Could not sign out');
  expect(screen.getByRole('button', { name: troubleLink })).toBeTruthy();
});

it('clears the MFA prompt when the user signs out of Clerk elsewhere', async () => {
  vi.spyOn(authApi, 'me').mockResolvedValue(mfaSetup);
  const rerender = await renderLogin();
  await screen.findByRole('heading', { name: setupTitle });

  clerk.isSignedIn = false;
  rerender();

  expect(await screen.findByTestId('clerk-sign-in')).toBeTruthy();
  await waitFor(() => expect(screen.queryByRole('heading', { name: setupTitle })).toBeNull());
});

it('keeps the 401 account notice after Clerk signs out', async () => {
  vi.spyOn(authApi, 'me').mockRejectedValue(new ApiError('Synthetic unlinked account', 401));
  const rerender = await renderLogin();
  await screen.findByRole('alert');

  clerk.isSignedIn = false;
  rerender();

  expect(await screen.findByTestId('clerk-sign-in')).toBeTruthy();
  expect(screen.getByRole('alert').textContent).toContain('Synthetic unlinked account');
});

it('clears a user restored by a concurrent refresh when MFA sign-out fails', async () => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  const { AuthProvider, useAuth } = await import('./AuthContext');
  let rejectSignOut!: (error: Error) => void;
  const signingOut = new Promise<void>((_, reject) => { rejectSignOut = reject; });
  clerk.signOut.mockReturnValueOnce(signingOut);
  vi.spyOn(authApi, 'me').mockResolvedValueOnce(mfaSignIn).mockResolvedValue(account);

  function Probe() {
    const { isAuthenticated, user, authProblem, refreshUser, signOut } = useAuth();
    return (
      <>
        <p>{isAuthenticated ? 'Signed in' : 'Signed out'}: {user?.name ?? 'No user'}: {authProblem?.code}</p>
        <button onClick={() => { void refreshUser(); }}>Refresh</button>
        <button onClick={() => { void signOut().catch(() => undefined); }}>Sign out</button>
      </>
    );
  }

  render(<AuthProvider><Probe /></AuthProvider>);
  await screen.findByText('Signed out: No user: mfa_required');
  fireEvent.click(screen.getByRole('button', { name: 'Sign out' }));
  fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
  await screen.findByText('Signed in: Payroll User:');

  await act(async () => rejectSignOut(new Error('Synthetic sign-out failure')));

  expect(screen.getByText('Signed out: No user: mfa_required')).toBeTruthy();
});

it('keeps the normal sign-in path when the API switch is off', async () => {
  const me = vi.spyOn(authApi, 'me').mockResolvedValue(account);
  await renderLogin();

  expect(await screen.findByRole('heading', { name: 'Payroll workspace' })).toBeTruthy();
  expect(screen.queryByRole('heading', { name: setupTitle })).toBeNull();
  expect(clerk.getToken.mock.calls).toEqual([[]]);
  expect(me).toHaveBeenCalledTimes(1);
  expect(clerk.openUserProfile).not.toHaveBeenCalled();
  expect(clerk.signOut).not.toHaveBeenCalled();
});

it.each([
  ['mfa_required', 'Multi-factor authentication is required before accessing payroll.'],
  ['mfa_enrollment_required', 'Set up two-step sign-in to make this change.'],
])('locks an already-loaded account when any API request returns %s', async (code, error) => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  const { AuthProvider, useAuth } = await import('./AuthContext');
  const me = vi.spyOn(authApi, 'me').mockResolvedValue(account);
  // A fresh body per request: the client list read at sign-in gets the same refusal, silently.
  vi.stubGlobal('fetch', vi.fn().mockImplementation(async () => Response.json(
    { code, error },
    { status: 403 },
  )));

  function Probe() {
    const { isAuthenticated, authProblem } = useAuth();
    return <p>{isAuthenticated ? 'Payroll workspace' : authProblem?.code}</p>;
  }

  render(<AuthProvider><Probe /></AuthProvider>);
  expect(await screen.findByText('Payroll workspace')).toBeTruthy();

  await act(async () => {
    await expect(apiClient.get('/companies')).rejects.toMatchObject({ status: 403, data: { code } });
  });

  expect(screen.getByText(code)).toBeTruthy();
  expect(me).toHaveBeenCalledTimes(1);
  expect(clerk.signOut).not.toHaveBeenCalled();
});

it.each([
  [mfaSetup, 'mfa_enrollment_required', 'Set up two-step sign-in before accessing payroll.'],
  [mfaSignIn, 'mfa_required', 'Multi-factor authentication is required before accessing payroll.'],
  [{ mfa_required: true, mfa_verified: false } as const, 'mfa_required', 'Multi-factor authentication is required before accessing payroll.'],
])('keeps the /auth/me denial code and message in the auth problem (%o)', async (body, code, message) => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  const { AuthProvider, useAuth } = await import('./AuthContext');
  vi.spyOn(authApi, 'me').mockResolvedValue(body);

  function Probe() {
    const { authProblem } = useAuth();
    return <p>{authProblem ? `${authProblem.status} ${authProblem.code}: ${authProblem.message}` : 'none'}</p>;
  }

  render(<AuthProvider><Probe /></AuthProvider>);
  expect(await screen.findByText(`403 ${code}: ${message}`)).toBeTruthy();
});

it('forgets the Review shifts filters when an MFA check stops the person', async () => {
  const key = 'timekeeping-review-filters:1:staff:1';
  vi.spyOn(authApi, 'me').mockResolvedValue(account);
  await renderLogin();
  await screen.findByRole('heading', { name: 'Payroll workspace' });
  window.sessionStorage.setItem(key, JSON.stringify({ status: 'approved' }));
  const { MFA_REQUIRED_EVENT } = await import('@/services/api');
  act(() => { window.dispatchEvent(new CustomEvent(MFA_REQUIRED_EVENT, { detail: mfaSignIn })); });
  await waitFor(() => expect(window.sessionStorage.getItem(key)).toBeNull());
});

it('forgets the Review shifts filters when the person signs out in another tab', async () => {
  const key = 'timekeeping-review-filters:1:staff:1';
  vi.spyOn(authApi, 'me').mockResolvedValue(account);
  const rerender = await renderLogin();
  await screen.findByRole('heading', { name: 'Payroll workspace' });
  window.sessionStorage.setItem(key, JSON.stringify({ status: 'approved' }));
  clerk.isSignedIn = false;
  rerender();
  await waitFor(() => expect(window.sessionStorage.getItem(key)).toBeNull());
});
