// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { AuthProvider, useAuth } from './AuthContext';

const mocks = vi.hoisted(() => ({ me: vi.fn() }));
vi.mock('@/services/api', () => ({
  authApi: { me: mocks.me }, setAuthToken: vi.fn(), setAuthTokenProvider: vi.fn(), ApiError: class extends Error { status = 500; },
}));

const user = { id: 2, role: 'admin', name: 'Example Admin', email: 'admin@example.test', capabilities: ['payroll_operations'] };
const summary = (companyId: number) => ({ organization_id: 1, company_id: companyId, company_plan: 'base', limits_summary: {} });

let auth: ReturnType<typeof useAuth> | undefined;
function Probe() {
  auth = useAuth();
  return <output>{JSON.stringify({ user: auth.user?.name ?? null, company: (auth.entitlements as { company_id?: number } | null)?.company_id ?? null })}</output>;
}
afterEach(() => { cleanup(); mocks.me.mockReset(); auth = undefined; });

it('keeps /auth/me entitlements and re-reads them for a newly selected client', async () => {
  mocks.me.mockResolvedValueOnce({ user, entitlements: summary(1) });
  render(<AuthProvider><Probe /></AuthProvider>);
  expect(await screen.findByText('{"user":"Example Admin","company":1}')).toBeTruthy();

  mocks.me.mockResolvedValueOnce({ user, entitlements: summary(2) });
  await act(() => auth!.refreshEntitlements!(2));
  expect(mocks.me).toHaveBeenLastCalledWith(undefined, 2);
  expect(screen.getByText('{"user":"Example Admin","company":2}')).toBeTruthy();
});

it('keeps the user signed in and the last summary when the refresh fails', async () => {
  mocks.me.mockResolvedValueOnce({ user, entitlements: summary(1) });
  render(<AuthProvider><Probe /></AuthProvider>);
  await screen.findByText('{"user":"Example Admin","company":1}');

  mocks.me.mockRejectedValueOnce(new Error('offline'));
  await act(() => auth!.refreshEntitlements!(2));
  expect(screen.getByText('{"user":"Example Admin","company":1}')).toBeTruthy();
});

it('lets the newest client win when two refreshes overlap', async () => {
  mocks.me.mockResolvedValueOnce({ user, entitlements: summary(1) });
  render(<AuthProvider><Probe /></AuthProvider>);
  await screen.findByText('{"user":"Example Admin","company":1}');

  let finishFirst: (value: unknown) => void = () => undefined;
  mocks.me.mockReturnValueOnce(new Promise((resolve) => { finishFirst = resolve; }));
  mocks.me.mockResolvedValueOnce({ user, entitlements: summary(3) });
  await act(async () => {
    const first = auth!.refreshEntitlements!(2);
    await auth!.refreshEntitlements!(3);
    finishFirst({ user, entitlements: summary(2) });
    await first;
  });
  expect(screen.getByText('{"user":"Example Admin","company":3}')).toBeTruthy();
});
