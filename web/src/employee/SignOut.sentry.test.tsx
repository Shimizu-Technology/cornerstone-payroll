// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, expect, it, vi } from 'vitest';

// Error reports still waiting for Sentry to load must not outlive the employee's session.
const sentry = vi.hoisted(() => ({ clear: vi.fn() }));
vi.mock('@/lib/sentry', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/sentry')>()),
  clearPendingSentryReports: sentry.clear,
}));

import { EmployeeAuthContext, type EmployeeAuthValue } from './contexts';
import { useSignOut } from './hooks';
import { SignOutProvider } from './SignOut';

afterEach(() => {
  cleanup();
  sentry.clear.mockReset();
});

function SignOutButton() {
  const signOut = useSignOut();
  return <button type="button" onClick={() => { void signOut(); }}>Sign out</button>;
}

it('drops error reports waiting for Sentry when the employee signs out', async () => {
  const signOut = vi.fn(async () => undefined);
  render(
    <EmployeeAuthContext.Provider value={{ isSignedIn: true, signOut } as unknown as EmployeeAuthValue}>
      <SignOutProvider><SignOutButton /></SignOutProvider>
    </EmployeeAuthContext.Provider>,
  );

  await userEvent.click(screen.getByRole('button', { name: 'Sign out' }));

  expect(sentry.clear).toHaveBeenCalledTimes(1);
  expect(signOut).toHaveBeenCalledWith('/');
});
