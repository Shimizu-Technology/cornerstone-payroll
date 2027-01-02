// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactElement, ReactNode } from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeAuthContext, useEmployeeSession, type EmployeeAuthValue } from './contexts';
import { useSignOut } from './hooks';
import { isSigningOut } from './routing';
import { EmployeeSessionProvider, PAYDAY_REFRESH_GAP_MS, SESSION_LOAD_TIMEOUT_MS } from './SessionProvider';
import { SignOutProvider } from './SignOut';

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

function Providers({ value, children }: { value: EmployeeAuthValue; children: ReactNode }): ReactElement {
  return (
    <EmployeeAuthContext.Provider value={value}>
      <SignOutProvider>{children}</SignOutProvider>
    </EmployeeAuthContext.Provider>
  );
}

function SessionState(): ReactElement {
  const { state, retry, chooseLink, switchFailure } = useEmployeeSession();
  return (
    <>
      <output data-testid="state">{state.status === 'problem' ? `problem:${state.problem}` : state.status}</output>
      <button type="button" onClick={retry}>Retry</button>
      {state.status === 'ready' && <>
        <output data-testid="employer">{state.link.id}</output>
        <button type="button" onClick={() => chooseLink('5')}>Switch employer</button>
      </>}
      {switchFailure && <p role="alert">Couldn’t switch employer.</p>}
    </>
  );
}

function SignOutButton(): ReactElement {
  const signOut = useSignOut();
  return <button type="button" onClick={() => { void signOut(); }}>Sign out</button>;
}

const stateText = (): string | null => screen.getByTestId('state').textContent;

function respond(routes: Record<string, () => Response | Promise<Response>>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const handler = routes[path];
    if (!handler) return new Response(null, { status: 404 });
    return new Promise<Response>((resolve, reject) => {
      init?.signal?.addEventListener('abort', () => reject(new DOMException('Aborted', 'AbortError')));
      void Promise.resolve(handler()).then(resolve, reject);
    });
  });
}

const never = (): Promise<Response> => new Promise<Response>(() => undefined);

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe('sign-out failures', () => {
  it('says sign-out failed, clears the signing-out flag, and signs out on Try again', async () => {
    const signOut = vi.fn<() => Promise<void>>()
      .mockRejectedValueOnce(new Error('ClerkOfflineError'))
      .mockResolvedValueOnce(undefined);
    render(<Providers value={auth({ signOut })}><SignOutButton /></Providers>);

    await userEvent.click(screen.getByRole('button', { name: 'Sign out' }));
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', "Couldn't sign you out. Try again.Try again");
    expect(isSigningOut()).toBe(false);

    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(signOut).toHaveBeenCalledTimes(2);
    expect(screen.queryByRole('alert')).toBeNull();
    expect(isSigningOut()).toBe(true);
  });

  it('after a 401, a failed sign-out shows the error screen, not endless loading', async () => {
    vi.stubGlobal('fetch', respond({ '/employee/links': () => new Response(null, { status: 401 }) }));
    const signOut = vi.fn<() => Promise<void>>().mockRejectedValue(new Error('ClerkOfflineError'));
    render(<Providers value={auth({ signOut })}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);

    expect(await screen.findByText('problem:error')).toBeTruthy();
    expect(signOut).toHaveBeenCalled();
    expect(screen.getByRole('alert').textContent).toContain("Couldn't sign you out. Try again.");
  });

  it('after a 401, a successful sign-out leaves the session signed out', async () => {
    vi.stubGlobal('fetch', respond({ '/employee/links': () => new Response(null, { status: 401 }) }));
    const signOut = vi.fn<() => Promise<void>>().mockResolvedValue(undefined);
    render(<Providers value={auth({ signOut })}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);

    expect(await screen.findByText('problem:signed_out')).toBeTruthy();
    // Sign-out starts in an effect after that state renders, so it can land a moment later under load.
    await waitFor(() => expect(signOut).toHaveBeenCalled());
    expect(screen.queryByRole('alert')).toBeNull();
    expect(stateText()).toBe('problem:signed_out');
  });
});

