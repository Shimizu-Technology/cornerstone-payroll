// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';

const clerk = vi.hoisted(() => ({ isSignedIn: true, publicMetadata: {} as Record<string, unknown> }));
vi.mock('@clerk/react', () => ({
  SignIn: ({ forceRedirectUrl }: { forceRedirectUrl?: string }) => (
    <div data-testid="clerk-sign-in" data-redirect={forceRedirectUrl} />
  ),
  SignUp: ({ forceRedirectUrl }: { forceRedirectUrl: string }) => {
    const { search } = useLocation();
    return <div data-testid="clerk-sign-up" data-redirect={forceRedirectUrl} data-search={search} />;
  },
  Show: ({ children, fallback }: { children: ReactNode; fallback?: ReactNode }) => clerk.isSignedIn ? fallback : children,
  useUser: () => ({ user: { primaryEmailAddress: { emailAddress: 'other-account@example.test' }, publicMetadata: clerk.publicMetadata } }),
  useClerk: () => ({ openUserProfile: () => undefined }),
}));

const auth = vi.hoisted(() => ({
  user: null as { id: number } | null,
  isAuthenticated: false,
  isLoading: false,
  authProblem: { status: 503, code: 'write_maintenance', message: 'Payroll is in a short maintenance window.' } as unknown,
  refreshUser: vi.fn().mockResolvedValue(undefined),
  signOut: vi.fn(),
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
vi.mock('@/lib/useVerifySecondFactor', () => ({
  useVerifySecondFactor: () => () => Promise.resolve('cancelled'),
}));
vi.mock('@/components/auth/AccountAccessNotice', () => ({
  // role="status" here (the real notice is an alert) keeps the page's own sign-out alert findable by role.
  // The button ignores signingOut, so a double click reaches the page's own sign-out lock.
  AccountAccessNotice: ({ onSignOut, signingOut }: { onSignOut?: () => void; signingOut?: boolean }) => (
    <div role="status" data-signing-out={signingOut ? 'true' : undefined}>
      maintenance notice
      {onSignOut && <button type="button" onClick={onSignOut}>Sign in with a different account</button>}
    </div>
  ),
}));

beforeEach(() => {
  window.sessionStorage.clear();
  clerk.isSignedIn = false;
  clerk.publicMetadata = {};
  auth.user = null;
  auth.isAuthenticated = false;
  auth.authProblem = null;
  auth.signOut.mockReset().mockResolvedValue(undefined);
});

afterEach(() => {
  cleanup();
  vi.unstubAllEnvs();
  vi.resetModules();
});

async function renderLogin(search = '', path = '/login'): Promise<() => void> {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  const { Login } = await import('./Login');
  const tree = () => (
    <MemoryRouter initialEntries={[`${path}${search}`]}>
      <Routes>
        <Route path="/login" element={<Login />} />
        <Route path="/login/invite/:inviteUserId" element={<Login />} />
        <Route path="/app" element={<h1>Payroll workspace</h1>} />
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<h1>Payroll review target</h1>} />
      </Routes>
    </MemoryRouter>
  );
  const { rerender } = render(tree());
  return () => rerender(tree());
}

it('keeps the maintenance notice without mounting SignIn while Clerk is still signed in', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 503, code: 'write_maintenance', message: 'Payroll is in a short maintenance window.' };
  await renderLogin('?__clerk_status=complete');
  expect(screen.getByRole('status').textContent).toContain('maintenance notice');
  expect(screen.queryByTestId('clerk-sign-in')).toBeNull();
});

it.each([
  ['ordinary sign-in', ''],
  ['an existing account invitation', '?__clerk_status=sign_in&__clerk_ticket=fake-ticket'],
  ['a completed invitation without an active session', '?__clerk_status=complete'],
  ['a sign-up status without a ticket', '?__clerk_status=sign_up'],
])('shows SignIn for %s', async (_label, search) => {
  await renderLogin(search);
  expect(screen.getByTestId('clerk-sign-in')).toBeTruthy();
  expect(screen.queryByTestId('clerk-sign-up')).toBeNull();
  expect(Boolean(screen.queryByText(/Invitation links work once and expire/))).toBe(search.includes('__clerk_ticket'));
});

