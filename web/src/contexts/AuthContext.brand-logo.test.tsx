// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

interface Deferred<T> {
  promise: Promise<T>;
  resolve: (value: T) => void;
  reject: (reason?: unknown) => void;
}

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

const clerk = vi.hoisted(() => ({
  getToken: vi.fn<() => Promise<string>>(),
  signOut: vi.fn<() => Promise<void>>(),
}));

vi.mock('@clerk/react', () => ({
  useAuth: () => ({
    isSignedIn: true,
    isLoaded: true,
    getToken: clerk.getToken,
    signOut: clerk.signOut,
  }),
}));

// Error reports still waiting for Sentry to load belong to the account that made them.
const sentry = vi.hoisted(() => ({ clear: vi.fn() }));
vi.mock('@/lib/sentry', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/sentry')>()),
  clearPendingSentryReports: sentry.clear,
}));

// The firm contact a client reads (who to call) is cleared beside the logo.
const firmContact = vi.hoisted(() => ({ reset: vi.fn() }));
vi.mock('@/hooks/useFirmContact', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/hooks/useFirmContact')>()),
  resetFirmContactCache: firmContact.reset,
}));

const api = vi.hoisted(() => ({
  setAuthToken: vi.fn(),
  setAuthTokenProvider: vi.fn(),
  me: vi.fn(),
  logout: vi.fn(),
  getBlobWithParams: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  authApi: { me: api.me, logout: api.logout },
  apiClient: { getBlobWithParams: api.getBlobWithParams },
  setAuthToken: api.setAuthToken,
  setAuthTokenProvider: api.setAuthTokenProvider,
  ApiError: class extends Error { status = 0; data: unknown = null; },
  isMfaRequiredCode: () => false,
  MFA_REQUIRED_EVENT: 'payroll:mfa-required',
}));

const sharedCompany = {
  id: 101,
  name: 'Shared Harbor Co',
  brand_logo_digest: 'aaaaaaaaaaaaaaaa',
  brand_external_logo_url: null,
};