describe('a login not connected to its worker yet', () => {
  // /employee/links answers 404 until /auth/me has connected the invited login.
  function api(me: () => Response): { calls: string[] } {
    const calls: string[] = [];
    let connected = false;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => { calls.push('links'); return connected ? Response.json([{ id: 4 }]) : new Response(null, { status: 404 }); },
      '/auth/me': () => { calls.push('me'); const answer = me(); connected = answer.ok && answer.headers.get('x-pending') === null; return answer; },
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    return { calls };
  }
  const open = (viewOnly = false): void => {
    render(<Providers value={auth()}><EmployeeSessionProvider viewOnly={viewOnly}><SessionState /></EmployeeSessionProvider></Providers>);
  };

  it('is connected when the app opens, so signing in finishes a sign-up that stopped early', async () => {
    const { calls } = api(() => Response.json({ user: { id: 1 } }));
    open();
    expect(await screen.findByText('ready')).toBeTruthy();
    expect(screen.getByTestId('employer').textContent).toBe('4');
    expect(calls).toEqual(['links', 'me', 'links']);
  });

  it('still says the app is not available when no invite is waiting, asking once', async () => {
    const { calls } = api(() => new Response(null, { status: 401 }));
    open();
    expect(await screen.findByText('problem:unavailable')).toBeTruthy();
    expect(calls).toEqual(['links', 'me']);
  });

  it('asks for the second step first when that is what connecting waits for', async () => {
    api(() => Response.json({ mfa_required: true, mfa_verified: false, code: 'mfa_required' }, { headers: { 'x-pending': '1' } }));
    open();
    expect(await screen.findByText('problem:mfa_required')).toBeTruthy();
  });

  it('never connects anyone from a view-only support view', async () => {
    const { calls } = api(() => Response.json({ user: { id: 1 } }));
    open(true);
    expect(await screen.findByText('problem:unavailable')).toBeTruthy();
    expect(calls).toEqual(['links']);
  });
});

describe('session loading deadline', () => {
  it('shows the error screen when links never answer', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', respond({ '/employee/links': never }));
    render(<Providers value={auth()}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);
    expect(stateText()).toBe('loading');

    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS - 1); });
    expect(stateText()).toBe('loading');
    await act(async () => { await vi.advanceTimersByTimeAsync(1); });
    expect(stateText()).toBe('problem:error');
  });

  it('also bounds the context check and a token that never arrives', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', respond({ '/employee/links': () => Response.json([{ id: 4 }]), '/employee/context': never }));
    render(<Providers value={auth()}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);
    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS); });
    expect(stateText()).toBe('problem:error');
    cleanup();

    vi.stubGlobal('fetch', respond({ '/employee/links': () => Response.json([{ id: 4 }]) }));
    render(<Providers value={auth({ getToken: () => new Promise<string>(() => undefined) })}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);
    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS); });
    expect(stateText()).toBe('problem:error');
  });

  it('a superseded attempt never reports a timeout over the newer one', async () => {
    vi.useFakeTimers();
    let first = true;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => {
        if (first) { first = false; return never(); }
        return Response.json([{ id: 4 }]);
      },
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<Providers value={auth()}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);
    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS - 1000); });
    await act(async () => { screen.getByRole('button', { name: 'Retry' }).click(); await vi.advanceTimersByTimeAsync(0); });
    expect(stateText()).toBe('ready');

    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS * 2); });
    expect(stateText()).toBe('ready');
  });

  it('unmounting mid-load sets no state and leaves no timer', async () => {
    vi.useFakeTimers();
    const errors = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    vi.stubGlobal('fetch', respond({ '/employee/links': never }));
    const view = render(<Providers value={auth()}><EmployeeSessionProvider><SessionState /></EmployeeSessionProvider></Providers>);
    view.unmount();
    expect(vi.getTimerCount()).toBe(0);
    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS * 2); });
    expect(errors).not.toHaveBeenCalled();
    errors.mockRestore();
  });
});