it('opens Clerk sign-up in place for a new invitee and preserves the ticket', async () => {
  const search = '?__clerk_status=sign_up&__clerk_ticket=fake-ticket';
  await renderLogin(search);

  const form = screen.getByTestId('clerk-sign-up');
  expect(form.getAttribute('data-search')).toBe(search);
  expect(form.getAttribute('data-redirect')).toBe('/app');
  expect(screen.queryByTestId('clerk-sign-in')).toBeNull();
  expect(screen.getByText(/ask Cornerstone to resend your invitation/)).toBeTruthy();
});

it('opens the workspace when the invitation has already produced an authenticated session', async () => {
  clerk.isSignedIn = true;
  auth.isAuthenticated = true;
  await renderLogin('?__clerk_status=complete');

  expect(screen.getByRole('heading', { name: 'Payroll workspace' })).toBeTruthy();
  expect(screen.queryByTestId('clerk-sign-in')).toBeNull();
});

const signUpTicket = '?__clerk_status=sign_up&__clerk_ticket=fake-ticket';

function signInAs(userId: number): void {
  clerk.isSignedIn = true;
  auth.isAuthenticated = true;
  auth.user = { id: userId };
}

it('opens the sign-up form on the invited login\'s own landing page', async () => {
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByTestId('clerk-sign-up').getAttribute('data-redirect')).toBe('/app');
  expect(screen.queryByText(/different account/)).toBeNull();
});

// Leon's report: a fresh sign-up from the invitation (or coming back to the
// link after it) is the invitee's own session, which /auth/me has bound.
it.each([
  ['the session the sign-up just made', '/login/invite/42'],
  ['an invitation sent before links named the login', '/login'],
])('takes the invitee straight into Payroll from %s without asking to sign out', async (_label, path) => {
  signInAs(42);
  await renderLogin(signUpTicket, path);

  expect(screen.getByRole('heading', { name: 'Payroll workspace' })).toBeTruthy();
  expect(screen.queryByText(/sign out/i)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Switch account' })).toBeNull();
  expect(auth.signOut).not.toHaveBeenCalled();
});

it('takes the invitee in when they come back to an existing-account invitation link signed in', async () => {
  signInAs(42);
  await renderLogin('?__clerk_status=sign_in&__clerk_ticket=fake-ticket', '/login/invite/42');

  expect(screen.getByRole('heading', { name: 'Payroll workspace' })).toBeTruthy();
});

it('shows progress while the invitee\'s new session is still being connected', async () => {
  clerk.isSignedIn = true;
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByRole('status').textContent).toContain('Finishing your invitation');
  expect(screen.queryByText(/sign out/i)).toBeNull();
  expect(screen.queryByTestId('clerk-sign-up')).toBeNull();
});

function expectNoSignOutPrompt() {
  expect(screen.queryByText(/sign out to accept|invitation is for a different account/i)).toBeNull();
  expect(screen.queryByRole('button', { name: /^(Sign out|Switch account)$/ })).toBeNull();
}

it.each([
  ['mfa_required', 'One more step to keep payroll secure.'],
  ['mfa_enrollment_required', 'Add your phone to keep payroll secure.'],
])('keeps the %s step for the invitee without asking to sign out or switch accounts', async (code, heading) => {
  clerk.isSignedIn = true;
  clerk.publicMetadata = { payroll_user_id: 42 };
  auth.authProblem = { status: 403, code, message: 'Multi-factor authentication is required.' };
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByRole('heading', { name: heading })).toBeTruthy();
  expectNoSignOutPrompt();
  expect(screen.queryByRole('button', { name: 'Use a different account' })).toBeNull();
  expect(screen.queryByText('Finishing your invitation…')).toBeNull();
});

