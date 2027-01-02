// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useEffect, type ReactElement } from 'react';
import { MemoryRouter, Route, Routes, useLocation, useNavigate, type NavigateFunction } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext, EmployeeAuthContext, type EmployeeAuthValue } from './contexts';
import { SignOutProvider } from './SignOut';
import { LinkCheckScreen, SignUpAccountScreen } from './signup';

afterEach(() => { cleanup(); sessionStorage.clear(); vi.unstubAllGlobals(); });

const brand = brandFrom({ name: 'Sunset Grill', logo_url: null, primary_color: null, accent_color: null, demo: false });
const NEEDS_INVITE = 'To set up your account, open the invite link from your email.';

let navigate: NavigateFunction = () => undefined;
function Capture(): ReactElement {
  const next = useNavigate();
  useEffect(() => { navigate = next; }, [next]);
  return <output data-testid="path">{useLocation().pathname}</output>;
}

function openAt(path: string, overrides: Partial<EmployeeAuthValue> = {}): EmployeeAuthValue {
  const auth: EmployeeAuthValue = {
    isSignedIn: false,
    email: null,
    getToken: async () => 'token',
    signOut: vi.fn(async () => undefined),
    SignInForm: () => <div />,
    SignUpForm: () => <div data-testid="clerk-sign-up" />,
    beginPhoneSignIn: async () => ({ verify: async () => null, resend: async () => null }),
    stepUp: async (attempt) => attempt(),
    openAccountSettings: () => undefined,
    AccountSecurityPanel: () => <div />,
    ...overrides,
  };
  render(
    <MemoryRouter initialEntries={[path]}>
      <BrandContext.Provider value={brand}>
        <EmployeeAuthContext.Provider value={auth}>
          <SignOutProvider>
            <Capture />
            <Routes>
              <Route path="/sign-up" element={<SignUpAccountScreen />} />
              <Route path="/claim" element={<LinkCheckScreen mode="claim" />} />
              <Route path="*" element={null} />
            </Routes>
          </SignOutProvider>
        </EmployeeAuthContext.Provider>
      </BrandContext.Provider>
    </MemoryRouter>,
  );
  return auth;
}

function stubLinks(answer: () => Response): void {
  vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input) => (
    new URL(String(input), 'http://localhost').pathname.endsWith('/employee/links') ? answer()
      : Response.json({ version: 'test-v1', title: 'Terms', terms_url: '/terms', privacy_url: '/privacy' })
  )));
}

describe('choosing a password, then two-step setup', () => {
  it('keeps the form up when Clerk uses the ticket and moves on to two-step setup', () => {
    openAt('/sign-up?__clerk_ticket=fictional');
    expect(screen.getByTestId('clerk-sign-up')).toBeTruthy();

    act(() => { navigate('/sign-up?__clerk_status=sign_up#/tasks/setup-mfa', { replace: true }); });
    expect(screen.getByTestId('clerk-sign-up')).toBeTruthy();
    expect(screen.queryByText(NEEDS_INVITE)).toBeNull();
  });

  it('shows the form again after a reload part-way through two-step setup', () => {
    openAt('/sign-up#/tasks/setup-mfa', { setupPending: true });
    expect(screen.getByTestId('clerk-sign-up')).toBeTruthy();
  });

  it('without an invite or a sign-in under way, says how to start and how to finish', () => {
    openAt('/sign-up');
    expect(screen.getByText(NEEDS_INVITE)).toBeTruthy();
    expect(screen.getByText('Already chose a password? Sign in to finish.')).toBeTruthy();
    expect(screen.queryByTestId('clerk-sign-up')).toBeNull();
  });
});

describe('opening the invite again after choosing a password', () => {
  const signedIn = { isSignedIn: true, email: 'tala.reyes@example.com' };

  it('offers to finish, instead of a check that could never match', async () => {
    stubLinks(() => new Response(null, { status: 404 }));
    openAt('/claim', signedIn);

    expect(await screen.findByRole('heading', { level: 1, name: 'Finish setting up your account' })).toBeTruthy();
    expect(screen.getByText('tala.reyes@example.com')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Add access' })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Finish setting up' }));
    expect(screen.getByTestId('path').textContent).toBe('/sign-up/done');
  });

  it("someone else's sign-in on a shared phone signs out to sign-up, not to Sign in", async () => {
    stubLinks(() => new Response(null, { status: 404 }));
    const auth = openAt('/claim', signedIn);

    await screen.findByRole('heading', { level: 1, name: 'Finish setting up your account' });
    await userEvent.click(screen.getByRole('button', { name: 'Sign out and use your invite again' }));
    await waitFor(() => expect(auth.signOut).toHaveBeenCalledExactlyOnceWith('/activate'));
  });

  it.each([
    ['has no employer yet', () => Response.json({ links: [] })],
    ['is refused for another reason', () => new Response(null, { status: 403 })],
    ['could not be checked', () => new Response(null, { status: 500 })],
  ])('a working login that %s keeps the normal check', async (_case, answer) => {
    const asked = vi.fn(answer);
    stubLinks(asked);
    openAt('/claim', signedIn);

    await waitFor(() => expect(asked).toHaveBeenCalled());
    await act(async () => { await new Promise((resolve) => { setTimeout(resolve, 20); }); });
    expect(screen.getByRole('heading', { level: 1, name: 'Add your employee access' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Finish setting up' })).toBeNull();
  });
});
