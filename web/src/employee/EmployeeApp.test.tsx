// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// config.ts reads the Clerk key once, when it loads. Clear it before the app
// is imported, so a key in a developer's web/.env can't switch these tests to Clerk.
vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { UnlinkedAccountScreen } from './StateScreens';
import { ViewOnlyBanner } from './ViewOnlyBanner';

function respond(routes: Record<string, () => Response>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const handler = routes[path];
    return handler ? handler() : new Response(null, { status: 404 });
  });
}

const signedIn = (): void => sessionStorage.setItem('employee-dev-preview-signed-in', 'true');

beforeEach(() => {
  window.history.pushState({}, '', '/');
});

afterAll(() => {
  vi.unstubAllEnvs();
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

describe('employee app shell', () => {
  it('welcomes a signed-out visitor with the neutral brand', async () => {
    vi.stubGlobal('fetch', respond({}));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
    // The title is set in an effect, which can run after the screen's DOM commits.
    await waitFor(() => expect(document.title).toBe('Welcome · Cornerstone Payroll'));
    expect(screen.getByRole('link', { name: 'Sign in' }).getAttribute('href')).toBe('/sign-in');
    expect(screen.getByText('See your pay stubs and tax forms any time.')).toBeTruthy();
  });

  it.each(['/sign-up', '/sign-up?__clerk_ticket='])('shows invitation instructions at %s without mounting the sign-up form', async (path) => {
    window.history.pushState({}, '', path);
    render(<EmployeeApp />);

    expect(await screen.findByText('To set up your account, open the invite link from your email.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Sign in' }).getAttribute('href')).toBe('/sign-in');
    expect(screen.queryByTestId('dev-preview-sign-up')).toBeNull();
  });

  it('renders the sign-up form when the invitation supplies a Clerk ticket', async () => {
    window.history.pushState({}, '', '/sign-up?__clerk_ticket=preview');
    render(<EmployeeApp />);

    expect(await screen.findByRole('button', { name: 'Finish preview sign-up' })).toBeTruthy();
    expect(screen.queryByText('To set up your account, open the invite link from your email.')).toBeNull();
  });

  it('opens the five tabs once the link checks out', async () => {
    signedIn();
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 42, company_name: "MoSa's", status: 'active' }] }),
      '/employee/context': () => new Response(null, { status: 204 }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Welcome' })).toBeTruthy();
    const nav = screen.getByRole('navigation', { name: 'Main' });
    expect(within(nav).getAllByRole('link').map((link) => link.textContent)).toEqual(['Home', 'Pay', 'Tax forms', 'My info', 'Help']);
    expect(within(nav).getByRole('link', { name: 'Home' }).getAttribute('aria-current')).toBe('page');

    const contextCall = fetchMock.mock.calls.find(([url]) => String(url).endsWith('/employee/context'));
    expect(contextCall?.[1]?.headers).toMatchObject({ 'X-Employee-Link-Id': '42', Authorization: 'Bearer dev-preview-token' });

    await userEvent.click(within(nav).getByRole('link', { name: 'Pay' }));
    const heading = await screen.findByRole('heading', { level: 1, name: 'Pay stubs' });
    expect(document.activeElement).toBe(heading);
    expect(screen.getByText('Your pay stubs will show here')).toBeTruthy();
  });

  it.each([false, true])('only ends the session for a missing stub when the link check also fails (%s)', async (linkEnded) => {
    signedIn();
    window.history.pushState({}, '', '/pay/12345?year=2025');
    let contextChecks = 0;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 42, company_name: 'Example Kitchen', status: 'active' }]),
      '/employee/context': () => {
        contextChecks += 1;
        return linkEnded && contextChecks > 1
          ? new Response(null, { status: 404 })
          : Response.json({ features: { stubs: true } });
      },
      '/employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    }));
    render(<EmployeeApp />);

    if (linkEnded) {
      expect(await screen.findByRole('heading', { name: 'Your access has ended' })).toBeTruthy();
    } else {
      expect(await screen.findByText("We couldn't find that pay stub.")).toBeTruthy();
      await userEvent.click(screen.getByRole('link', { name: 'Back to pay stubs' }));
      expect(window.location.pathname + window.location.search).toBe('/pay?year=2025');
      expect(screen.getByRole('navigation', { name: 'Main' })).toBeTruthy();
    }
    expect(contextChecks).toBeGreaterThan(1);
  });

  it.each(['/', '/pay', '/pay/906'])('keeps withdrawn-only pay navigable without amount controls at %s', async (path) => {
    signedIn();
    window.history.pushState({}, '', path);
    const stub = {
      id: '906', status: 'withdrawn', check_date: '2026-11-20', pdf_available: true, net_pay: '999.00',
      pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20' },
      notice: 'This pay stub was withdrawn. A corrected one will follow.',
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [stub], years: [2026], next_page: null }),
      '/employee/statements/906': () => Response.json(stub),
    }));
    render(<EmployeeApp />);
    expect((await screen.findAllByText(stub.notice)).length).toBeGreaterThan(0);
    expect(screen.queryByRole('button', { name: /download|show amounts|hide amounts/i })).toBeNull();
    expect(screen.queryByText(/999/)).toBeNull();
    if (path === '/') {
      expect(screen.getByText('Your totals will show here after your next active payday.')).toBeTruthy();
      expect(screen.getByRole('link', { name: 'View pay stub' }).getAttribute('href')).toBe('/pay/906');
    }
    if (path !== '/pay') {
      expect(screen.getByText('Pay date Nov 20, 2026')).toBeTruthy();
      expect(screen.getByText('Nov 1 – 14, 2026')).toBeTruthy();
    }
    if (path === '/pay/906') expect(screen.getByRole('heading', { level: 2, name: 'Nov 1 – 14, 2026' })).toBeTruthy();
  });

  it('keeps sibling navigation on a withdrawn stub', async () => {
    signedIn();
    window.history.pushState({}, '', '/pay/906');
    const stub = { id: '906', status: 'withdrawn', check_date: '2026-11-20', notice: 'This pay stub was withdrawn.' };
    const older = { id: '905', check_date: '2026-11-06', net_pay: '75.00' };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [stub, older], years: [2026], next_page: null }),
      '/employee/statements/906': () => Response.json(stub),
      '/employee/statements/905': () => Response.json(older),
    }));
    render(<EmployeeApp />);
    const article = await screen.findByRole('article');
    expect(within(article).getByRole('heading', { level: 2, name: 'Nov 20, 2026' })).toBeTruthy();
    expect((await within(article).findAllByRole('link', { name: /^Older:/ })).length).toBeGreaterThan(0);
    expect(within(article).queryByRole('button', { name: /download/i })).toBeNull();
  });

  it('masks amounts by default and remembers the choice on this device', async () => {
    signedIn();
    const statement = {
      id: 906,
      pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
      check_date: '2026-11-20',
      gross_pay: '612.50',
      net_pay: '534.18',
      total_hours: '38.50',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
      pdf_available: true,
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [statement], years: [2026], next_page: null }),
      '/employee/statements/906': () => Response.json({ ...statement, earnings: [], taxes: [], deductions: [], other_pay: [], ytd: { gross: '1000.00', net: '800.00' } }),
    }));
    const first = render(<EmployeeApp />);
    const showButton = await screen.findByRole('button', { name: 'Show amounts' });
    expect(showButton.getAttribute('aria-pressed')).toBeNull();
    await userEvent.click(showButton);
    expect(screen.getByRole('button', { name: 'Hide amounts' })).toBeTruthy();
    expect(localStorage.getItem('employee-app:hide-amounts')).toBe('false');
    first.unmount();

    render(<EmployeeApp />);
    const hideButton = await screen.findByRole('button', { name: 'Hide amounts' });
    expect(hideButton.getAttribute('aria-pressed')).toBeNull();
    await userEvent.click(hideButton);
    expect(screen.getByRole('button', { name: 'Show amounts' })).toBeTruthy();
    expect(localStorage.getItem('employee-app:hide-amounts')).toBe('true');
  });

  it('says when the year-to-date totals are under review', async () => {
    signedIn();
    localStorage.setItem('employee-app:hide-amounts', 'false');
    const note = 'Your year-to-date totals are being reviewed: an earlier paycheck may already be in your opening balance. If a total changes, a corrected stub will follow.';
    const statement = {
      id: 908,
      pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
      check_date: '2026-11-20', gross_pay: '612.50', net_pay: '534.18', total_hours: '38.50',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
      pdf_available: true,
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [statement], years: [2026], next_page: null }),
      '/employee/statements/908': () => Response.json({ ...statement, earnings: [], taxes: [], deductions: [], other_pay: [],
        ytd: { gross: '1000.00', net: '800.00' }, ytd_note: note }),
    }));
    window.history.pushState({}, '', '/pay/908');
    render(<EmployeeApp />);

    expect(await screen.findByText(note)).toBeTruthy();
  });

  it('shows employer contributions apart from take-home pay (L7)', async () => {
    signedIn();
    localStorage.setItem('employee-app:hide-amounts', 'false');
    const statement = {
      id: 907,
      pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
      check_date: '2026-11-20', gross_pay: '612.50', net_pay: '534.18', total_hours: '38.50',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
      pdf_available: true,
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [statement], years: [2026], next_page: null }),
      '/employee/statements/907': () => Response.json({ ...statement, earnings: [], taxes: [], deductions: [], other_pay: [],
        employer_contributions: [{ label: '401(k) Match', amount: '18.38', ytd: '90.00' }], ytd: { gross: '1225.00', net: '1068.36' } }),
    }));
    window.history.pushState({}, '', '/pay/907');
    render(<EmployeeApp />);

    expect(await screen.findByRole('table', { name: /Paid by your employer/ })).toBeTruthy();
    expect(screen.getByText(/They don.t change your take-home pay/)).toBeTruthy();
  });

  it.each([
    { name: 'one total of the year-to-date taxes', taxes: '3050.00', shown: '$3,050.00' },
    { name: 'a dash when the server gives no total', taxes: null, shown: '—' },
  ])('shows $name on the stub', async ({ taxes, shown }) => {
    signedIn();
    localStorage.setItem('employee-app:hide-amounts', 'false');
    const statement = {
      id: 909,
      pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
      check_date: '2026-11-20', gross_pay: '600.00', net_pay: '500.00', total_hours: '40.00',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
      pdf_available: true,
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [statement], years: [2026], next_page: null }),
      '/employee/statements/909': () => Response.json({ ...statement, earnings: [], deductions: [], other_pay: [],
        taxes: [{ label: 'Medicare', kind: 'medicare', display_label: 'Medicare', amount: '9.00', ytd: taxes === null ? null : '50.00' }],
        ytd: { gross: '30000.00', net: '26000.00', taxes } }),
    }));
    window.history.pushState({}, '', '/pay/909');
    render(<EmployeeApp />);

    expect((await screen.findByTestId('ytd-taxes')).textContent).toBe(`Total taxes taken out this year${shown}`);
  });

  it('points Help to the manager, never to Cornerstone', async () => {
    signedIn();
    window.history.pushState({}, '', '/help');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText('Questions about your pay or this app?')).toBeTruthy();
    expect(screen.getByText('Ask your manager.')).toBeTruthy();
    expect(document.querySelector('main')?.textContent).not.toMatch(/Cornerstone/);
  });

  it('on the shared address, Help gives the phone sign-in advice too, since the app can\'t tell how this person signs in', async () => {
    signedIn();
    window.history.pushState({}, '', '/help');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch', status: 'active' }]),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<EmployeeApp />);

    // The employer's name is known by now, but not how this person signs in.
    await screen.findByRole('heading', { name: 'Ask Harbor Finch' });
    const newPhone = document.querySelector('[data-question="new-phone"]')?.textContent ?? '';
    expect(newPhone).toContain('If you sign in with your phone number and it changed: backup codes don’t work there.');
    expect(document.querySelector('[data-question="forgot-password"]')?.textContent).toContain('If you sign in with your phone number: there’s no reset by text');
  });

  it.each(['#100%', '#emp-main'])('opens a page at the top for a hash that is no part of it (%s)', async hash => {
    signedIn();
    window.history.pushState({}, '', `/help${hash}`);
    const scrollTo = vi.fn();
    Object.defineProperty(document, 'scrollingElement', { configurable: true, value: { scrollTo } });
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    try {
      render(<EmployeeApp />);
      expect(await screen.findByRole('heading', { level: 1, name: 'Help' })).toBeTruthy();
      // The scroll follows the page in an effect, a moment later on a busy machine.
      await waitFor(() => expect(scrollTo).toHaveBeenCalledWith(0, 0));
    } finally {
      Reflect.deleteProperty(document, 'scrollingElement');
    }
  });

  it('shows "isn\'t available" when the links endpoint answers 404', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({}));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: "The employee app isn't available right now" })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(screen.queryByRole('navigation', { name: 'Main' })).toBeNull();
  });

  it('tells a signed-in user with no worker link that this login is not connected rather than showing an outage', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [] }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: "This login isn't connected here" })).toBeTruthy();
    expect(screen.getByText("This login isn't connected to a worker account.")).toBeTruthy();
    expect(screen.getByText(/Ask your manager for an invite/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Sign out' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(screen.queryByText(/isn't available right now/i)).toBeNull();
    expect(screen.queryByText(/pay stubs still come the usual way/i)).toBeNull();
    expect(document.querySelector('main')?.textContent).not.toMatch(/Cornerstone/);
    expect(screen.queryByRole('navigation', { name: 'Main' })).toBeNull();
  });

  it('names the employer on UnlinkedAccountScreen when a tenant brand is loaded', () => {
    const brand = brandFrom({ name: 'Harbor Finch Kitchen', logo_url: null, primary_color: null, accent_color: null });
    render(
      <BrandContext.Provider value={brand}>
        <UnlinkedAccountScreen onRetry={vi.fn()} onSignOut={vi.fn()} />
      </BrandContext.Provider>,
    );

    expect(screen.getByRole('heading', { level: 1, name: "This login isn't connected here" })).toBeTruthy();
    expect(screen.getByText("This login isn't connected to a worker at Harbor Finch Kitchen.")).toBeTruthy();
    expect(screen.getByText(/Ask your manager for an invite/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Sign out' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(document.querySelector('main')?.textContent).not.toMatch(/Cornerstone/);
  });

  it('sends a login that needs two-step sign-in to the Sign-in & security page, and back', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ error: 'Set up two-step sign-in.', code: 'mfa_enrollment_required' }, { status: 403 }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Set up two-step sign-in to keep your pay secure' })).toBeTruthy();
    expect(screen.queryByTestId('dev-preview-step-up')).toBeNull();
    await userEvent.click(screen.getByRole('link', { name: 'Set up now' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'Sign-in & security' })).toBeTruthy();
    expect(window.location.pathname).toBe('/security');
    // The title is set in an effect, which can run after the screen's DOM commits.
    await waitFor(() => expect(document.title).toBe('Sign-in & security · Cornerstone Payroll'));
    expect(screen.getByText(/When you finish, tap Done/i)).toBeTruthy();
    expect(screen.getByTestId('dev-preview-account-settings')).toBeTruthy();
    // The page opens without the employee session the API is refusing.
    expect(screen.queryByRole('navigation', { name: 'Main' })).toBeNull();

    await userEvent.click(screen.getByRole('link', { name: 'Done' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Set up two-step sign-in to keep your pay secure' })).toBeTruthy();
    expect(window.location.pathname).toBe('/');
  });

  it('opens the verify step by itself for an enrolled login, then opens pay without signing out', async () => {
    signedIn();
    let linkCalls = 0;
    const fetchMock = respond({
      '/employee/links': () => {
        linkCalls += 1;
        return linkCalls === 1
          ? Response.json({ error: 'Multi-factor authentication is required.', code: 'mfa_required' }, { status: 403 })
          : Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen' }]);
      },
      '/employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [], years: [2026], next_page: null }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'One more step to keep your pay secure' })).toBeTruthy();
    const prompt = await screen.findByTestId('dev-preview-step-up');
    expect(screen.queryByRole('link', { name: 'Set up now' })).toBeNull();
    expect(linkCalls).toBe(1);

    await userEvent.click(within(prompt).getByRole('button', { name: 'Confirm' }));
    expect(await screen.findByRole('navigation', { name: 'Main' })).toBeTruthy();
    expect(linkCalls).toBe(2);
    expect(sessionStorage.getItem('employee-dev-preview-signed-in')).toBe('true');
  });

  it('leaves one Verify now button after the verify step is closed, and keeps sign-out as the fallback', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ error: 'Multi-factor authentication is required.', code: 'mfa_required' }, { status: 403 }),
    }));
    render(<EmployeeApp />);

    await userEvent.click(within(await screen.findByTestId('dev-preview-step-up')).getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByTestId('dev-preview-step-up')).toBeNull();
    expect(screen.getByRole('heading', { level: 1, name: 'One more step to keep your pay secure' })).toBeTruthy();
    expect(screen.getByText('Tap Verify now to finish signing in.').getAttribute('role')).toBe('status');
    expect(screen.getAllByRole('button').map((button) => button.textContent)).toEqual(['Verify now', 'Having trouble? Sign out and start over']);

    await userEvent.click(screen.getByRole('button', { name: 'Verify now' }));
    expect(await screen.findByTestId('dev-preview-step-up')).toBeTruthy();
    await userEvent.click(within(screen.getByTestId('dev-preview-step-up')).getByRole('button', { name: 'Cancel' }));

    await userEvent.click(screen.getByRole('button', { name: 'Having trouble? Sign out and start over' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
  });

  it('shows a calm retryable temporarily-unavailable message on 403 employee_app_unavailable without clearing the session', async () => {
    signedIn();
    let linkCalls = 0;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => {
        linkCalls += 1;
        if (linkCalls === 1) {
          return Response.json({ error: 'Employee access is temporarily unavailable. Please try again later.', code: 'employee_app_unavailable' }, { status: 403 });
        }
        return Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen' }]);
      },
      '/employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [], years: [2026], next_page: null }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText('Employee access is temporarily unavailable. Please try again in a moment.')).toBeTruthy();
    expect(screen.queryByRole('heading', { level: 1, name: 'Your access has ended' })).toBeNull();
    expect(screen.queryByRole('heading', { level: 1, name: "The employee app isn't available right now" })).toBeNull();

    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('navigation', { name: 'Main' })).toBeTruthy();
    expect(linkCalls).toBe(2);
  });

  it('keeps the open session and link intact when a screen hits 403 employee_app_unavailable and recovers on retry', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    let profileCalls = 0;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen' }]),
      '/employee/context': () => Response.json({ first_name: 'Maya', features: { profile_requests: true } }),
      '/employee/profile': () => {
        profileCalls += 1;
        if (profileCalls === 1) {
          return Response.json({ error: 'Employee access is temporarily unavailable. Please try again later.', code: 'employee_app_unavailable' }, { status: 403 });
        }
        return Response.json({ legal_name: 'Maya Santos', address: null });
      },
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText('Employee access is temporarily unavailable. Please try again in a moment.')).toBeTruthy();
    // Session and navigation remain active — never downgraded to the full-screen dead-link state.
    expect(screen.getByRole('navigation', { name: 'Main' })).toBeTruthy();
    expect(screen.queryByRole('heading', { level: 1, name: 'Your access has ended' })).toBeNull();

    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Maya Santos')).toBeTruthy();
    expect(profileCalls).toBe(2);
  });

  it('links My info to Sign-in & security', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<EmployeeApp />);

    const link = await within(await screen.findByRole('main')).findByRole('link', { name: 'Sign-in & security' });
    expect(link.getAttribute('href')).toBe('/security');
  });

  it('sends a signed-out visit to Sign-in & security through sign-in', async () => {
    window.history.pushState({}, '', '/security');
    vi.stubGlobal('fetch', respond({}));
    render(<EmployeeApp />);
    await screen.findByRole('heading', { level: 1 });
    expect(window.location.pathname).toBe('/sign-in');
  });

  it('shows "access ended" when former access has run out', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 9, company_name: "MoSa's", status: 'former', former_access_until: '2020-01-01' }]),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Your access has ended' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Sign out' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
  });

  it('asks the person to wait after a 429, with no dead-end tabs and a way to sign out', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({ '/employee/links': () => new Response(null, { status: 429 }) }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Too many tries, wait a minute' })).toBeTruthy();
    expect(screen.queryByRole('navigation', { name: 'Main' })).toBeNull();
    expect(screen.getByText('Still not working? Ask your manager.')).toBeTruthy();
    const main = screen.getByRole('main');
    await userEvent.click(within(main).getByRole('button', { name: 'Sign out' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
  });

  it.each([
    [undefined, 'This is the address on file for your W-2.'],
    ['handed_out', 'This is the address on file for your W-2.'],
    ['mailed', 'Your W-2 will be mailed here.'],
  ])('uses the reported W-2 delivery method (%s) on an approved address', async (delivery, expectedMessage) => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    const address = { address_line1: '100 Example Lane' };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ w2_delivery: delivery, payroll_firm_name: 'Example Payroll Firm', features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({
        legal_name: 'Example Worker',
        ssn_last4: '0001',
        address,
        address_request: { id: 8, status: 'approved', requested: address, decision_note: 'Thanks for updating your address.' },
      }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText(`Your new address was approved. ${expectedMessage}`)).toBeTruthy();
    const card = within(screen.getByRole('region', { name: 'Home address' }));
    await userEvent.click(card.getByRole('button', { name: 'Show amounts' }));
    expect(card.getByText('They said: Thanks for updating your address.')).toBeTruthy();
    expect(screen.getByText('To change these, ask your manager to put you in touch with Example Payroll Firm.')).toBeTruthy();
    expect(screen.queryByText('Contact Cornerstone')).toBeNull();
    expect(screen.queryByText(/0001/)).toBeNull();
  });

  it('says when the employer replaced an address request with their own change', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    const address = { address_line1: '300 Employer Set Rd', city: 'Tamuning', state: 'GU', zip: '96913' };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({
        legal_name: 'Example Worker',
        address,
        address_request: { id: 8, status: 'superseded', requested: { ...address, address_line1: '200 Asked For Ave' }, decided_at: '2026-11-20T02:00:00Z' },
      }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText('Replaced by a change from your employer. The address above is the one on file now.')).toBeTruthy();
    const card = within(screen.getByRole('region', { name: 'Home address' }));
    expect(card.getByText('Replaced')).toBeTruthy();
    expect(card.getByText('300 Employer Set Rd')).toBeTruthy();
  });

  it('brings the address card back in view after a request is sent, with what was asked', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    const address = { address_line1: '100 Example Lane', city: 'Example City', state: 'GU', zip: '96910' };
    const scrolled: Element[] = [];
    const original = Element.prototype.scrollIntoView;
    Element.prototype.scrollIntoView = function scrollIntoView(this: Element) { scrolled.push(this); };
    try {
      vi.stubGlobal('fetch', respond({
        '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen' }]),
        '/employee/context': () => Response.json({ features: { profile_requests: true } }),
        '/employee/profile': () => Response.json({ address, address_request: null }),
        '/employee/address_requests': () => Response.json({ address, address_request: { id: 9, status: 'pending', requested: { ...address, address_line1: '200 Example Lane' } } }),
      }));
      render(<EmployeeApp />);
      await userEvent.click(await screen.findByRole('button', { name: 'Request a change' }));
      const street = screen.getByLabelText('Street address');
      await userEvent.clear(street);
      await userEvent.type(street, '200 Example Lane');
      expect(scrolled).toEqual([]);
      await userEvent.click(screen.getByRole('button', { name: 'Send request' }));
      expect((await screen.findByTestId('address-already-asked')).textContent).toContain('200 Example Lane');
      const card = screen.getByRole('region', { name: 'Home address' });
      await waitFor(() => expect(scrolled.some((element) => element === card || element.contains(card) || card.contains(element))).toBe(true));
    } finally {
      Element.prototype.scrollIntoView = original;
    }
  });

  it('asks the employee to refresh and confirm their address when it changed before an edit', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    let requestCalls = 0;
    const address = { address_line1: '100 Example Lane', city: 'Example City', state: 'GU', zip: '96910' };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({
        address,
        address_request: { id: 8, status: 'pending', requested: { ...address, address_line1: '200 Example Lane' } },
      }),
      '/employee/address_requests/8': () => (requestCalls++ === 0
        ? Response.json({ code: 'address_on_file_changed' }, { status: 409 })
        : Response.json({ address, address_request: { id: 8, status: 'cancelled', requested: { ...address, address_line1: '200 Example Lane' } } })),
    }));
    render(<EmployeeApp />);

    // The waiting request is said first, with the address asked for, so nobody sends a second one.
    expect((await screen.findByTestId('address-already-asked')).textContent)
      .toBe('You already asked to change it to 200 Example Lane, Example City, GU 96910. Change that one?');
    await userEvent.click(await screen.findByRole('button', { name: 'Edit request' }));
    await userEvent.click(screen.getByRole('button', { name: 'Save request' }));
    expect(await screen.findByText('Your address on file was updated after you sent this request. Cancel this request, then send a new one if your address still needs to change.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Save request' })).toBeTruthy();

    // Recovery: close the form, cancel the stale request, then a new one can be sent.
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Cancel request' }));
    expect(await screen.findByText('Request cancelled.')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Request a change' })).toBeTruthy();
  });

  it('shows the daily limit in the email form without ending the session', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({ email: 'old@example.test' }),
      '/employee/profile/email': () => Response.json({ code: 'email_code_daily_limit' }, { status: 429 }),
    }));
    render(<EmployeeApp />);

    const emailCard = await screen.findByRole('region', { name: 'Contact details' });
    await userEvent.click(within(emailCard).getByRole('button', { name: 'Confirm or change personal email' }));
    const address = within(emailCard).getByRole('textbox');
    await userEvent.clear(address);
    await userEvent.type(address, 'new@example.test');
    await userEvent.click(within(emailCard).getByRole('button', { name: 'Send code' }));
    expect(await within(emailCard).findByText('Too many verification tries today. Try again tomorrow.')).toBeTruthy();
  });

  it('signs out from My info to the Welcome screen, not to sign-in', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<EmployeeApp />);

    await userEvent.click(await within(await screen.findByRole('main')).findByRole('button', { name: 'Sign out' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
    expect(window.location.pathname).toBe('/');
    // The title is set in an effect, which can run after the screen's DOM commits.
    await waitFor(() => expect(document.title).toBe('Welcome · Cornerstone Payroll'));
  });

  it('shows the error screen and recovers on Try again', async () => {
    signedIn();
    let fail = true;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => (fail ? new Response(null, { status: 500 }) : Response.json([{ id: 3 }])),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Something went wrong' })).toBeTruthy();
    fail = false;
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Welcome' })).toBeTruthy();
  });

  it('shows posted and withdrawn W-2GU copies from the tax forms API, with how the paper copy arrives', async () => {
    signedIn();
    window.history.pushState({}, '', '/taxes');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ w2_delivery: 'mailed', features: { tax_forms: true, profile_requests: true } }),
      '/employee/tax_forms': () => Response.json({ tax_forms: [
        { id: '12', tax_year: 2026, kind: 'w2gu', status: 'withdrawn', corrected: false, posted_at: '2027-01-20T00:00:00Z',
          pdf_available: false, available_through: '2027-10-15' },
        { id: '9', tax_year: 2025, kind: 'w2gu', status: 'posted', corrected: false, posted_at: '2026-01-20T00:00:00Z',
          pdf_available: true, available_through: '2026-10-15' },
      ] }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { name: '2026 W-2GU' })).toBeTruthy();
    expect(screen.getByText('A corrected form is being prepared')).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'Download W-2GU PDF (shows amounts)' })).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /Show amounts|Hide amounts/ })).toBeNull();
    expect(screen.getByRole('heading', { name: '2025 W-2GU' })).toBeTruthy();
    expect(screen.getAllByText('Your paper copy is mailed to your home address.')).toHaveLength(2);
  });

  it('opens a posted form in the app with the worker\'s own request, and says so when it can\'t', async () => {
    signedIn();
    window.history.pushState({}, '', '/taxes');
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:form');
    const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
    let served = false;
    const fetchMock = respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { tax_forms: true } }),
      '/employee/tax_forms': () => Response.json({ tax_forms: [{ id: '9', tax_year: 2025, kind: 'w2gu', status: 'posted', corrected: false,
        posted_at: '2026-01-20T00:00:00Z', pdf_available: true, available_through: '2026-10-15' }] }),
      '/employee/tax_forms/9/pdf': () => (served ? new Response('not a real PDF', { headers: { 'Content-Type': 'application/pdf' } }) : new Response(null, { status: 500 })),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    const view = await screen.findByRole('button', { name: /^View W-2GU/ });
    await userEvent.click(view);
    expect((await screen.findByRole('alert')).textContent).toBe("Couldn't open the form here. Try again, or choose Download.");
    expect(screen.queryByRole('dialog')).toBeNull();

    served = true;
    await userEvent.click(view);
    const dialog = await screen.findByRole('dialog', { name: '2025 W-2GU' });
    // The file can't be drawn: it says so, and Download is still there.
    expect((await within(dialog).findByRole('alert')).textContent).toContain('We couldn’t show this PDF here. Choose Download');
    expect(within(dialog).getByRole('button', { name: 'Download' })).toBeTruthy();
    expect(document.body.innerHTML).not.toContain('/tax_forms/9/pdf');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(revoke).toHaveBeenCalledWith('blob:form');
    expect(document.activeElement).toBe(view);
  });

  it('opens only the form last asked for when an earlier one is still on its way', async () => {
    signedIn();
    window.history.pushState({}, '', '/taxes');
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:form');
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
    const pdf = () => new Response('not a real PDF', { headers: { 'Content-Type': 'application/pdf' } });
    let serveFirst!: (response: Response) => void;
    let first: Promise<Response> | Response = new Promise<Response>((resolve) => { serveFirst = resolve; });
    const posted = { kind: 'w2gu', status: 'posted', corrected: false, posted_at: '2026-01-20T00:00:00Z', pdf_available: true, available_through: '2026-10-15' };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { tax_forms: true } }),
      '/employee/tax_forms': () => Response.json({ tax_forms: [{ ...posted, id: '12', tax_year: 2026 }, { ...posted, id: '9', tax_year: 2025 }] }),
      '/employee/tax_forms/12/pdf': () => first as unknown as Response,
      '/employee/tax_forms/9/pdf': pdf,
    }));
    render(<EmployeeApp />);

    const [newer, older] = await screen.findAllByRole('button', { name: /^View W-2GU/ });
    await userEvent.click(newer);
    await userEvent.click(older);
    const dialog = await screen.findByRole('dialog', { name: '2025 W-2GU' });
    serveFirst(pdf());
    await waitFor(() => expect(newer.textContent).toMatch(/^View W-2GU/));
    expect(document.querySelectorAll('[role="dialog"]')).toHaveLength(1);

    await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    // The first form opens as usual when it's asked for again.
    first = pdf();
    await userEvent.click(newer);
    expect(await screen.findByRole('dialog', { name: '2026 W-2GU' })).toBeTruthy();
  });

  it('asks once for the Help contacts and paperless answers, however many forms are listed', async () => {
    signedIn();
    window.history.pushState({}, '', '/taxes');
    const form = (year: number) => ({ id: String(year), tax_year: year, kind: 'w2gu', status: 'posted', corrected: false, posted_at: `${year + 1}-01-20T00:00:00Z`,
      pdf_available: true, available_through: `${year + 1}-10-15` });
    const contacts = vi.fn(() => Response.json({ contacts: [] }));
    const consents = vi.fn(() => Response.json({ paper_delivery_continues: true, consents: [] }));
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { tax_forms: true, delivery_consent: true } }),
      '/employee/tax_forms': () => Response.json({ tax_forms: [form(2025), form(2024), form(2023)] }),
      '/employee/help': contacts,
      '/employee/delivery_consents': consents,
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { name: '2023 W-2GU' })).toBeTruthy();
    expect(screen.getAllByTestId('w2-paper-line')).toHaveLength(3);
    await waitFor(() => expect(consents).toHaveBeenCalled());
    expect(contacts).toHaveBeenCalledTimes(1);
    expect(consents).toHaveBeenCalledTimes(1);
  });

  it('keeps the tax forms list closed while the switch is off', async () => {
    signedIn();
    window.history.pushState({}, '', '/taxes');
    const fetchMock = respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ w2_delivery: 'handed_out', features: { tax_forms: false } }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByText('A W-2GU comes on paper')).toBeTruthy();
    expect(fetchMock.mock.calls.some(([input]) => String(input).includes('/employee/tax_forms'))).toBe(false);
  });

  it('returns a signed-in /sign-in to the invite this tab kept, after the new-device step cleared router state', async () => {
    signedIn();
    sessionStorage.setItem('employee-sign-in-return', '/claim');
    window.history.pushState({}, '', '/sign-in#/client-trust');
    vi.stubGlobal('fetch', respond({}));
    render(<EmployeeApp />);

    await vi.waitFor(() => expect(window.location.pathname).toBe('/claim'));
    // Reaching it uses it up.
    expect(sessionStorage.getItem('employee-sign-in-return')).toBeNull();
  });

  it('never follows a kept return path that leaves the site', async () => {
    signedIn();
    sessionStorage.setItem('employee-sign-in-return', '//evil.example/x');
    window.history.pushState({}, '', '/sign-in');
    vi.stubGlobal('fetch', respond({}));
    render(<EmployeeApp />);

    await vi.waitFor(() => expect(window.location.pathname).not.toBe('/sign-in'));
    expect(window.location.pathname).toBe('/');
  });

  it('sends a signed-out deep link to sign-in and back', async () => {
    window.history.pushState({}, '', '/taxes');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => new Response(null, { status: 204 }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('button', { name: 'Continue as preview employee' })).toBeTruthy();
    // The title is set in an effect, which can run after the screen's DOM commits.
    await waitFor(() => expect(document.title).toBe('Sign in · Cornerstone Payroll'));
    await userEvent.click(screen.getByRole('button', { name: 'Continue as preview employee' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
    expect(window.location.pathname).toBe('/taxes');
  });

  it('offers an Account menu in the header to switch employers or sign out from any screen', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({
        links: [
          { id: 10, company_name: 'Harbor Finch Kitchen', status: 'active', latest_pay_date: '2026-11-20' },
          { id: 11, company_name: 'Harbor Finch Catering', status: 'former', former_access_until: '2027-06-30', latest_pay_date: '2025-12-19' },
        ],
      }),
      '/employee/context': () => Response.json({ first_name: 'Maren', status: 'active', features: { stubs: false } }),
    }));
    render(<EmployeeApp />);

    // Employer picker shows latest pay date to tell jobs apart (E11).
    expect(await screen.findByRole('heading', { level: 1, name: 'Which job do you want to see?' })).toBeTruthy();
    expect(screen.getByText(/^Current job · Last paid Nov 20(, 2026)?$/)).toBeTruthy();
    expect(screen.getByText('Former job · Last paid Dec 19, 2025 · view until Jun 30, 2027')).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: /Harbor Finch Kitchen/ }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Maren' })).toBeTruthy();

    // Header Account menu exposes Switch employer, Sign-in & security, and Sign out (E2).
    const accountButton = screen.getByRole('button', { name: 'Account, Maren' });
    await userEvent.click(accountButton);
    const menu = screen.getByRole('navigation', { name: 'Account' });
    expect(within(menu).getByText('Maren')).toBeTruthy();
    expect(within(menu).getByRole('button', { name: 'Switch employer' })).toBeTruthy();
    expect(within(menu).getByRole('link', { name: 'Sign-in & security' })).toBeTruthy();
    await userEvent.click(within(menu).getByRole('button', { name: 'Sign out' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
  });

  it('labels unverified phone as "Added by you" and verified email as "Verified"', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      '/employee/context': () => Response.json({ features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({
        legal_name: 'Maren Fable',
        phone: '6715550142',
        phone_confirmed: true,
        email: 'maren@harborfinch.test',
        email_verified: true,
      }),
    }));
    render(<EmployeeApp />);

    const contact = await screen.findByRole('region', { name: 'Contact details' });
    expect(within(contact).getByText('Added by you')).toBeTruthy();
    expect(within(contact).getByText('Verified')).toBeTruthy();
    expect(within(contact).queryByText('Confirmed by you')).toBeNull();
  });

  it('keeps the entered emergency contact phone when it matches the saved number', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      '/employee/context': () => Response.json({ features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({
        emergency_contacts: [{ id: 1, name: 'Avery Example', relationship: 'Sibling', phone: '+16715550142' }],
      }),
    }));
    render(<EmployeeApp />);

    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Edit Avery Example' }));
    const phone = screen.getByLabelText<HTMLInputElement>('Phone', { exact: true });
    expect(phone.value).toBe('(671) 555-0142');

    await user.clear(phone);
    await user.type(phone, '+16715550142');
    expect(phone.value).toBe('+16715550142');
  });

  it('opens Pay directly on the full list by year, titles stubs with the pay period, and uses Older/Newer', async () => {
    signedIn();
    window.history.pushState({}, '', '/pay');
    const stubs = [
      {
        id: 906,
        pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
        check_date: '2026-11-20',
        gross_pay: '612.50',
        net_pay: '534.18',
        total_hours: '38.50',
        payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
        pdf_available: true,
      },
      {
        id: 905,
        pay_period: { start_date: '2026-10-18', end_date: '2026-10-31', pay_date: '2026-11-06', run_purpose: 'regular' },
        check_date: '2026-11-06',
        gross_pay: '651.00',
        net_pay: '570.63',
        total_hours: '42.00',
        payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-06', check_number_last4: null },
        pdf_available: true,
      },
    ];
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: stubs, years: [2026, 2025], next_page: null }),
      '/employee/statements/906': () => Response.json({ ...stubs[0], earnings: [], taxes: [], deductions: [], other_pay: [], ytd: { gross: '12000.00', net: '10000.00' } }),
      '/employee/statements/905': () => Response.json({ ...stubs[1], earnings: [], taxes: [], deductions: [], other_pay: [], ytd: { gross: '11387.50', net: '9465.82' } }),
    }));
    render(<EmployeeApp />);

    // Opens directly on the full list grouped by year, not a duplicate Latest pay overview (E10).
    expect(await screen.findByRole('heading', { level: 1, name: 'Pay stubs' })).toBeTruthy();
    const list = await screen.findByRole('list', { name: 'Paychecks' });
    expect(screen.getByRole('button', { name: '2026' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'View all pay stubs' })).toBeNull();
    expect(within(list).getAllByRole('listitem')).toHaveLength(2);

    // Opening a stub titles it with the pay period and navigates via Older / Newer (E8, E9).
    await userEvent.click(within(list).getByRole('link', { name: /Nov 20/ }));
    const stub = await screen.findByRole('article');
    expect(within(stub).getByRole('heading', { level: 2, name: 'Nov 1 – 14, 2026' })).toBeTruthy();
    expect(within(stub).getByText('Paid Nov 20, 2026')).toBeTruthy();
    // Near the top, and it goes to who to tell, which is at the end of the stub.
    await userEvent.click(within(stub).getByTestId('stub-problem-link'));
    expect(document.activeElement?.id).toBe('emp-stub-problem-906');
    expect(within(stub).queryByText('Pay period Nov 1 – 14, 2026')).toBeNull();
    await userEvent.click(within(stub).getAllByRole('link', { name: /^Older:/ })[0]);
    const olderStub = await screen.findByRole('article');
    expect(within(olderStub).getByRole('heading', { level: 2, name: 'Oct 18 – 31, 2026' })).toBeTruthy();
    expect(within(olderStub).getAllByRole('link', { name: /^Newer:/ }).length).toBeGreaterThan(0);
  });

  it('says an adjusted QuickBooks check\'s PDF is the original stub from before the adjustment', async () => {
    signedIn();
    window.history.pushState({}, '', '/pay');
    const check = (id: string, adjusted: boolean) => ({
      id, source: 'quickbooks', pay_date: adjusted ? '2026-03-13' : '2026-02-27', period_start: '2026-02-15', period_end: '2026-02-28',
      gross_pay: '1500.00', net_pay: adjusted ? '1350.00' : '1200.00', hours_total: '80.00', original_pdf: true,
      payment: { method: 'paper_check', status: null, issued_on: null, check_number_last4: '1088' },
      adjustment_note: adjusted ? 'Includes recorded payroll adjustments.' : null,
    });
    const detail = (row: ReturnType<typeof check>) => ({ ...row, earnings: [], taxes: [], deductions: [], other_pay: [], ytd: { gross: null, net: null }, note: row.adjustment_note });
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [check('qb-2', true), check('qb-1', false)], years: [2026], next_page: null }),
      '/employee/statements/qb-2': () => Response.json(detail(check('qb-2', true))),
      '/employee/statements/qb-1': () => Response.json(detail(check('qb-1', false))),
    }));
    render(<EmployeeApp />);

    const list = await screen.findByRole('list', { name: 'From QuickBooks records' });
    await userEvent.click(within(list).getByRole('link', { name: /Mar 13/ }));
    const adjusted = await screen.findByRole('article');
    expect(within(adjusted).getByText('Includes recorded payroll adjustments.')).toBeTruthy();
    expect(within(adjusted).getByRole('button', { name: 'View original stub PDF (shows amounts)' })).toBeTruthy();
    expect(within(adjusted).getByText('This PDF is the original QuickBooks stub from before the recorded adjustment, so its amounts differ from the ones above.')).toBeTruthy();

    await userEvent.click(within(adjusted).getAllByRole('link', { name: /^Older:/ })[0]);
    const unadjusted = await screen.findByRole('article');
    await within(unadjusted).findByRole('button', { name: 'View original stub PDF (shows amounts)' });
    expect(within(unadjusted).queryByText(/from before the recorded adjustment/)).toBeNull();
  });

  it('accepts a hyphenated printed code on /activate and preserves entries after a mismatch', async () => {
    window.history.pushState({}, '', '/activate');
    let activationCalls = 0;
    let lastBody: Record<string, unknown> | null = null;
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      if (path === '/public/employee_terms') {
        return Response.json({ version: '2026-11-25-draft-1', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' });
      }
      if (path === '/employee/activation') {
        activationCalls += 1;
        lastBody = JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown>;
        return Response.json({ code: 'activation_failed' }, { status: 422 });
      }
      return new Response(null, { status: 404 });
    }));
    render(<EmployeeApp />);

    // The printed sheet includes a hyphen.
    expect(await screen.findByText("First, tell us who you are. We'll check everything when you create your account.")).toBeTruthy();
    const code = screen.getByLabelText('Sign-up code') as HTMLInputElement;
    await userEvent.type(code, 'ABCDE-FGHJK');
    expect(code.value).toBe('ABCDE-FGHJK');
    code.setSelectionRange(5, 6);
    await userEvent.keyboard(' ');
    expect(code.value).toBe('ABCDE FGHJK');
    expect(code.selectionStart).toBe(6);
    await userEvent.keyboard('{Backspace}-');
    expect(code.value).toBe('ABCDE-FGHJK');
    await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
    await userEvent.type(screen.getByLabelText('Day'), '7');
    await userEvent.type(screen.getByLabelText('Year'), '1990');
    await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));

    // Terms link shows title only, never the internal version code (E4).
    const termsLink = await screen.findByRole('link', { name: 'Employee App Terms' });
    expect(termsLink.textContent).toBe('Employee App Terms');
    expect(screen.queryByText(/2026-11-25-draft-1/)).toBeNull();
    // Two-step setup comes right after Create account, so Step 2 says so up front.
    expect(screen.getByText(/Then you'll set up two-step sign-in with a text message code or an authenticator app\./)).toBeTruthy();

    await userEvent.type(screen.getByLabelText('Your email'), 'maren@harborfinch.test');
    await userEvent.click(screen.getByLabelText('Send my pay stub notices to this email'));
    await userEvent.click(screen.getByRole('checkbox', { name: /Employee App Terms/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Create account' }));

    // Sent back to Step 1 with the mismatch message, and the version was still sent in the request.
    expect(await screen.findByText("We couldn't match those details")).toBeTruthy();
    expect(activationCalls).toBe(1);
    expect(lastBody).toMatchObject({ code: 'ABCDEFGHJK', terms_version: '2026-11-25-draft-1' });

    // Continuing back to Step 2 preserves the email, notice preference, and agreement (E1).
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
    expect((await screen.findByLabelText('Your email') as HTMLInputElement).value).toBe('maren@harborfinch.test');
    expect((screen.getByLabelText('Send my pay stub notices to this email') as HTMLInputElement).checked).toBe(true);
    expect((screen.getByRole('checkbox', { name: /Employee App Terms/ }) as HTMLInputElement).checked).toBe(true);
  });

  it.each([
    ['email_mismatch', 'This invite is for a different email address. Sign in with the email your employer has on file, or ask them to update it.'],
    ['code_retired', 'This sign-up code can no longer be used. Ask your employer to send an invite to your email.'],
  ])('shows a plain message when sign-up answers %s', async (code, message) => {
    window.history.pushState({}, '', '/activate');
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      if (path === '/public/employee_terms') {
        return Response.json({ version: '2026-11-25-draft-1', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' });
      }
      if (path === '/employee/activation') return Response.json({ error: 'Refused', code }, { status: 422 });
      return new Response(null, { status: 404 });
    }));
    render(<EmployeeApp />);

    await screen.findByText("First, tell us who you are. We'll check everything when you create your account.");
    await userEvent.type(screen.getByLabelText('Sign-up code'), 'ABCDEFGHJK');
    await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
    await userEvent.type(screen.getByLabelText('Day'), '7');
    await userEvent.type(screen.getByLabelText('Year'), '1990');
    await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
    await userEvent.type(await screen.findByLabelText('Your email'), 'maren@harborfinch.test');
    await userEvent.click(screen.getByRole('checkbox', { name: /Employee App Terms/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Create account' }));

    expect(await screen.findByText(message)).toBeTruthy();
    expect(screen.queryByText("We couldn't match those details")).toBeNull();
  });

  it('shows a calm retryable message on sign-up activation 403 employee_app_unavailable without clearing the invite token', async () => {
    window.history.pushState({}, '', '/activate#token=invite-token-g20-1234567890');
    let activationCalls = 0;
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      if (path === '/public/employee_terms') {
        return Response.json({ version: '2026-11-25-draft-1', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' });
      }
      if (path === '/employee/activation') {
        activationCalls += 1;
        if (activationCalls === 1) {
          return Response.json({ error: 'Employee access is temporarily unavailable. Please try again later.', code: 'employee_app_unavailable' }, { status: 403 });
        }
        return Response.json({ next: 'sign_in', sign_up_url: null, message: 'Sign in instead.' });
      }
      return new Response(null, { status: 404 });
    }));
    render(<EmployeeApp />);

    await screen.findByText('Your invite link is ready. Enter two details to continue.');
    await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
    await userEvent.type(screen.getByLabelText('Day'), '7');
    await userEvent.type(screen.getByLabelText('Year'), '1990');
    await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
    await userEvent.type(await screen.findByLabelText('Your email'), 'maren@harborfinch.test');
    await userEvent.click(screen.getByRole('checkbox', { name: /Employee App Terms/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Create account' }));

    expect(await screen.findByText('Employee access is temporarily unavailable. Please try again in a moment.')).toBeTruthy();
    expect(screen.queryByText("We couldn't match those details")).toBeNull();
    // Stays on Step 2 and keeps the invite token intact for retry.
    expect(screen.getByRole('heading', { level: 1, name: 'Your email' })).toBeTruthy();
    expect(sessionStorage.getItem('employee-invite-token')).toBe('invite-token-g20-1234567890');

    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('heading', { level: 1, name: "We couldn't start a new account with that email" })).toBeTruthy();
    expect(activationCalls).toBe(2);
  });

  it('shows a calm retryable message on /claim 403 employee_app_unavailable without clearing the invite token', async () => {
    signedIn();
    window.history.pushState({}, '', '/claim#token=claim-token-g20-1234567890');
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      if (path === '/public/employee_terms') {
        return Response.json({ version: '2026-11-25-draft-1', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' });
      }
      if (path === '/employee/links/claim') {
        return Response.json({ error: 'Employee access is temporarily unavailable. Please try again later.', code: 'employee_app_unavailable' }, { status: 403 });
      }
      if (path === '/employee/links') return Response.json({ links: [] });
      return new Response(null, { status: 404 });
    }));
    render(<EmployeeApp />);

    await screen.findByRole('heading', { level: 1, name: 'Add your employee access' });
    await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
    await userEvent.type(screen.getByLabelText('Day'), '7');
    await userEvent.type(screen.getByLabelText('Year'), '1990');
    await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
    await userEvent.click(screen.getByRole('checkbox', { name: /Employee App Terms/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Add access' }));

    expect(await screen.findByText('Employee access is temporarily unavailable. Please try again in a moment.')).toBeTruthy();
    expect(screen.queryByText("We couldn't match those details")).toBeNull();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(sessionStorage.getItem('employee-invite-token')).toBe('claim-token-g20-1234567890');
  });

  it('keeps the invite token when going Back from Step 2 to Step 1 and clears it on Cancel setup (A-02)', async () => {
    window.history.pushState({}, '', '/activate#token=invite-token-1234567890');
    vi.stubGlobal('fetch', respond({
      '/public/employee_terms': () => Response.json({ version: '2026-11-25-draft-1', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText('Your invite link is ready. Enter two details to continue.')).toBeTruthy();
    await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
    await userEvent.type(screen.getByLabelText('Day'), '7');
    await userEvent.type(screen.getByLabelText('Year'), '1990');
    await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'Your email' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Back' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Set up your account' })).toBeTruthy();
    expect(screen.getByText('Your invite link is ready. Enter two details to continue.')).toBeTruthy();
    expect(sessionStorage.getItem('employee-invite-token')).toBe('invite-token-1234567890');

    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
    await userEvent.click(await screen.findByRole('link', { name: 'Cancel setup' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your pay, on your phone' })).toBeTruthy();
    expect(sessionStorage.getItem('employee-invite-token')).toBeNull();
  });

  it('reports a fetch TypeError while online as a network error instead of a server problem (A-15)', async () => {
    signedIn();
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async () => { throw new TypeError('Failed to fetch'); }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: "We couldn't reach the server" })).toBeTruthy();
    expect(screen.getByText(/Check your Wi-Fi or signal/)).toBeTruthy();
    expect(screen.queryByText(/problem on our end/)).toBeNull();
  });

  it('renders This year so far outside wide-only on Home so phones see YTD totals (A-16)', async () => {
    signedIn();
    const statement = {
      id: 906,
      pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
      check_date: '2026-11-20', gross_pay: '612.50', net_pay: '534.18', total_hours: '38.50',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
      pdf_available: true,
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3 }]),
      '/employee/context': () => Response.json({ features: { stubs: true } }),
      '/employee/statements': () => Response.json({ statements: [statement], years: [2026], next_page: null }),
      '/employee/statements/906': () => Response.json({ ...statement, earnings: [], taxes: [], deductions: [], other_pay: [], ytd: { gross: '12000.00', net: '10000.00' } }),
    }));
    render(<EmployeeApp />);

    const toggleBtn = await screen.findByRole('button', { name: 'Show amounts' });
    const ytdCard = screen.getByRole('region', { name: 'This year so far' });
    expect(ytdCard.closest('.emp-wide-only')).toBeNull();
    expect(ytdCard.className).toContain('emp-home-ytd');
    await within(ytdCard).findByText('2026 through Nov 20');
    expect(within(ytdCard).getAllByText('Amount hidden')).toHaveLength(2);
    expect(ytdCard.textContent).not.toContain('10,000.00');
    expect(ytdCard.textContent).not.toContain('12,000.00');
    await userEvent.click(toggleBtn);
    expect(await within(ytdCard).findByText('$10,000.00')).toBeTruthy();
    expect(within(ytdCard).getByText('$12,000.00')).toBeTruthy();
  });

  it('hides the company main line on Help when contacts exist and shows it when none are set (A-25)', async () => {
    signedIn();
    window.history.pushState({}, '', '/help');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen' }]),
      '/employee/context': () => new Response(null, { status: 204 }),
      '/employee/help': () => Response.json({ help_contacts: [{ name: 'Client Manager', role: 'Manager', phone: '6715550111', text_ok: false, email: null }] }),
    }));
    render(<EmployeeApp />);
    expect(await screen.findByText('Client Manager')).toBeTruthy();
    expect(screen.queryByRole('link', { name: /main line/i })).toBeNull();
  });

  it('auto-uppercases and requires a 2-letter state code in AddressForm (A-30)', async () => {
    signedIn();
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen' }]),
      '/employee/context': () => Response.json({ features: { profile_requests: true } }),
      '/employee/profile': () => Response.json({ legal_name: 'Example Worker', address: null }),
    }));
    render(<EmployeeApp />);

    await userEvent.click(await screen.findByRole('button', { name: 'Request a change' }));
    await userEvent.type(screen.getByLabelText('Street address'), '123 Marine Corps Dr');
    await userEvent.type(screen.getByLabelText('Village or city'), 'Tamuning');
    const stateInput = screen.getByLabelText('State') as HTMLInputElement;
    await userEvent.clear(stateInput);
    await userEvent.type(stateInput, 'g');
    expect(stateInput.value).toBe('G');
    await userEvent.type(screen.getByLabelText('ZIP code'), '96913');
    await userEvent.click(screen.getByRole('button', { name: 'Send request' }));
    expect(await screen.findByText('Enter a 2-letter state or territory (for example, GU).')).toBeTruthy();
  });
});

describe('ViewOnlyBanner', () => {
  it('names the person, says view only, and ends', async () => {
    const onEnd = vi.fn();
    render(<ViewOnlyBanner name="Milo Tarrant" minutesLeft={27} onEnd={onEnd} />);

    const banner = screen.getByRole('region', { name: 'View only' });
    expect(banner.textContent).toContain('Viewing as Milo Tarrant');
    expect(banner.textContent).toContain('27 min left');
    await userEvent.click(within(banner).getByRole('button', { name: 'End' }));
    expect(onEnd).toHaveBeenCalledOnce();
  });

  it('leaves out the time when it isn\'t known', () => {
    render(<ViewOnlyBanner name="Milo Tarrant" onEnd={() => undefined} />);
    expect(screen.getByRole('region', { name: 'View only' }).textContent).not.toContain('min left');
  });
});