// A different account that needs its second step names no Payroll login yet.
it('offers a different account during the second step, back to the same invitation link', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 403, code: 'mfa_required', message: 'Multi-factor authentication is required.' };
  auth.signOut.mockRejectedValueOnce(new Error('Synthetic sign-out failure'));
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByRole('heading', { name: 'One more step to keep payroll secure.' })).toBeTruthy();
  expect(screen.getByText(/Signed in as other-account@example.test\. Not the account this invitation was sent to\?/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Use a different account' }));
  expect(await screen.findByText('Could not sign out. Try again.')).toBeTruthy();
  expect(auth.signOut).toHaveBeenCalledWith({ redirectUrl: `/login/invite/42${signUpTicket}` });
  expect(screen.queryByRole('heading', { name: 'Payroll workspace' })).toBeNull();
});

it('disables "Use a different account" while its sign-out runs, then allows a retry', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 403, code: 'mfa_required', message: 'Multi-factor authentication is required.' };
  let failSignOut: (error: Error) => void = () => undefined;
  auth.signOut.mockReturnValueOnce(new Promise((_resolve, reject) => { failSignOut = reject; }));
  await renderLogin(signUpTicket, '/login/invite/42');

  const useDifferent = screen.getByRole('button', { name: 'Use a different account' });
  fireEvent.click(useDifferent);
  await waitFor(() => expect(useDifferent.hasAttribute('disabled')).toBe(true));
  expect(useDifferent.getAttribute('aria-busy')).toBe('true');
  fireEvent.click(useDifferent);
  // The MFA prompt's own sign-out link on the same screen can't start a second one either.
  fireEvent.click(screen.getByRole('button', { name: /Sign out and start over/ }));
  expect(auth.signOut).toHaveBeenCalledTimes(1);

  failSignOut(new Error('Synthetic sign-out failure'));
  expect(await screen.findByText('Could not sign out. Try again.')).toBeTruthy();
  expect(useDifferent.hasAttribute('disabled')).toBe(false);
  expect(useDifferent.hasAttribute('aria-busy')).toBe(false);
  fireEvent.click(useDifferent);
  await waitFor(() => expect(screen.queryByText('Could not sign out. Try again.')).toBeNull());
  const backToInvitation = { redirectUrl: `/login/invite/42${signUpTicket}` };
  expect(auth.signOut.mock.calls).toEqual([[backToInvitation], [backToInvitation]]);
});

it('keeps only the second step for the invited login\'s own new account', async () => {
  clerk.isSignedIn = true;
  clerk.publicMetadata = { payroll_user_id: 42 };
  auth.authProblem = { status: 403, code: 'mfa_enrollment_required', message: 'Set up a second step.' };
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByRole('heading', { name: 'Add your phone to keep payroll secure.' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Use a different account' })).toBeNull();
});

it('starts over from the second step on the same invitation link', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 403, code: 'mfa_required', message: 'Multi-factor authentication is required.' };
  auth.signOut.mockRejectedValueOnce(new Error('Synthetic sign-out failure'));
  await renderLogin(signUpTicket, '/login/invite/42');

  const startOver = screen.getByRole('button', { name: 'Having trouble? Sign out and start over' });
  await waitFor(() => expect(startOver.hasAttribute('disabled')).toBe(false));
  fireEvent.click(startOver);
  expect(await screen.findByText('Could not sign out. Try again.')).toBeTruthy();
  expect(auth.signOut).toHaveBeenCalledWith({ redirectUrl: `/login/invite/42${signUpTicket}` });
});

it('signs out from the second step as before when there is no invitation', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 403, code: 'mfa_required', message: 'Multi-factor authentication is required.' };
  await renderLogin();

  const startOver = screen.getByRole('button', { name: 'Having trouble? Sign out and start over' });
  await waitFor(() => expect(startOver.hasAttribute('disabled')).toBe(false));
  fireEvent.click(startOver);
  expect(auth.signOut).toHaveBeenCalledWith();
});