describe('W-4 draft discard before an employer switch', () => {
  it.each(['the DELETE', 'the token'] as const)('times out when %s hangs and allows a retry', async (hangs) => {
    vi.useFakeTimers();
    const discard = vi.fn<() => Response | Promise<Response>>()
      .mockImplementationOnce(hangs === 'the DELETE' ? never : () => new Response(null, { status: 204 }))
      .mockImplementation(() => new Response(null, { status: 204 }));
    const fetch = respond({
      '/employee/links': () => Response.json([{ id: 4 }, { id: 5 }]),
      '/employee/context': () => Response.json({ features: { w4_drafts: true } }),
      '/employee/w4/draft': discard,
    });
    vi.stubGlobal('fetch', fetch);
    const getToken = vi.fn<() => Promise<string>>().mockResolvedValue('tok');
    render(<Providers value={auth({ getToken })}><EmployeeSessionProvider initialLinkId="4"><SessionState /></EmployeeSessionProvider></Providers>);
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(screen.getByTestId('employer').textContent).toBe('4');

    let finishToken: (token: string) => void = () => undefined;
    if (hangs === 'the token') getToken.mockImplementationOnce(() => new Promise((resolve) => { finishToken = resolve; }));
    const switchEmployer = screen.getByRole('button', { name: 'Switch employer' });
    await act(async () => { switchEmployer.click(); await vi.advanceTimersByTimeAsync(0); });
    const deleteSignal = fetch.mock.calls.find(([, request]) => request?.method === 'DELETE')?.[1]?.signal;
    await act(async () => { await vi.advanceTimersByTimeAsync(SESSION_LOAD_TIMEOUT_MS); });
    expect(screen.getByRole('alert').textContent).toBe('Couldn’t switch employer.');
    expect(screen.getByTestId('employer').textContent).toBe('4');
    if (hangs === 'the DELETE') expect(deleteSignal?.aborted).toBe(true);
    else {
      await act(async () => { finishToken('tok'); });
      expect(discard).not.toHaveBeenCalled();
    }

    await act(async () => { switchEmployer.click(); await vi.advanceTimersByTimeAsync(0); });
    expect(screen.getByTestId('employer').textContent).toBe('5');
    expect(screen.queryByRole('alert')).toBeNull();
  });
});

describe('payday while the app stays open', () => {
  function Payday(): ReactElement {
    const { state } = useEmployeeSession();
    return <output data-testid="payday">{state.status === 'ready' ? `${state.info.nextPayday}|${state.info.nextPaydayExpected ? 'expected' : 'set'}` : state.status}</output>;
  }

  it('re-reads the payday when the employee comes back, keeping the session, and ignores a failed read', async () => {
    const contexts = [
      () => Response.json({ first_name: 'Tala', status: 'active', next_payday: '2026-12-24', next_payday_expected: true, features: { stubs: true } }),
      () => Response.json({ first_name: 'Tala', status: 'active', next_payday: '2026-12-23', next_payday_expected: false, features: { stubs: true } }),
      () => new Response(null, { status: 500 }),
    ];
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Coral Kitchen', status: 'active' }] }),
      '/employee/context': () => contexts.shift()!(),
    });
    vi.stubGlobal('fetch', fetchMock);
    // Only the clock is faked: fetch, React and waitFor keep real timers.
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-17T09:00:00+10:00'));
    const later = (): void => { vi.setSystemTime(Date.now() + PAYDAY_REFRESH_GAP_MS + 1); };
    render(<Providers value={auth()}><EmployeeSessionProvider><Payday /><SessionState /></EmployeeSessionProvider></Providers>);
    await waitFor(() => expect(screen.getByTestId('payday').textContent).toBe('2026-12-24|expected'));
    // The screen can show before the listener effect runs (that commit happened
    // outside act); flush it so the events below have someone to hear them.
    await act(async () => {});
    const contextCalls = (): number => fetchMock.mock.calls.filter(([input]) => String(input).includes('/employee/context')).length;

    // Too soon after opening: no extra request.
    act(() => { window.dispatchEvent(new Event('focus')); });
    expect(contextCalls()).toBe(1);

    // Back later: payroll started, so the real date replaces the expected one.
    later();
    act(() => { document.dispatchEvent(new Event('visibilitychange')); });
    await waitFor(() => expect(screen.getByTestId('payday').textContent).toBe('2026-12-23|set'));
    expect(stateText()).toBe('ready');

    // A failed read keeps what's shown and the open session.
    later();
    act(() => { window.dispatchEvent(new Event('focus')); });
    await waitFor(() => expect(contextCalls()).toBe(3));
    // The failed read has settled: what's shown and the session stay as they were.
    await act(async () => {});
    expect(screen.getByTestId('payday').textContent).toBe('2026-12-23|set');
    expect(stateText()).toBe('ready');
  });
});
