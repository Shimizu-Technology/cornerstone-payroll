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
    const desktop = await screen.findByRole('navigation', { name: 'Switch view' });
    expect(within(desktop).getByRole('link', { name: 'Staff console' }).getAttribute('href')).toBe('https://payroll.example.test');
    expect(within(desktop).getByRole('link', { name: 'Time for costing' }).getAttribute('href')).toBe('/time');

    await userEvent.click(screen.getByRole('button', { name: /^Account/ }));
    const menu = screen.getByRole('navigation', { name: 'Account' });
    expect(within(menu).getByRole('link', { name: 'Staff console' }).getAttribute('href')).toBe('https://payroll.example.test');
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
    await waitFor(() => expect(screen.queryByRole('navigation', { name: 'Switch view' })).toBeNull());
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