describe('AuthProvider + useClientBrandLogo mounted account switch', () => {
  let objectUrlCount = 0;
  let revokeSpy: ReturnType<typeof vi.spyOn>;

  beforeEach(() => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
    objectUrlCount = 0;
    clerk.getToken.mockReset().mockResolvedValue('token-1');
    clerk.signOut.mockReset().mockResolvedValue(undefined);
    api.me.mockReset();
    api.logout.mockReset();
    api.setAuthToken.mockReset();
    api.setAuthTokenProvider.mockReset();
    api.getBlobWithParams.mockReset();
    vi.spyOn(URL, 'createObjectURL').mockImplementation(() => `blob:auth-logo-${++objectUrlCount}`);
    revokeSpy = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
    vi.resetModules();
  });

  it('retains the incoming account logo when a mounted ClerkAuthProvider switches directly from client A to client B on the same company', async () => {
    const reqA = deferred<{ blob: Blob }>();
    const reqB = deferred<{ blob: Blob }>();
    api.getBlobWithParams
      .mockReturnValueOnce(reqA.promise)
      .mockReturnValueOnce(reqB.promise);

    api.me.mockResolvedValueOnce({
      user: {
        id: 1,
        role: 'client',
        name: 'Client A',
        email: 'a@example.test',
        company_id: sharedCompany.id,
        company_name: sharedCompany.name,
        assigned_company_ids: [sharedCompany.id],
        capabilities: [],
      },
    });

    const { AuthProvider, useAuth } = await import('./AuthContext');
    const { useClientBrandLogo, clearClientBrandLogoCache } = await import('@/hooks/useClientBrandLogo');
    clearClientBrandLogoCache();

    let triggerRefresh!: () => Promise<void>;

    function MountedPortalShell() {
      const { user, isClient, refreshUser } = useAuth();
      triggerRefresh = () => refreshUser();
      const logoUrl = useClientBrandLogo(sharedCompany, isClient, user?.id ?? null);
      return (
        <div>
          <span data-testid="user-id">{user?.id ?? 'none'}</span>
          {logoUrl ? <img data-testid="portal-logo" src={logoUrl} alt="Client logo" /> : null}
        </div>
      );
    }

    render(
      <AuthProvider>
        <MountedPortalShell />
      </AuthProvider>,
    );

    // Wait for initial authApi.me() to resolve to Client A and start reqA.
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(screen.getByTestId('user-id').textContent).toBe('1');
    expect(api.getBlobWithParams).toHaveBeenCalledTimes(1);
    sentry.clear.mockClear();
    firmContact.reset.mockClear();

    await act(async () => {
      reqA.resolve({ blob: new Blob(['logo-for-a'], { type: 'image/png' }) });
      await reqA.promise;
    });
    expect(screen.getByTestId('portal-logo').getAttribute('src')).toBe('blob:auth-logo-1');

    // Now switch backend auth directly from Client A -> Client B while the same company stays selected.
    api.me.mockResolvedValueOnce({
      user: {
        id: 2,
        role: 'client',
        name: 'Client B',
        email: 'b@example.test',
        company_id: sharedCompany.id,
        company_name: sharedCompany.name,
        assigned_company_ids: [sharedCompany.id],
        capabilities: [],
      },
    });

    await act(async () => {
      await triggerRefresh();
    });
    expect(screen.getByTestId('user-id').textContent).toBe('2');
    expect(sentry.clear).toHaveBeenCalledTimes(1);
    expect(firmContact.reset).toHaveBeenCalledTimes(1);
    expect(revokeSpy).toHaveBeenCalledWith('blob:auth-logo-1');
    expect(api.getBlobWithParams).toHaveBeenCalledTimes(2);

    // Client B's valid logo response must NOT be discarded by a post-commit cache clear.
    await act(async () => {
      reqB.resolve({ blob: new Blob(['logo-for-b'], { type: 'image/png' }) });
      await reqB.promise;
    });
    expect(screen.getByTestId('portal-logo').getAttribute('src')).toBe('blob:auth-logo-2');
  });

  it('discards client A in-flight logo response when ClerkAuthProvider switches A to B before A settles', async () => {
    const reqA = deferred<{ blob: Blob }>();
    const reqB = deferred<{ blob: Blob }>();
    api.getBlobWithParams
      .mockReturnValueOnce(reqA.promise)
      .mockReturnValueOnce(reqB.promise);

    api.me.mockResolvedValueOnce({
      user: {
        id: 1,
        role: 'client',
        name: 'Client A',
        email: 'a@example.test',
        company_id: sharedCompany.id,
        company_name: sharedCompany.name,
        assigned_company_ids: [sharedCompany.id],
        capabilities: [],
      },
    });

    const { AuthProvider, useAuth } = await import('./AuthContext');
    const { useClientBrandLogo, clearClientBrandLogoCache } = await import('@/hooks/useClientBrandLogo');
    clearClientBrandLogoCache();

    let triggerRefresh!: () => Promise<void>;

    function MountedPortalShell() {
      const { user, isClient, refreshUser } = useAuth();
      triggerRefresh = () => refreshUser();
      const logoUrl = useClientBrandLogo(sharedCompany, isClient, user?.id ?? null);
      return (
        <div>
          <span data-testid="user-id">{user?.id ?? 'none'}</span>
          {logoUrl ? <img data-testid="portal-logo" src={logoUrl} alt="Client logo" /> : null}
        </div>
      );
    }

    render(
      <AuthProvider>
        <MountedPortalShell />
      </AuthProvider>,
    );

    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(screen.getByTestId('user-id').textContent).toBe('1');
    expect(api.getBlobWithParams).toHaveBeenCalledTimes(1);

    // Switch A -> B while reqA is still pending.
    api.me.mockResolvedValueOnce({
      user: {
        id: 2,
        role: 'client',
        name: 'Client B',
        email: 'b@example.test',
        company_id: sharedCompany.id,
        company_name: sharedCompany.name,
        assigned_company_ids: [sharedCompany.id],
        capabilities: [],
      },
    });

    await act(async () => {
      await triggerRefresh();
    });
    expect(screen.getByTestId('user-id').textContent).toBe('2');
    expect(api.getBlobWithParams).toHaveBeenCalledTimes(2);

    // Client B resolves first, then Client A's stale request resolves late.
    await act(async () => {
      reqB.resolve({ blob: new Blob(['logo-for-b'], { type: 'image/png' }) });
      await reqB.promise;
    });
    expect(screen.getByTestId('portal-logo').getAttribute('src')).toBe('blob:auth-logo-1');
    const countAfterB = objectUrlCount;

    await act(async () => {
      reqA.resolve({ blob: new Blob(['late-logo-for-a'], { type: 'image/png' }) });
      await reqA.promise;
    });
    expect(objectUrlCount).toBe(countAfterB);
    expect(revokeSpy).not.toHaveBeenCalledWith('blob:auth-logo-1');
    expect(screen.getByTestId('portal-logo').getAttribute('src')).toBe('blob:auth-logo-1');
  });
});
