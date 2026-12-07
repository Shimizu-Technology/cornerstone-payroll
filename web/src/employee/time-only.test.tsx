// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// config.ts reads the Clerk key once, when it loads. Clear it before the app
// is imported, so a key in a developer's web/.env can't switch these tests to Clerk.
vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { parseWorkspaces } from './time-only-contracts';

type Handler = (init?: RequestInit) => Response | Promise<Response>;

function respond(routes: Record<string, Handler>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const url = new URL(String(input), 'http://localhost');
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const handler = routes[`${init?.method ?? 'GET'} ${path}`] ?? routes[path];
    return handler ? handler(init) : new Response(null, { status: 404 });
  });
}

const GRANT = { id: '71', company_name: 'Harbor Practice', demo: false };
const TIME_STATE = {
  grant: GRANT,
  purpose: 'costing',
  limits: { earliest_work_date: '2026-11-07', latest_work_date: '2026-12-08', max_minutes: 1440 },
  entries: [{ id: '5', work_date: '2026-12-07', minutes: 45, description: 'Client call prep', submitted_at: '2026-12-07T09:00:00Z' }],
};

const fetchMockCalls = (path: string): number => vi.mocked(fetch).mock.calls.filter(([url]) => String(url).endsWith(path)).length;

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

describe('time-only contributor', () => {
  it('lands on time entry without an employee link and submits time for costing', async () => {
    signedIn();
    const posted: Array<{ headers: HeadersInit | undefined; body: unknown }> = [];
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [] }),
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT] }),
      'GET /employee/time_only': () => Response.json(TIME_STATE),
      'POST /employee/time_only/entries': (init) => {
        posted.push({ headers: init?.headers, body: JSON.parse(String(init?.body)) });
        return Response.json(
          { entry: { id: '6', work_date: '2026-12-08', minutes: 90, description: 'Bookkeeping review', submitted_at: '2026-12-08T01:00:00Z' } },
          { status: 201 },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Time for costing' })).toBeTruthy();
    expect(window.location.pathname).toBe('/time');
    expect(await screen.findByText(/used for client costing only/)).toBeTruthy();
    expect(screen.getByText('Client call prep')).toBeTruthy();
    expect(screen.queryByRole('navigation', { name: 'Main' })).toBeNull();
    expect(screen.queryByRole('link', { name: /My pay|Staff console/ })).toBeNull();
    // On the shared host the grant's company names the app, never the platform.
    await waitFor(() => expect(document.title).toBe("Time for costing · Harbor Practice's employee app"));
    expect(document.body.textContent).not.toMatch(/Cornerstone/i);

    const readCall = fetchMock.mock.calls.find(([url, init]) => String(url).endsWith('/employee/time_only') && init?.method === 'GET');
    expect(readCall?.[1]?.headers).toMatchObject({ 'X-Time-Only-Grant-Id': '71' });
    expect(readCall?.[1]?.headers).not.toHaveProperty('X-Employee-Link-Id');

    await userEvent.type(screen.getByLabelText('Hours'), '1');
    await userEvent.type(screen.getByLabelText('Minutes'), '30');
    await userEvent.type(screen.getByLabelText('What did you work on?'), 'Bookkeeping review');
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));

    expect(await screen.findByText('Saved 1 h 30 min for Tue, Dec 8.')).toBeTruthy();
    const list = screen.getByRole('list', { name: 'Submitted time' });
    expect(within(list).getAllByRole('listitem').map((item) => item.textContent)).toEqual([
      'Tue, Dec 8Bookkeeping review1 h 30 min',
      'Mon, Dec 7Client call prep45 min',
    ]);
    expect(posted).toHaveLength(1);
    expect(posted[0].headers).toMatchObject({ 'X-Time-Only-Grant-Id': '71' });
    expect(posted[0].body).toMatchObject({ work_date: '2026-12-08', minutes: 90, description: 'Bookkeeping review' });
    expect(fetchMock.mock.calls.some(([url]) => /\/employee\/(context|statements|clock)/.test(String(url)))).toBe(false);
  });

  it('reuses the entry key when a lost response is retried, and uses a new key after an edit', async () => {
    signedIn();
    window.history.pushState({}, '', '/time');
    const keys: string[] = [];
    let fail = true;
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT] }),
      'GET /employee/time_only': () => Response.json({ ...TIME_STATE, entries: [] }),
      'POST /employee/time_only/entries': (init) => {
        keys.push((JSON.parse(String(init?.body)) as { action_key: string }).action_key);
        if (fail) {
          fail = false;
          throw new TypeError('Failed to fetch');
        }
        return Response.json({ entry: { id: '7', work_date: '2026-12-08', minutes: 20, description: 'Review', submitted_at: '' } }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);

    await userEvent.type(await screen.findByLabelText('Minutes'), '20');
    await userEvent.type(screen.getByLabelText('What did you work on?'), 'Review');
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));
    expect(await screen.findByText(/Your entry is still here/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));
    expect(await screen.findByText('Saved 20 min for Tue, Dec 8.')).toBeTruthy();
    expect(keys).toHaveLength(2);
    expect(keys[1]).toBe(keys[0]);
  });

  it('explains when time entry is not set up and offers the other views', async () => {
    signedIn();
    window.history.pushState({}, '', '/time');
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: true, staff_console_url: 'https://payroll.example.test', time_only_grants: [] }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText("Time entry isn't set up for this sign-in")).toBeTruthy();
    expect(screen.getByRole('link', { name: 'My pay' }).getAttribute('href')).toBe('/');
    expect(screen.getByRole('link', { name: 'Staff console' }).getAttribute('href')).toBe('https://payroll.example.test');
  });
});

