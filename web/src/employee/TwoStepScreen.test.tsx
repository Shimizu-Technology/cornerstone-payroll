// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, StepUpCancelledError, StepUpRequiredError } from './api';
import { EmployeeAuthContext, type EmployeeAuthValue } from './contexts';
import { TwoStepScreen, type TwoStepAuto } from './StateScreens';

function auth(overrides: Partial<EmployeeAuthValue> = {}): EmployeeAuthValue {
  return {
    isSignedIn: true,
    getToken: async () => 'tok',
    signOut: async () => undefined,
    SignInForm: () => null,
    beginPhoneSignIn: async () => ({ verify: async () => null, resend: async () => null }),
    SignUpForm: () => null,
    stepUp: (attempt) => attempt(),
    openAccountSettings: () => undefined,
    AccountSecurityPanel: () => null,
    ...overrides,
  };
}

function renderScreen(kind: 'setup' | 'verify', value: EmployeeAuthValue, auto: TwoStepAuto, onRetry = vi.fn()) {
  const ui = (
    <MemoryRouter>
      <EmployeeAuthContext.Provider value={value}>
        <TwoStepScreen kind={kind} onRetry={onRetry} onSignOut={vi.fn()} auto={auto} />
      </EmployeeAuthContext.Provider>
    </MemoryRouter>
  );
  return { onRetry, ...render(ui), ui };
}


function jwt(claims: Record<string, unknown>): string {
  const body = btoa(JSON.stringify(claims)).replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
  return `h.${body}.s`;
}

afterEach(cleanup);

describe('TwoStepScreen', () => {
  it('goes straight on, once and with a fresh token, when the account comes back with its phone set up', async () => {
    const getToken = vi.fn(async () => 'tok');
    const auto = { verify: false, setup: false };
    const { onRetry, unmount } = renderScreen('setup', auth({ secondStepSetUp: true, getToken }), auto);

    await waitFor(() => expect(onRetry).toHaveBeenCalledTimes(1));
    expect(getToken).toHaveBeenCalledWith({ fresh: true });
    unmount();

    // The API still said "set up" (a stale token): show the steps, don't loop.
    const again = renderScreen('setup', auth({ secondStepSetUp: true, getToken }), auto);
    expect(await screen.findByRole('heading', { name: 'Set up two-step sign-in to keep your pay secure' })).toBeTruthy();
    expect(again.onRetry).not.toHaveBeenCalled();
  });

  it('waits on the setup steps while the account has no phone set up', async () => {
    const { onRetry } = renderScreen('setup', auth({ secondStepSetUp: false }), { verify: false, setup: false });

    expect(await screen.findByRole('link', { name: 'Set up now' })).toBeTruthy();
    expect(onRetry).not.toHaveBeenCalled();
  });

  it('asks Clerk for the second step and opens pay when it finishes', async () => {
    const hints: unknown[] = [];
    const getToken = vi.fn(async () => 'fresh');
    const stepUp = vi.fn(async <T,>(attempt: () => Promise<T>): Promise<T> => {
      try {
        return await attempt();
      } catch (error) {
        if (!(error instanceof StepUpRequiredError)) throw error;
        hints.push(error.hint);
        return attempt();
      }
    }) as EmployeeAuthValue['stepUp'];
    const { onRetry } = renderScreen('verify', auth({ stepUp, getToken }), { verify: false, setup: false });

    await waitFor(() => expect(onRetry).toHaveBeenCalledTimes(1));
    expect(hints).toEqual([{ type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } }]);
    expect(getToken).toHaveBeenCalledWith({ fresh: true });
  });

  it('does not ask the API again while the fresh token still shows the second step unfinished', async () => {
    const part = (value: unknown) => btoa(JSON.stringify(value)).replace(/=+$/, '');
    const stale = `${part({ alg: 'RS256' })}.${part({ two_factor_enabled: true, fva: [5, -1] })}.sig`;
    let attempts = 0;
    const stepUp = vi.fn(async <T,>(attempt: () => Promise<T>): Promise<T> => {
      // Like ClerkAuthBridge: prompt once, then retry the attempt up to three times.
      for (;;) {
        try {
          return await attempt();
        } catch (error) {
          if (!(error instanceof StepUpRequiredError)) throw error;
          attempts += 1;
          if (attempts > 3) throw new Error('still refused');
        }
      }
    }) as EmployeeAuthValue['stepUp'];
    const { onRetry } = renderScreen('verify', auth({ stepUp, getToken: async () => stale }), { verify: false, setup: false });

    expect(await screen.findByText(/didn.t finish signing in/)).toBeTruthy();
    expect(attempts).toBe(4);
    expect(onRetry).not.toHaveBeenCalled();
  });

  it('opens the prompt by itself only once, and a failure shows one line with Verify now', async () => {
    const stepUp = vi.fn().mockRejectedValueOnce(new StepUpCancelledError()).mockRejectedValueOnce(new Error('offline'));
    const auto = { verify: false, setup: false };
    const first = renderScreen('verify', auth({ stepUp }), auto);
    await waitFor(() => expect(stepUp).toHaveBeenCalledTimes(1));
    first.unmount();

    const { onRetry } = renderScreen('verify', auth({ stepUp }), auto);
    expect(stepUp).toHaveBeenCalledTimes(1);
    await userEvent.click(screen.getByRole('button', { name: 'Verify now' }));
    expect(await screen.findByText(/didn.t finish signing in/)).toBeTruthy();
    expect(onRetry).not.toHaveBeenCalled();
  });

  it('waits for a just-added phone to reach the token before trying again', async () => {
    const tokens = [jwt({ two_factor_enabled: false }), jwt({ two_factor_enabled: true, fva: [0, -1] })];
    const getToken = vi.fn(async () => tokens.shift() ?? jwt({ two_factor_enabled: true, fva: [0, -1] }));
    const { onRetry } = renderScreen('setup', auth({ secondStepSetUp: true, getToken }), { verify: false, setup: false });

    await waitFor(() => expect(onRetry).toHaveBeenCalledTimes(1));
    expect(getToken).toHaveBeenCalledTimes(2);
  });

  it('points to sign out and start over when the prompt finished but the API still refuses', async () => {
    const stepUp = vi.fn().mockRejectedValue(new EmployeeApiError('server', 403));
    const { onRetry } = renderScreen('verify', auth({ stepUp }), { verify: false, setup: false });

    expect(await screen.findByText(/try again, or sign out and start over below/)).toBeTruthy();
    expect(screen.queryByText(/internet connection/)).toBeNull();
    expect(onRetry).not.toHaveBeenCalled();
  });
});
