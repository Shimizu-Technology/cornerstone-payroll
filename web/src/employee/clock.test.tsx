// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';

interface RouteContext {
  method: string;
  body: Record<string, unknown> | null;
}

function respond(routes: Record<string, (ctx: RouteContext) => Response | Promise<Response>>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const method = (init?.method ?? 'GET').toUpperCase();
    const rawBody = typeof init?.body === 'string' ? JSON.parse(init.body) as Record<string, unknown> : null;
    const handler = routes[`${method} ${path}`] ?? routes[path];
    return handler ? handler({ method, body: rawBody }) : new Response(null, { status: 404 });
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

describe('employee phone clock UI', () => {
  it('stays hidden and makes no clock API calls when phone_clock is off', async () => {
    signedIn();
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 10, company_name: 'Switched Off Co', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { stubs: false } }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Ana' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Time clock' })).toBeNull();
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/employee/clock'))).toBe(false);
  });

  it('shows unavailable notice on /clock without API calls when phone_clock is off', async () => {
    signedIn();
    window.history.pushState({}, '', '/clock');
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 10, company_name: 'Switched Off Co', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { stubs: false } }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    expect(await screen.findByText('Time clock is not turned on for this employer.')).toBeTruthy();
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/employee/clock'))).toBe(false);
  });

  it('clocks in and out across Guam midnight and displays durable saved confirmation and overnight history', async () => {
    signedIn();
    const activeShift = {
      id: '701',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T22:30:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      punches: [
        {
          id: '901',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-05T22:30:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
        },
      ],
    };
    const completedShift = {
      ...activeShift,
      status: 'completed',
      clocked_out_at: '2026-12-06T06:15:00+10:00',
      clock_out_work_date: '2026-12-06',
      crosses_midnight: true,
      worked_seconds: 27900,
      punches: [
        ...activeShift.punches,
        {
          id: '902',
          punch_type: 'clock_out',
          capture_channel: 'phone',
          occurred_at: '2026-12-06T06:15:00+10:00',
          work_date: '2026-12-06',
          workweek_started_on: '2026-12-06',
          timezone: 'Pacific/Guam',
        },
      ],
    };

    let clockedIn = false;
    let clockedOut = false;

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 11, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({
        first_name: 'Ana',
        status: 'active',
        demo: true,
        features: { stubs: false, phone_clock: true },
      }),
      'GET /employee/clock': () => Response.json({
        status: clockedIn && !clockedOut ? 'working' : 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: clockedIn ? '2026-12-06T06:15:00+10:00' : '2026-12-05T22:30:00+10:00',
        local_date: clockedIn ? '2026-12-06' : '2026-12-05',
        active_shift: clockedIn && !clockedOut ? activeShift : null,
        recent_shifts: clockedOut ? [completedShift] : clockedIn ? [activeShift] : [],
      }),
      'POST /employee/clock/in': ({ body }) => {
        clockedIn = true;
        return Response.json({
          action: 'clock_in',
          action_key: body?.action_key,
          saved: true,
          status: 'working',
          timezone: 'Pacific/Guam',
          punch: activeShift.punches[0],
          shift: activeShift,
        }, { status: 201 });
      },
      'POST /employee/clock/out': ({ body }) => {
        clockedOut = true;
        return Response.json({
          action: 'clock_out',
          action_key: body?.action_key,
          saved: true,
          status: 'completed',
          timezone: 'Pacific/Guam',
          punch: completedShift.punches[1],
          shift: completedShift,
        }, { status: 200 });
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect((await within(clockCard).findByTestId('clock-status-chip')).textContent).toBe('Clocked out');

    await userEvent.click(within(clockCard).getByRole('button', { name: 'Clock in' }));
    expect(await within(clockCard).findByText(/Clocked in — saved at/)).toBeTruthy();
    expect(within(clockCard).getByTestId('clock-status-chip').textContent).toBe('Clocked in');

    await userEvent.click(within(clockCard).getByRole('button', { name: 'Clock out' }));
    expect(await within(clockCard).findByText(/Clocked out — saved at.*7h 45m \(overnight shift\)/)).toBeTruthy();

    await userEvent.click(within(clockCard).getByRole('link', { name: 'View time history' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Time clock' })).toBeTruthy();
    const shiftsList = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(shiftsList).getByText('Overnight')).toBeTruthy();
    expect(within(shiftsList).getByText(/7h 45m/)).toBeTruthy();
  });

  it('reuses the exact same action_key when retrying after a lost response', async () => {
    signedIn();
    const seenKeys: string[] = [];
    let attempt = 0;

    const savedShift = {
      id: '702',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T09:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      punches: [
        {
          id: '903',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-05T09:00:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
        },
      ],
    };

    let savedOnServer = false;

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 12, company_name: 'Harbor Test Co', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: savedOnServer ? 'working' : 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T09:00:00+10:00',
        local_date: '2026-12-05',
        active_shift: savedOnServer ? savedShift : null,
        recent_shifts: savedOnServer ? [savedShift] : [],
      }),
      'POST /employee/clock/in': ({ body }) => {
        seenKeys.push(String(body?.action_key ?? ''));
        attempt += 1;
        savedOnServer = true;
        if (attempt === 1) {
          throw new TypeError('Failed to fetch');
        }
        return Response.json(
          {
            action: 'clock_in',
            action_key: body?.action_key,
            saved: true,
            status: 'working',
            timezone: 'Pacific/Guam',
            punch: savedShift.punches[0],
            shift: savedShift,
          },
          { status: 201, headers: { 'X-Idempotent-Replay': 'true' } },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const clockInButton = await screen.findByRole('button', { name: 'Clock in' });
    await userEvent.click(clockInButton);

    expect(await screen.findByText(/We couldn't confirm whether your punch saved/)).toBeTruthy();
    const retryButton = screen.getByRole('button', { name: 'Retry clock in' });
    await userEvent.click(retryButton);

    expect(await screen.findByText(/Clock-in already saved.*No duplicate punch was created/)).toBeTruthy();
    expect(seenKeys).toHaveLength(2);
    expect(seenKeys[0]).toBeTruthy();
    expect(seenKeys[1]).toBe(seenKeys[0]);
  });

  it('hides clock buttons for read-only former employees while showing saved history', async () => {
    signedIn();
    window.history.pushState({}, '', '/clock');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 13, company_name: 'Harbor Test Co', status: 'former', former_access_until: '2027-01-01' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'former', former_access_until: '2027-01-01', features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: false,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T09:00:00+10:00',
        local_date: '2026-12-05',
        active_shift: null,
        recent_shifts: [],
      }),
    }));

    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Time clock' })).toBeTruthy();
    expect(await screen.findByText('No active shift right now.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Clock in|Clock out/ })).toBeNull();
  });

  it('refreshes and shows active shift evidence when a conflicting clock-in returns 409', async () => {
    signedIn();
    let getCalls = 0;
    const activeShift = {
      id: '709',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      punches: [
        {
          id: '909',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-05T08:00:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
        },
      ],
    };

    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 14, company_name: 'Harbor Test Co', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        getCalls += 1;
        return Response.json({
          status: getCalls > 1 ? 'working' : 'clocked_out',
          can_clock: true,
          timezone: 'Pacific/Guam',
          server_now: '2026-12-05T08:15:00+10:00',
          local_date: '2026-12-05',
          active_shift: getCalls > 1 ? activeShift : null,
          recent_shifts: getCalls > 1 ? [activeShift] : [],
        });
      },
      'POST /employee/clock/in': () => Response.json(
        { code: 'already_clocked_in', error: 'You are already clocked in.', active_shift: activeShift },
        { status: 409 },
      ),
    }));

    render(<EmployeeApp />);
    const clockInButton = await screen.findByRole('button', { name: 'Clock in' });
    await userEvent.click(clockInButton);

    expect(await screen.findByText(/You are already clocked in/)).toBeTruthy();
    expect((await screen.findByTestId('clock-status-chip')).textContent).toBe('Clocked in');
  });

  it('restores a lost-response attempt after refresh and offers Retry with the original action key', async () => {
    signedIn();
    const seenKeys: string[] = [];
    let attempt = 0;
    let savedOnServer = false;

    const savedShift = {
      id: '710',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T09:15:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      punches: [
        {
          id: '910',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-05T09:15:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
        },
      ],
    };

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 15, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: savedOnServer ? 'working' : 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T09:16:00+10:00',
        local_date: '2026-12-05',
        active_shift: savedOnServer ? savedShift : null,
        recent_shifts: savedOnServer ? [savedShift] : [],
      }),
      'POST /employee/clock/in': ({ body }) => {
        seenKeys.push(String(body?.action_key ?? ''));
        attempt += 1;
        savedOnServer = true;
        if (attempt === 1) {
          throw new TypeError('Failed to fetch');
        }
        return Response.json(
          {
            action: 'clock_in',
            action_key: body?.action_key,
            saved: true,
            status: 'working',
            timezone: 'Pacific/Guam',
            punch: savedShift.punches[0],
            shift: savedShift,
          },
          { status: 201, headers: { 'X-Idempotent-Replay': 'true' } },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    const firstRender = render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: 'Clock in' }));
    expect(await screen.findByText(/We couldn't confirm whether your punch saved/)).toBeTruthy();
    expect(sessionStorage.getItem('emp-clock-pending:15')).toContain(seenKeys[0]);

    // Simulate a full page refresh: unmount and remount while sessionStorage persists.
    firstRender.unmount();
    render(<EmployeeApp />);

    expect(await screen.findByText(/Your previous clock-in wasn't confirmed before this page reloaded/)).toBeTruthy();
    const retryButton = await screen.findByRole('button', { name: 'Retry clock in' });
    await userEvent.click(retryButton);

    expect(await screen.findByText(/Clock-in already saved.*No duplicate punch was created/)).toBeTruthy();
    expect(seenKeys).toHaveLength(2);
    expect(seenKeys[1]).toBe(seenKeys[0]);
    expect(sessionStorage.getItem('emp-clock-pending:15')).toBeNull();
    expect((await screen.findByTestId('clock-status-chip')).textContent).toBe('Clocked in');
  });

  it('reconciles a replayed clock-in via fresh status without overwriting a separately completed shift', async () => {
    signedIn();
    window.history.pushState({}, '', '/clock');
    sessionStorage.setItem('emp-clock-pending:16', JSON.stringify({
      action: 'clock_in',
      actionKey: 'ck_lost_before_completion',
      shiftId: null,
    }));

    const originalWorkingShift = {
      id: '720',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T22:30:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      punches: [
        {
          id: '920',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-05T22:30:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
        },
      ],
    };

    const separatelyCompletedShift = {
      ...originalWorkingShift,
      status: 'completed',
      clocked_out_at: '2026-12-06T06:15:00+10:00',
      clock_out_work_date: '2026-12-06',
      crosses_midnight: true,
      worked_seconds: 27900,
      punches: [
        ...originalWorkingShift.punches,
        {
          id: '921',
          punch_type: 'clock_out',
          capture_channel: 'phone',
          occurred_at: '2026-12-06T06:15:00+10:00',
          work_date: '2026-12-06',
          workweek_started_on: '2026-12-06',
          timezone: 'Pacific/Guam',
        },
      ],
    };

    let statusFetches = 0;
    const seenKeys: string[] = [];

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        statusFetches += 1;
        return Response.json({
          status: 'clocked_out',
          can_clock: true,
          timezone: 'Pacific/Guam',
          server_now: '2026-12-06T06:20:00+10:00',
          local_date: '2026-12-06',
          active_shift: null,
          recent_shifts: [separatelyCompletedShift],
        });
      },
      'POST /employee/clock/in': ({ body }) => {
        seenKeys.push(String(body?.action_key ?? ''));
        return Response.json(
          {
            action: 'clock_in',
            action_key: body?.action_key,
            saved: true,
            status: 'working',
            timezone: 'Pacific/Guam',
            punch: originalWorkingShift.punches[0],
            shift: originalWorkingShift,
          },
          { status: 201, headers: { 'X-Idempotent-Replay': 'true' } },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const retryButton = await screen.findByRole('button', { name: 'Retry clock in' });
    expect((await screen.findByTestId('clock-status-chip')).textContent).toBe('Clocked out');

    await userEvent.click(retryButton);

    expect(await screen.findByText(/Clock-in already saved.*No duplicate punch was created/)).toBeTruthy();
    expect(seenKeys).toEqual(['ck_lost_before_completion']);
    expect(sessionStorage.getItem('emp-clock-pending:16')).toBeNull();
    expect(statusFetches).toBeGreaterThanOrEqual(2);
    // Must stay Clocked out and preserve the separately completed overnight shift in history.
    expect(screen.getByTestId('clock-status-chip').textContent).toBe('Clocked out');
    const shiftsList = screen.getByRole('list', { name: 'Recent shifts' });
    expect(within(shiftsList).getByText('Overnight')).toBeTruthy();
    expect(within(shiftsList).getByText('Saved')).toBeTruthy();
    expect(within(shiftsList).getByText(/7h 45m/)).toBeTruthy();
    expect(within(shiftsList).queryByText('In progress')).toBeNull();
  });
});