describe('time-only contributor at more than one company', () => {
  const OTHER = { id: '72', company_name: 'Coral Ledger Partners', demo: false };

  it('switches between companies and submits to the chosen grant', async () => {
    signedIn();
    window.history.pushState({}, '', '/time');
    const posted: Array<HeadersInit | undefined> = [];
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT, OTHER] }),
      'GET /employee/time_only': (init) => {
        const grantId = (init?.headers as Record<string, string>)['X-Time-Only-Grant-Id'];
        const grant = grantId === '72' ? OTHER : GRANT;
        return Response.json({ ...TIME_STATE, grant, entries: [] });
      },
      'POST /employee/time_only/entries': (init) => {
        posted.push(init?.headers);
        return Response.json({ entry: { id: '9', work_date: '2026-12-08', minutes: 15, description: 'Ledger tie-out', submitted_at: '' } }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);

    const picker = await screen.findByLabelText('Company');
    expect(picker.className).toContain('min-h-11');
    expect(within(picker).getAllByRole('option').map((option) => option.textContent)).toEqual(['Harbor Practice', 'Coral Ledger Partners']);
    expect(await screen.findByRole('heading', { name: 'Harbor Practice' })).toBeTruthy();

    await userEvent.selectOptions(picker, '72');
    expect(await screen.findByRole('heading', { name: 'Coral Ledger Partners' })).toBeTruthy();
    expect(window.location.search).toBe('?grant=72');

    await userEvent.type(screen.getByLabelText('Minutes'), '15');
    await userEvent.type(screen.getByLabelText('What did you work on?'), 'Ledger tie-out');
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));
    expect(await screen.findByText('Saved 15 min for Tue, Dec 8.')).toBeTruthy();
    expect(posted[0]).toMatchObject({ 'X-Time-Only-Grant-Id': '72' });
  });

  it('opens the company named in the link, and the first one for an unknown id', async () => {
    signedIn();
    window.history.pushState({}, '', '/time?grant=72');
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT, OTHER] }),
      'GET /employee/time_only': (init) => {
        const grantId = (init?.headers as Record<string, string>)['X-Time-Only-Grant-Id'];
        return Response.json({ ...TIME_STATE, grant: grantId === '72' ? OTHER : GRANT, entries: [] });
      },
    }));
    const view = render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { name: 'Coral Ledger Partners' })).toBeTruthy();
    view.unmount();

    window.history.pushState({}, '', '/time?grant=999');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { name: 'Harbor Practice' })).toBeTruthy();
  });
});

