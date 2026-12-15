// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ApiError, authApi, companiesApi, type CompanyListResponse } from '@/services/api';

const clerk = vi.hoisted(() => ({
  getToken: vi.fn().mockResolvedValue('synthetic-token'),
  signOut: vi.fn().mockResolvedValue(undefined),
}));
vi.mock('@clerk/react', () => ({
  useAuth: () => ({ isSignedIn: true, isLoaded: true, ...clerk }),
}));

const signedIn = { user: { id: 7, role: 'admin', name: 'Payroll User', email: 'payroll@example.test', company_id: 1, capabilities: [] } };
const clientList = {
  companies: [{ id: 1, organization_id: 1, name: 'First client', payroll_environment: 'live' }],
  current_company_id: 1, can_manage_clients: true, can_switch_company: false,
} as unknown as CompanyListResponse;

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

async function renderApp() {
  const { AuthProvider, useAuth } = await import('./AuthContext');
  const { CompanyProvider, useCompany } = await import('./CompanyContext');
  function Probe() {
    const { isAuthenticated } = useAuth();
    const { companies } = useCompany();
    return <p data-testid="state">{isAuthenticated ? `signed in: ${companies.map((company) => company.name).join(', ') || 'no clients'}` : 'signed out'}</p>;
  }
  render(<MemoryRouter><AuthProvider><CompanyProvider><Probe /></CompanyProvider></AuthProvider></MemoryRouter>);
}

beforeEach(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  localStorage.clear();
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

it('asks for the client list beside /auth/me with the same token, and shows it only once /auth/me confirms', async () => {
  const me = deferred<typeof signedIn>();
  const meSpy = vi.spyOn(authApi, 'me').mockReturnValue(me.promise as never);
  const list = vi.spyOn(companiesApi, 'list').mockResolvedValue(clientList);
  await renderApp();

  // Both requests are out before /auth/me answers: one round, not two.
  await waitFor(() => expect(list).toHaveBeenCalledOnce());
  expect(meSpy).toHaveBeenCalledExactlyOnceWith('synthetic-token');
  expect(list).toHaveBeenCalledWith(undefined, { authToken: 'synthetic-token', notifyMaintenance: false, notifyMfa: false });
  await act(async () => { await Promise.resolve(); });
  expect(screen.getByTestId('state').textContent).toBe('signed out');

  await act(async () => { me.resolve(signedIn); });
  await waitFor(() => expect(screen.getByTestId('state').textContent).toBe('signed in: First client'));
  expect(list).toHaveBeenCalledOnce();
});

it('never uses the early list when /auth/me refuses the account', async () => {
  vi.spyOn(console, 'error').mockImplementation(() => undefined);
  vi.spyOn(authApi, 'me').mockRejectedValue(new ApiError('Account inactive', 403));
  const list = vi.spyOn(companiesApi, 'list').mockResolvedValue(clientList);
  await renderApp();

  await waitFor(() => expect(list).toHaveBeenCalledOnce());
  await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });
  expect(screen.getByTestId('state').textContent).toBe('signed out');
  expect(list).toHaveBeenCalledOnce();
});

it('reads the client list again after /auth/me when the early read failed', async () => {
  vi.spyOn(authApi, 'me').mockResolvedValue(signedIn as never);
  const list = vi.spyOn(companiesApi, 'list')
    .mockRejectedValueOnce(new ApiError('Not linked yet', 401))
    .mockResolvedValue(clientList);
  await renderApp();

  await waitFor(() => expect(screen.getByTestId('state').textContent).toBe('signed in: First client'));
  expect(list).toHaveBeenCalledTimes(2);
  expect(list).toHaveBeenLastCalledWith();
});

it('does not start the list early when an account is already loaded', async () => {
  const meSpy = vi.spyOn(authApi, 'me').mockResolvedValue(signedIn as never);
  const list = vi.spyOn(companiesApi, 'list').mockResolvedValue(clientList);
  const { AuthProvider, useAuth } = await import('./AuthContext');
  let refresh: (() => Promise<void>) | undefined;
  function Probe() {
    const { isAuthenticated, refreshUser } = useAuth();
    refresh = refreshUser;
    return <p data-testid="state">{isAuthenticated ? 'signed in' : 'signed out'}</p>;
  }
  render(<AuthProvider><Probe /></AuthProvider>);
  await waitFor(() => expect(screen.getByTestId('state').textContent).toBe('signed in'));
  expect(list).toHaveBeenCalledOnce();

  await act(async () => { await refresh!(); });
  expect(meSpy).toHaveBeenCalledTimes(2);
  expect(meSpy).toHaveBeenLastCalledWith();
  expect(list).toHaveBeenCalledOnce();
});