it.each(['0', '042', 'abc', '9007199254740993'])(
  'treats /login/invite/%s as a link that names no login and takes the signed-in account in',
  async (id) => {
    signInAs(7);
    await renderLogin(signUpTicket, `/login/invite/${id}`);

    expect(screen.getByRole('heading', { name: 'Payroll workspace' })).toBeTruthy();
    expectNoSignOutPrompt();
  },
);

it('treats a blank invitation ticket as an ordinary sign-in', async () => {
  signInAs(7);
  await renderLogin('?__clerk_status=sign_up&__clerk_ticket=%20%20', '/login/invite/42');
  expect(screen.getByRole('heading', { name: 'Payroll workspace' })).toBeTruthy();

  cleanup();
  clerk.isSignedIn = false;
  auth.isAuthenticated = false;
  auth.user = null;
  await renderLogin('?__clerk_status=sign_up&__clerk_ticket=%20%20', '/login/invite/42');
  expect(screen.getByTestId('clerk-sign-in')).toBeTruthy();
  expect(screen.queryByText(/Invitation links work once and expire/)).toBeNull();
});

it('offers a one-click switch back to the invitation when another Payroll login is signed in', async () => {
  signInAs(7);
  auth.signOut.mockRejectedValueOnce(new Error('Synthetic sign-out failure'));
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByRole('heading', { name: 'This invitation is for a different account.' })).toBeTruthy();
  expect(screen.getByText(/You’re signed in as other-account@example.test\./)).toBeTruthy();
  expect(screen.queryByRole('heading', { name: 'Payroll workspace' })).toBeNull();
  expect(screen.queryByTestId('clerk-sign-up')).toBeNull();

  fireEvent.click(screen.getByRole('button', { name: 'Switch account' }));
  expect(await screen.findByText('Could not sign out. Try again.')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Switch account' }));

  await waitFor(() => expect(screen.queryByText('Could not sign out. Try again.')).toBeNull());
  const backToInvitation = { redirectUrl: `/login/invite/42${signUpTicket}` };
  expect(auth.signOut.mock.calls).toEqual([[backToInvitation], [backToInvitation]]);
});

it('keeps the access notice for a signed-in invitee without a sign-out prompt', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 503, code: 'write_maintenance', message: 'Payroll is in a short maintenance window.' };
  await renderLogin(signUpTicket, '/login/invite/42');

  expect(screen.getByRole('status').textContent).toContain('maintenance notice');
  expectNoSignOutPrompt();
  expect(screen.queryByText('Finishing your invitation…')).toBeNull();

  fireEvent.click(screen.getByRole('button', { name: 'Sign in with a different account' }));
  expect(auth.signOut).toHaveBeenCalledWith({ redirectUrl: `/login/invite/42${signUpTicket}` });
});

it('reports a failed account switch from the access notice and lets the invitee try again', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 503, code: 'write_maintenance', message: 'Payroll is in a short maintenance window.' };
  auth.signOut.mockRejectedValueOnce(new Error('Synthetic sign-out failure'));
  await renderLogin(signUpTicket, '/login/invite/42');

  fireEvent.click(screen.getByRole('button', { name: 'Sign in with a different account' }));
  expect((await screen.findByRole('alert')).textContent).toBe('Could not sign out. Try again.');

  fireEvent.click(screen.getByRole('button', { name: 'Sign in with a different account' }));
  await waitFor(() => expect(screen.queryByText('Could not sign out. Try again.')).toBeNull());
  const backToInvitation = { redirectUrl: `/login/invite/42${signUpTicket}` };
  expect(auth.signOut.mock.calls).toEqual([[backToInvitation], [backToInvitation]]);
});

