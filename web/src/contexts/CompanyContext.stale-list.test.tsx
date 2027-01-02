// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ApiError, authApi, companiesApi, MFA_REQUIRED_EVENT, type CompanyListResponse } from '@/services/api';

// CompanyProvider stays mounted across sign-out, a second-step lock and a
// same-tab account change. A client list still loading for the last account
// (the sign-in read, its fallback, or the retry) must never land afterwards.

const clerk = vi.hoisted(() => {
  let state = { isLoaded: true, isSignedIn: true };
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

const account = (id: number, name: string) => ({ user: { id, role: 'admin', name, email: `${name.toLowerCase()}@example.test`, company_id: id, capabilities: [] } });
const list = (id: number, name: string) => ({
  companies: [{ id, organization_id: 1, name, payroll_environment: 'live' }],
  current_company_id: id, can_manage_clients: true, can_switch_company: false,
} as unknown as CompanyListResponse);

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

let refreshUser: ((options?: { skipTokenCache?: boolean }) => Promise<void>) | undefined;

async function renderApp() {
  const { AuthProvider, useAuth } = await import('./AuthContext');
  const { CompanyProvider, useCompany } = await import('./CompanyContext');
  function Probe() {
    const auth = useAuth();
    refreshUser = auth.refreshUser;
    const { companies } = useCompany();
    return <>
      <p data-testid="account">{auth.user?.name ?? 'signed out'}</p>
      <p data-testid="clients">{companies.map((company) => company.name).join(', ') || 'none'}</p>
    </>;
  }
  render(<MemoryRouter><AuthProvider><CompanyProvider><Probe /></CompanyProvider></AuthProvider></MemoryRouter>);
}

/** Lets pending timers (the provider's 0 ms hops) and promise callbacks run. */
async function settle(ms = 20) {
  await act(async () => { await new Promise((resolve) => setTimeout(resolve, ms)); });
}

const text = (id: string) => screen.getByTestId(id).textContent;

beforeEach(() => {
  clerk.set({ isLoaded: true, isSignedIn: true });
  clerk.getToken.mockReset().mockResolvedValue('token-a');
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
  vi.stubGlobal('fetch', vi.fn(async () => Response.json({})));
  localStorage.clear();
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

it("drops A's slow sign-in list when A signs out first", async () => {
  vi.spyOn(authApi, 'me').mockResolvedValue(account(1, 'Alex') as never);
  const early = deferred<CompanyListResponse>();
  const listSpy = vi.spyOn(companiesApi, 'list').mockReturnValue(early.promise);
  await renderApp();
  await waitFor(() => expect(text('account')).toBe('Alex'));
  await settle();

  act(() => clerk.set({ isSignedIn: false }));
  await waitFor(() => expect(text('account')).toBe('signed out'));
  await act(async () => { early.resolve(list(1, 'Alex client')); });
  await settle();

  expect(text('clients')).toBe('none');
  expect(localStorage.getItem('activeCompanyId')).toBeNull();
  expect(listSpy).toHaveBeenCalledOnce();
});

it("sends no fallback read or retry for A after A signs out", async () => {
  vi.spyOn(authApi, 'me').mockResolvedValue(account(1, 'Alex') as never);
  const early = deferred<CompanyListResponse>();
  const listSpy = vi.spyOn(companiesApi, 'list').mockReturnValueOnce(early.promise);
  const setTimeoutSpy = vi.spyOn(window, 'setTimeout');
  await renderApp();
  await waitFor(() => expect(text('account')).toBe('Alex'));
  await settle();

  act(() => clerk.set({ isSignedIn: false }));
  await waitFor(() => expect(text('account')).toBe('signed out'));
  await act(async () => { early.reject(new ApiError('Network', 0)); });
  await settle();

  expect(listSpy).toHaveBeenCalledOnce();
  expect(setTimeoutSpy.mock.calls.some(([, delay]) => delay === 1500)).toBe(false);
  expect(text('clients')).toBe('none');
});

it("drops A's slow sign-in list after a second-step lock", async () => {
  vi.spyOn(authApi, 'me').mockResolvedValue(account(1, 'Alex') as never);
  const early = deferred<CompanyListResponse>();
  vi.spyOn(companiesApi, 'list').mockReturnValue(early.promise);
  await renderApp();
  await waitFor(() => expect(text('account')).toBe('Alex'));
  await settle();

  act(() => { window.dispatchEvent(new CustomEvent(MFA_REQUIRED_EVENT, { detail: { code: 'mfa_required', message: 'Verify' } })); });
  await waitFor(() => expect(text('account')).toBe('signed out'));
  await act(async () => { early.resolve(list(1, 'Alex client')); });
  await settle();

  expect(text('clients')).toBe('none');
  expect(localStorage.getItem('activeCompanyId')).toBeNull();
});

it("never lays A's slow list over B's after a same-tab account change", async () => {
  const me = vi.spyOn(authApi, 'me').mockResolvedValueOnce(account(1, 'Alex') as never);
  const early = deferred<CompanyListResponse>();
  vi.spyOn(companiesApi, 'list').mockReturnValueOnce(early.promise).mockResolvedValue(list(2, 'Blair client'));
  await renderApp();
  await waitFor(() => expect(text('account')).toBe('Alex'));
  await settle();

  me.mockResolvedValueOnce(account(2, 'Blair') as never);
  await act(async () => { await refreshUser!(); });
  await waitFor(() => expect(text('clients')).toBe('Blair client'));
  await act(async () => { early.resolve(list(1, 'Alex client')); });
  await settle();

  expect(text('account')).toBe('Blair');
  expect(text('clients')).toBe('Blair client');
  expect(localStorage.getItem('activeCompanyId')).toBe('2');
});

it('drops the list read with the pre-verification token when /auth/me asks for the second step', async () => {
  clerk.getToken.mockImplementation(async (options?: { skipCache?: boolean }) => (options?.skipCache ? 'verified-token' : 'unverified-token'));
  const me = vi.spyOn(authApi, 'me').mockResolvedValueOnce({
    mfa_required: true, mfa_verified: false, code: 'mfa_required', error: 'Verify',
  } as never);
  const listSpy = vi.spyOn(companiesApi, 'list')
    .mockResolvedValueOnce(list(1, 'Pre-verification list'))
    .mockResolvedValue(list(1, 'Verified list'));
  await renderApp();
  await waitFor(() => expect(listSpy).toHaveBeenCalledOnce());
  expect(listSpy).toHaveBeenCalledWith(undefined, expect.objectContaining({ authToken: 'unverified-token' }));
  await settle();
  expect(text('account')).toBe('signed out');

  me.mockResolvedValueOnce(account(1, 'Alex') as never);
  await act(async () => { await refreshUser!({ skipTokenCache: true }); });

  await waitFor(() => expect(text('clients')).toBe('Verified list'));
  expect(listSpy).toHaveBeenCalledTimes(2);
  expect(listSpy).toHaveBeenLastCalledWith();
});

it('never asks for the client list again once the account turns out to be Tax-only', async () => {
  const me = account(5, 'Tess');
  vi.spyOn(authApi, 'me').mockResolvedValue({ user: { ...me.user, role: 'tax_only' } } as never);
  // The read started beside /auth/me, before the role was known.
  const listSpy = vi.spyOn(companiesApi, 'list').mockRejectedValue(new ApiError('Not allowed', 403));
  await renderApp();
  await waitFor(() => expect(text('account')).toBe('Tess'));
  await settle(1700);

  expect(text('clients')).toBe('none');
  expect(listSpy).toHaveBeenCalledOnce();
});