describe('time entry that is no longer available', () => {
  it('explains in plain words when the grant was revoked before the page loaded', async () => {
    signedIn();
    window.history.pushState({}, '', '/time');
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: 'https://payroll.example.test/app', time_only_grants: [GRANT] }),
      'GET /employee/time_only': () => new Response(null, { status: 404 }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText("Time entry isn't available for this sign-in anymore.")).toBeTruthy();
    const heading = screen.getByRole('heading', { level: 1, name: 'Time for costing' });
    expect(screen.queryByText('Something went wrong')).toBeNull();
    const main = within(document.getElementById('emp-main') as HTMLElement);
    expect(main.getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(main.getByRole('button', { name: 'Sign out' })).toBeTruthy();
    expect(main.getByRole('link', { name: 'Staff console' }).getAttribute('href')).toBe('https://payroll.example.test/app');
    await waitFor(() => expect(document.activeElement).toBe(heading));
  });

  it('shows the same message when the switch goes off while the page is open and the view reloads', async () => {
    signedIn();
    window.history.pushState({}, '', '/time');
    let switchedOff = false;
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT, { id: '72', company_name: 'Coral Ledger Partners', demo: false }] }),
      'GET /employee/time_only': () => (switchedOff ? new Response(null, { status: 404 }) : Response.json({ ...TIME_STATE, entries: [] })),
    }));
    render(<EmployeeApp />);

    const picker = await screen.findByLabelText('Company');
    switchedOff = true;
    await userEvent.selectOptions(picker, '72');
    expect(await screen.findByText("Time entry isn't available for this sign-in anymore.")).toBeTruthy();

    switchedOff = false;
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByLabelText('What did you work on?')).toBeTruthy();
  });

  it('keeps the entry and says it was not saved when the grant ends before submit', async () => {
    signedIn();
    window.history.pushState({}, '', '/time');
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT] }),
      'GET /employee/time_only': () => Response.json({ ...TIME_STATE, entries: [] }),
      'POST /employee/time_only/entries': () => new Response(null, { status: 404 }),
    }));
    render(<EmployeeApp />);

    await userEvent.type(await screen.findByLabelText('Minutes'), '20');
    await userEvent.type(screen.getByLabelText('What did you work on?'), 'Review');
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));
    expect(await screen.findByText("Time entry isn't available for this sign-in anymore. This entry wasn't saved.")).toBeTruthy();
    expect((screen.getByLabelText('What did you work on?') as HTMLTextAreaElement).value).toBe('Review');
  });
});

describe('time entry form', () => {
  async function openForm(post?: Handler): Promise<void> {
    signedIn();
    window.history.pushState({}, '', '/time');
    vi.stubGlobal('fetch', respond({
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: null, time_only_grants: [GRANT] }),
      'GET /employee/time_only': () => Response.json({ ...TIME_STATE, entries: [] }),
      ...(post ? { 'POST /employee/time_only/entries': post } : {}),
    }));
    render(<EmployeeApp />);
    await screen.findByLabelText('What did you work on?');
  }

  it('asks for a new key after the API refuses a reused one, so the next try saves', async () => {
    const keys: string[] = [];
    await openForm((init) => {
      keys.push((JSON.parse(String(init?.body)) as { action_key: string }).action_key);
      if (keys.length === 1) return Response.json({ code: 'time_entry_key_reused', error: 'Reused' }, { status: 409 });
      return Response.json({ entry: { id: '8', work_date: '2026-12-08', minutes: 30, description: 'Review', submitted_at: '' } }, { status: 201 });
    });

    await userEvent.type(screen.getByLabelText('Minutes'), '30');
    await userEvent.type(screen.getByLabelText('What did you work on?'), 'Review');
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));
    expect(await screen.findByText(/This entry changed while it was saving/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Submit time' }));
    expect(await screen.findByText('Saved 30 min for Tue, Dec 8.')).toBeTruthy();
    expect(keys).toHaveLength(2);
    expect(keys[1]).not.toBe(keys[0]);
  });

  it('refuses negative, fractional and out-of-range time and dates outside the allowed days', async () => {
    const post = vi.fn(() => Response.json({}, { status: 500 }));
    await openForm(post);
    const submit = (): Promise<void> => userEvent.click(screen.getByRole('button', { name: 'Submit time' }));

    await userEvent.type(screen.getByLabelText('Hours'), '-1');
    await userEvent.type(screen.getByLabelText('Minutes'), '90');
    await userEvent.type(screen.getByLabelText('What did you work on?'), 'Review');
    await submit();
    expect(await screen.findByText('Enter whole hours from 0 to 24.')).toBeTruthy();
    expect(screen.getByText('Enter whole minutes from 0 to 59.')).toBeTruthy();
    expect(screen.getByLabelText('Hours').getAttribute('aria-invalid')).toBe('true');

    await userEvent.clear(screen.getByLabelText('Hours'));
    await userEvent.type(screen.getByLabelText('Hours'), '1.5');
    await userEvent.clear(screen.getByLabelText('Minutes'));
    await submit();
    expect(await screen.findByText('Enter whole hours from 0 to 24.')).toBeTruthy();

    await userEvent.clear(screen.getByLabelText('Hours'));
    await userEvent.type(screen.getByLabelText('Hours'), '1');
    fireEvent.change(screen.getByLabelText('Work date'), { target: { value: '' } });
    await submit();
    expect(await screen.findByText('Choose the date you did the work.')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Work date'), { target: { value: '2026-10-01' } });
    await submit();
    expect(await screen.findByText('Choose a date from Sat, Nov 7 to Tue, Dec 8.')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Work date'), { target: { value: '2026-12-09' } });
    await submit();
    expect(await screen.findByText('Choose a date from Sat, Nov 7 to Tue, Dec 8.')).toBeTruthy();
    expect(post).not.toHaveBeenCalled();
  });

  it('offers a skip link to the main content and focuses the heading once the view loads', async () => {
    await openForm();
    const skip = screen.getByRole('link', { name: 'Skip to main content' });
    expect(skip.getAttribute('href')).toBe('#emp-main');
    expect(document.getElementById('emp-main')?.getAttribute('tabindex')).toBe('-1');
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { level: 1, name: 'Time for costing' })));
  });
});