it('starts one sign-out from the access notice however often it is clicked', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 503, code: 'write_maintenance', message: 'Payroll is in a short maintenance window.' };
  let finishSignOut: () => void = () => undefined;
  auth.signOut.mockReturnValueOnce(new Promise<void>((resolve) => { finishSignOut = resolve; }));
  await renderLogin(signUpTicket, '/login/invite/42');

  const signOutButton = screen.getByRole('button', { name: 'Sign in with a different account' });
  fireEvent.click(signOutButton);
  fireEvent.click(signOutButton);
  await waitFor(() => expect(screen.getByRole('status').getAttribute('data-signing-out')).toBe('true'));
  expect(auth.signOut).toHaveBeenCalledTimes(1);

  finishSignOut();
  await waitFor(() => expect(screen.getByRole('status').hasAttribute('data-signing-out')).toBe(false));
});

it('drops a failed sign-out message once the notice changes to one without a sign-out button', async () => {
  clerk.isSignedIn = true;
  auth.authProblem = { status: 503, code: 'write_maintenance', message: 'Payroll is in a short maintenance window.' };
  auth.signOut.mockRejectedValueOnce(new Error('Synthetic sign-out failure'));
  const rerender = await renderLogin(signUpTicket, '/login/invite/42');

  fireEvent.click(screen.getByRole('button', { name: 'Sign in with a different account' }));
  expect(await screen.findByText('Could not sign out. Try again.')).toBeTruthy();

  auth.authProblem = { status: 401, code: 'payroll_account_unbound', message: 'This sign-in is not linked to a Payroll account.' };
  rerender();
  await waitFor(() => expect(screen.queryByText('Could not sign out. Try again.')).toBeNull());
  expect(screen.queryByRole('button', { name: 'Sign in with a different account' })).toBeNull();
});

it('links to the privacy policy and terms from the sign-in card', async () => {
  await renderLogin();
  expect(screen.getByRole('link', { name: 'Privacy Policy' }).getAttribute('href')).toBe('/privacy');
  expect(screen.getByRole('link', { name: 'Terms of Service' }).getAttribute('href')).toBe('/terms');
});

it('passes a safe same-site return_to path to Clerk and lands on it after sign-in', async () => {
  const target = '/companies/42/pay-runs/99/overview';
  await renderLogin(`?return_to=${encodeURIComponent(target)}`);
  expect(screen.getByTestId('clerk-sign-in').getAttribute('data-redirect')).toBe(target);

  cleanup();
  clerk.isSignedIn = true;
  auth.isAuthenticated = true;
  await renderLogin(`?return_to=${encodeURIComponent(target)}`);
  expect(screen.getByRole('heading', { name: 'Payroll review target' })).toBeTruthy();
});

it('navigates to the remembered destination after sign-in even when /login no longer has return_to in the query', async () => {
  const target = '/companies/42/pay-runs/99/overview';
  await renderLogin(`?return_to=${encodeURIComponent(target)}`);
  cleanup();

  clerk.isSignedIn = true;
  auth.isAuthenticated = true;
  await renderLogin();
  expect(screen.getByRole('heading', { name: 'Payroll review target' })).toBeTruthy();
});

it.each([
  'https://evil.com/phish',
  '//evil.com/phish',
  '/\\evil.com',
  '/%2fevil.com',
  '/login?return_to=/app',
])('rejects hostile return_to %s and falls back to /app', async (hostile) => {
  await renderLogin(`?return_to=${encodeURIComponent(hostile)}`);
  expect(screen.getByTestId('clerk-sign-in').getAttribute('data-redirect')).toBe('/app');
});

it('ignores return_to and stored return path during invitation ticket sign-up', async () => {
  window.sessionStorage.setItem('cornerstone_auth_return_to', '/companies/42/pay-runs/99/overview');
  const search = '?__clerk_status=sign_up&__clerk_ticket=fake-ticket&return_to=%2Fcompanies%2F42%2Fpay-runs%2F99%2Foverview';
  await renderLogin(search);
  expect(screen.getByTestId('clerk-sign-up').getAttribute('data-redirect')).toBe('/app');
  expect(window.sessionStorage.getItem('cornerstone_auth_return_to')).toBeNull();
});
