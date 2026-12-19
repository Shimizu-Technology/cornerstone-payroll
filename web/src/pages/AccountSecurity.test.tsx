// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';

const { userProfileProps, useUser } = vi.hoisted(() => ({
  userProfileProps: { last: null as Record<string, unknown> | null },
  useUser: vi.fn(),
}));
vi.mock('@clerk/react', () => ({
  useUser,
  UserProfile: (props: Record<string, unknown>) => {
    userProfileProps.last = props;
    return <div data-testid="clerk-user-profile">Clerk UserProfile</div>;
  },
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { id: 1, name: 'Payroll Staff', email: 'staff@example.test', role: 'accountant' },
  }),
}));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompany: { id: 1, name: 'Test Company' } }),
}));

afterEach(() => {
  cleanup();
  window.history.replaceState(null, '', window.location.pathname);
  userProfileProps.last = null;
  vi.unstubAllEnvs();
  vi.resetModules();
});

describe('AccountSecurity', () => {
  it.each([
    [false, false, false, 'Not set up yet', 'Set up two-step sign-in'],
    [true, false, false, 'On', 'Save backup codes'],
    [true, true, false, 'On', 'Save backup codes'],
    [true, false, true, 'On', 'Add a passkey (optional)'],
    [true, true, true, 'On', 'Manage sign-in methods'],
  ])('shows setup status and next action for text codes %s, passkey %s, backup codes %s', async (
    textCodes, passkey, backupCodes, expectedState, nextStep,
  ) => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
    useUser.mockReturnValue({
      isLoaded: true,
      user: {
        twoFactorEnabled: textCodes,
        phoneNumbers: [
          { reservedForSecondFactor: true, verification: { status: 'unverified' }, phoneNumber: '+15555550111' },
          { reservedForSecondFactor: false, verification: { status: 'verified' }, phoneNumber: '+15555550112' },
          ...(textCodes ? [{
            reservedForSecondFactor: true, verification: { status: 'verified' }, phoneNumber: '+15555550219',
          }] : []),
        ],
        passkeys: passkey ? [{ id: 'demo-passkey' }] : [],
        backupCodeEnabled: backupCodes,
      },
    });
    const { AccountSecurity } = await import('./AccountSecurity');

    render(<AccountSecurity />);

    const status = within(screen.getByRole('region', { name: 'Two-step sign-in' }));
    expect(status.getByText(expectedState)).toBeTruthy();
    expect(status.getByText('Text codes').nextElementSibling?.textContent).toBe(textCodes ? 'Phone ending in 0219' : 'Not set up');
    expect(status.getByText('Authenticator app').nextElementSibling?.textContent).toBe('Not set up');
    expect(status.queryByText(/555555/)).toBeNull();
    expect(status.getByText(passkey ? 'Added' : 'Not added')).toBeTruthy();
    expect(status.getByText(backupCodes ? 'Created' : 'Not created')).toBeTruthy();
    expect(status.getByRole('link', { name: nextStep }).getAttribute('href')).toBe('#/security');
    expect(screen.getByTestId('clerk-user-profile')).toBeTruthy();
    expect(userProfileProps.last?.routing).toBe('hash');
    expect(status.getByText(/ask your Cornerstone administrator/i)).toBeTruthy();
  });

  it.each([
    [false, 'Save backup codes'],
    [true, 'Add a passkey (optional)'],
  ])('shows an enrolled authenticator when backup codes are %s', async (backupCodeEnabled, nextStep) => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
    useUser.mockReturnValue({
      isLoaded: true,
      user: { twoFactorEnabled: true, totpEnabled: true, phoneNumbers: [], passkeys: [], backupCodeEnabled },
    });
    const { AccountSecurity } = await import('./AccountSecurity');

    render(<AccountSecurity />);

    const status = within(screen.getByRole('region', { name: 'Two-step sign-in' }));
    expect(status.getByText('On')).toBeTruthy();
    expect(status.getByText('Authenticator app').nextElementSibling?.textContent).toBe('Set up');
    expect(status.getByText('Text codes').nextElementSibling?.textContent).toBe('Not set up');
    expect(status.getByRole('link', { name: nextStep })).toBeTruthy();
  });

  it.each([
    ['', '#/security', 'Sign-in settings', 'Edit your name and email', '#/'],
    ['#/', '#/', 'Your details', 'Sign-in settings', '#/security'],
  ])('defaults an unenrolled account to Security only when no explicit page is present (%s)', async (
    start, expectedHash, heading, link, href,
  ) => {
    window.history.replaceState(null, '', start || window.location.pathname);
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
    useUser.mockReturnValue({
      isLoaded: true,
      user: { twoFactorEnabled: false, phoneNumbers: [], passkeys: [], backupCodeEnabled: false },
    });
    const { AccountSecurity } = await import('./AccountSecurity');

    render(<AccountSecurity />);

    await waitFor(() => expect(window.location.hash).toBe(expectedHash));
    expect(await screen.findByRole('heading', { name: heading })).toBeTruthy();
    expect(screen.getByRole('link', { name: link }).getAttribute('href')).toBe(href);
  });

  it('does not report an enrollment state while Clerk loads', async () => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
    useUser.mockReturnValue({ isLoaded: false, user: undefined });
    const { AccountSecurity } = await import('./AccountSecurity');

    render(<AccountSecurity />);

    expect(screen.getByRole('status').textContent).toMatch(/loading/i);
    expect(screen.queryByText('Not set up yet')).toBeNull();
  });

  it('shows a local-development fallback when Clerk is not configured', async () => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
    const { AccountSecurity } = await import('./AccountSecurity');

    render(<AccountSecurity />);

    expect(screen.getByRole('heading', { name: 'Account & security' })).toBeTruthy();
    expect(screen.queryByTestId('clerk-user-profile')).toBeNull();
    expect(screen.getByText(/Clerk is not enabled in this local development session/i)).toBeTruthy();
    expect(screen.getByText(/Payroll Staff/)).toBeTruthy();
  });
});