describe('dual-role view switch', () => {
  it('offers the staff console and time entry from the employee app menu', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Harbor Practice', status: 'active' }] }),
      '/employee/context': () => new Response(null, { status: 204 }),
      '/employee/workspaces': () => Response.json({ employee_app: true, staff_console_url: 'https://payroll.example.test', time_only_grants: [GRANT] }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Welcome' })).toBeTruthy();
    // At every width the switch links live in the Account menu, beside Sign out.
    await waitFor(() => expect(document.querySelector('.emp-shell')?.getAttribute('data-switch')).toBe('true'));
    await userEvent.click(screen.getByRole('button', { name: /^Account/ }));
    const menu = screen.getByRole('navigation', { name: 'Account' });
    expect(within(menu).getByRole('link', { name: 'Staff console' }).getAttribute('href')).toBe('https://payroll.example.test');
    expect(within(menu).getByRole('link', { name: 'Time for costing' }).getAttribute('href')).toBe('/time');
  });

  it('shows no switch for an employee-only login, and a failed lookup never blocks the app', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Harbor Practice', status: 'active' }] }),
      '/employee/context': () => new Response(null, { status: 204 }),
      '/employee/workspaces': () => new Response(null, { status: 500 }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Welcome' })).toBeTruthy();
    await waitFor(() => expect(fetchMockCalls('/employee/workspaces')).toBeGreaterThan(0));
    expect(document.querySelector('.emp-shell')?.getAttribute('data-switch')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: /^Account/ }));
    expect(within(screen.getByRole('navigation', { name: 'Account' })).queryByRole('link', { name: 'Staff console' })).toBeNull();
  });

  it('offers a staff-only login its console on the unavailable screen', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [] }),
      '/employee/workspaces': () => Response.json({ employee_app: false, staff_console_url: 'https://payroll.example.test', time_only_grants: [] }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { name: "The employee app isn't available right now" })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open staff console' }).getAttribute('href')).toBe('https://payroll.example.test');
  });
});

describe('parseWorkspaces', () => {
  it('drops unsafe console links and malformed grants', () => {
    expect(parseWorkspaces({
      employee_app: 'yes',
      staff_console_url: 'javascript:alert(1)',
      time_only_grants: [GRANT, { id: 'x', company_name: 'Bad' }, null],
    })).toEqual({ employeeApp: false, staffConsoleUrl: null, timeOnlyGrants: [{ id: '71', companyName: 'Harbor Practice', demo: false }] });
    expect(parseWorkspaces(null)).toEqual({ employeeApp: false, staffConsoleUrl: null, timeOnlyGrants: [] });
  });
});
