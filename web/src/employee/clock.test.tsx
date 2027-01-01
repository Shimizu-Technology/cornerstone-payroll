// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { formatSecondsAsHours } from '@/services/timekeeping-reviews';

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
    expect(within(clockCard).getByTestId('clock-status-chip').textContent).toMatch(/^Clocked in at \d{1,2}:\d{2} [AP]M$/);

    await userEvent.click(within(clockCard).getByRole('button', { name: 'Clock out' }));
    // A normal-length shift asks once before it ends (the phone has no Undo).
    const confirm = within(clockCard).getByRole('alertdialog');
    expect(confirm.getAttribute('data-check-kind')).toBe('normal');
    expect(confirm.textContent).toContain('Clock out now?');
    await userEvent.click(within(confirm).getByRole('button', { name: 'Clock out now' }));
    expect(await within(clockCard).findByText(/Clocked out — saved at.*7h 45m \(overnight shift\)/)).toBeTruthy();

    // Home puts the clock first, and "View time history" opens the clock screen at the history (round 1, M1 and N2).
    const cards = [...document.querySelectorAll('main section h2')].map((h) => h.textContent);
    expect(cards[0]).toBe('Time clock');
    const history = within(clockCard).getByRole('link', { name: 'View time history' });
    expect(history.getAttribute('href')).toBe('/clock#recent-shifts');
    await userEvent.click(history);
    expect(await screen.findByRole('heading', { level: 1, name: 'Time clock' })).toBeTruthy();
    const shiftsList = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(document.getElementById('recent-shifts')?.contains(shiftsList)).toBe(true);
    expect(document.activeElement?.textContent).toBe('Recent shifts');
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

    const lostBanner = await screen.findByText(/We don't know if your punch saved/);
    expect(screen.queryByText(/couldn't confirm/)).toBeNull();
    // UI-07: the banner mounts below the primary action, so Clock in never moves (audit SF-3).
    expect(clockInButton.compareDocumentPosition(lostBanner) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    // The landing shows the live Guam date and time next to the zone label (audit SF-5).
    expect(screen.getByTestId('clock-live-time').textContent).toBe('Now Sat, Dec 5, 9:00 AM Guam time');
    const retryButton = screen.getByRole('button', { name: 'Retry clock in' });
    await userEvent.click(retryButton);

    expect(await screen.findByText(/Clock-in already saved.*No duplicate punch was created/)).toBeTruthy();
    expect(seenKeys).toHaveLength(2);
    expect(seenKeys[0]).toBeTruthy();
    expect(seenKeys[1]).toBe(seenKeys[0]);
  });

  it.each(['success', 'conflict'] as const)('keeps a newer lost-response key when the old Home request finishes with %s', async (outcome) => {
    signedIn();
    const inTime = '2026-12-05T09:00:00+10:00';
    const outTime = '2026-12-05T10:00:00+10:00';
    const inPunch = {
      id: '981', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: inTime,
      work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam',
    };
    const outPunch = { ...inPunch, id: '982', punch_type: 'clock_out', occurred_at: outTime };
    const active = {
      id: '781', status: 'working', timezone: 'Pacific/Guam', clocked_in_at: inTime, clocked_out_at: null,
      clock_in_work_date: '2026-12-05', clock_out_work_date: null, workweek_started_on: '2026-11-29',
      crosses_midnight: false, worked_seconds: null, punches: [inPunch],
    };
    const completed = {
      ...active, status: 'completed', clocked_out_at: outTime, clock_out_work_date: '2026-12-05',
      worked_seconds: 3600, punches: [inPunch, outPunch],
    };
    let finishHome!: (response: Response) => void;
    const pendingHomeResponse = new Promise<Response>((resolve) => { finishHome = resolve; });
    let homeKey: string | undefined;
    let serverShift: typeof active | typeof completed | null = null;
    let statusRequests = 0;
    const clockOutKeys: string[] = [];
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 17, company_name: 'Harbor Test Co', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        statusRequests += 1;
        return Response.json({
          status: serverShift?.status === 'working' ? 'working' : 'clocked_out',
          can_clock: true, timezone: 'Pacific/Guam', server_now: outTime, local_date: '2026-12-05',
          active_shift: serverShift?.status === 'working' ? serverShift : null, recent_shifts: serverShift ? [serverShift] : [],
        });
      },
      'POST /employee/clock/in': ({ body }) => {
        homeKey = String(body?.action_key);
        return pendingHomeResponse;
      },
      'POST /employee/clock/out': ({ body }) => {
        clockOutKeys.push(String(body?.action_key));
        expect(String(body?.shift_id)).toBe(active.id);
        serverShift = completed;
        if (clockOutKeys.length === 1) throw new TypeError('Failed to fetch');
        return Response.json({
          action: 'clock_out', action_key: body?.action_key, saved: true, status: 'completed',
          timezone: 'Pacific/Guam', punch: outPunch, shift: completed,
        }, { headers: { 'X-Idempotent-Replay': 'true' } });
      },
    }));

    const home = render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: 'Clock in' }));
    expect(await screen.findByText('Saving your punch…')).toBeTruthy();
    expect(screen.queryByText(/saved before this page reloaded/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'Retry clock in' })).toBeNull();

    // The clock has moved on at the server while Home still shows the old state.
    serverShift = active;
    await userEvent.click(screen.getByRole('link', { name: 'View time history' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Clock out' }));
    await userEvent.click(screen.getByRole('button', { name: 'Clock out now' }));
    expect(statusRequests).toBe(2);
    expect(await screen.findByRole('button', { name: 'Retry clock out' })).toBeTruthy();
    expect(clockOutKeys[0]).not.toBe(homeKey);

    await act(async () => {
      finishHome(outcome === 'success'
        ? Response.json({
          action: 'clock_in', action_key: homeKey, saved: true, status: 'working',
          timezone: 'Pacific/Guam', punch: inPunch, shift: active,
        }, { status: 201 })
        : Response.json({ code: 'already_clocked_in', error: 'Already clocked in' }, { status: 409 }));
      await pendingHomeResponse;
    });
    expect(sessionStorage.getItem('emp-clock-pending:17')).toContain(clockOutKeys[0]);
    expect(screen.queryByText(/Clocked in — saved|You are already clocked in/)).toBeNull();
    expect(screen.getByRole('button', { name: 'Retry clock out' })).toBeTruthy();

    home.unmount();
    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: 'Retry clock out' }));
    expect(await screen.findByText(/Clock-out already saved/)).toBeTruthy();
    expect(clockOutKeys).toEqual([clockOutKeys[0], clockOutKeys[0]]);
    expect(sessionStorage.getItem('emp-clock-pending:17')).toBeNull();
  });

  it('says a punch refused with employee_app_unavailable was not saved and keeps Retry duplicate-safe', async () => {
    signedIn();
    const seenKeys: string[] = [];
    let attempt = 0;
    const savedShift = {
      id: '704',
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
          id: '905',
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
        if (attempt === 1) {
          return Response.json(
            { error: 'Employee access is temporarily unavailable. Please try again later.', code: 'employee_app_unavailable' },
            { status: 403 },
          );
        }
        savedOnServer = true;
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
          { status: 201 },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: 'Clock in' }));

    expect(await screen.findByText(/Your punch was not saved\./)).toBeTruthy();
    expect(screen.queryByText(/We don't know if your punch saved/)).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Retry clock in' }));

    await waitFor(() => expect(seenKeys).toHaveLength(2));
    expect(seenKeys[1]).toBe(seenKeys[0]);
  });

  it('hides clock buttons for read-only former employees while showing saved history', async () => {
    signedIn();
    window.history.pushState({}, '', '/clock');
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 13, company_name: 'Harbor Test Co', status: 'former', former_access_until: '2099-01-01' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'former', former_access_until: '2099-01-01', features: { stubs: false, phone_clock: true } }),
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
    expect((await screen.findByTestId('clock-status-chip')).textContent).toMatch(/^Clocked in at \d{1,2}:\d{2} [AP]M$/);
  });

  it('still clocks in without classification after the only assigned category is removed', async () => {
    signedIn();
    window.history.pushState({}, '', '/clock');
    const attempts: Array<Record<string, unknown> | null> = [];

    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 18, company_name: 'Test Company', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T08:15:00+10:00',
        local_date: '2026-12-05',
        active_shift: null,
        recent_shifts: [],
        work_choices: {
          assignment_version: 1,
          allowed_sites: [{ id: 41, name: 'North Site' }],
          allowed_work_categories: attempts.length === 0 ? [{ id: 42, name: 'Receiving' }] : [],
        },
      }),
      'POST /employee/clock/in': ({ body }) => {
        attempts.push(body);
        return Response.json({ code: 'assignment_changed', error: 'Work choices changed.' }, { status: 409 });
      },
    }));

    render(<EmployeeApp />);
    const user = userEvent.setup();
    // The only site and the only category start picked (PR-D #14).
    await waitFor(() => expect((screen.getByRole('combobox', { name: 'Site' }) as HTMLSelectElement).value).toBe('41'));
    // One or a few categories are quick-tap chips (AP-3) rather than a list.
    expect(screen.getByRole('button', { name: 'Receiving' }).getAttribute('aria-pressed')).toBe('true');
    await user.click(screen.getByRole('button', { name: 'Clock in' }));
    expect(attempts[0]).toMatchObject({ site_id: '41', work_category_id: '42', assignment_version: 1 });

    const clockIn = await screen.findByRole('button', { name: 'Clock in' });
    expect(screen.queryByRole('combobox', { name: 'Site' })).toBeNull();
    expect((clockIn as HTMLButtonElement).disabled).toBe(false);
    await user.click(clockIn);
    expect(attempts).toHaveLength(2);
    expect(attempts[1]).not.toHaveProperty('site_id');
    expect(attempts[1]).not.toHaveProperty('work_category_id');
  });

  describe('client and task choices', () => {
    const practiceChoices = {
      catalog: { revision: 'rev-1', synced_at: '2026-12-05T01:00:00Z', stale: false },
      clients: [
        { id: '91', name: 'Internal – Cornerstone', internal: true },
        { id: '92', name: 'Alpha Co', internal: false },
      ],
      categories: [
        { id: '93', name: 'Bookkeeping', internal: false },
        { id: '94', name: 'Meetings with Dafne', internal: true },
      ],
      tasks: [{ id: '95', category_id: '93', name: 'Bank reconciliation' }],
    };

    function clockedOut(choices: unknown = practiceChoices): Record<string, unknown> {
      return {
        status: 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T08:15:00+10:00',
        local_date: '2026-12-05',
        active_shift: null,
        recent_shifts: [],
        practice_choices: choices,
      };
    }

    const shiftWithPractice = (practice: Record<string, unknown>): Record<string, unknown> & { punches: Array<Record<string, unknown>> } => ({
      id: '720',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:16:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      practice_choice: practice,
      punches: [{ id: '920', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-05T08:16:00+10:00', work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam' }],
    });

    const baseRoutes = {
      '/employee/links': () => Response.json({ links: [{ id: 30, company_name: 'Cornerstone', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
    };

    it('starts time under the chosen client, category and task and shows what it was recorded under', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const attempts: Array<Record<string, unknown> | null> = [];
      const practice = {
        id: '1', client_id: '92', client_name: 'Alpha Co', client_status: 'active', internal: false,
        category_id: '93', category_name: 'Bookkeeping', category_status: 'active',
        task_id: '95', task_name: 'Bank reconciliation', task_status: 'active', work_date: '2026-12-05',
      };
      let saved = false;
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(saved
          ? { ...clockedOut(), status: 'working', active_shift: shiftWithPractice(practice), recent_shifts: [shiftWithPractice(practice)] }
          : clockedOut()),
        'POST /employee/clock/in': ({ body }) => {
          attempts.push(body);
          saved = true;
          return Response.json({
            action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam',
            punch: shiftWithPractice(practice).punches[0], shift: shiftWithPractice(practice),
          }, { status: 201 });
        },
      }));

      render(<EmployeeApp />);
      const user = userEvent.setup();
      expect(screen.queryByRole('combobox', { name: 'Client category' })).toBeNull();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
      const category = screen.getByRole('combobox', { name: 'Client category' });
      // Alpha Co is a client, so only client-work categories are offered.
      expect(within(category).queryByRole('option', { name: 'Meetings with Dafne' })).toBeNull();
      await user.selectOptions(category, '93');
      await user.selectOptions(screen.getByRole('combobox', { name: 'Task' }), '95');
      await user.click(screen.getByRole('button', { name: 'Clock in' }));

      expect(attempts[0]).toMatchObject({ practice_choice: { client_id: '92', category_id: '93', task_id: '95' } });
      // On the active shift and again on the same shift in Recent shifts.
      const lines = await screen.findAllByTestId('practice-choice-line');
      expect(lines.map((line) => line.textContent)).toEqual(Array(2).fill('Alpha Co · Bookkeeping · Bank reconciliation'));
    });

    it('offers Internal – Cornerstone with the internal categories only', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const attempts: Array<Record<string, unknown> | null> = [];
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockedOut()),
        'POST /employee/clock/in': ({ body }) => {
          attempts.push(body);
          return Response.json({ code: 'work_choice_retired' }, { status: 409 });
        },
      }));

      render(<EmployeeApp />);
      const user = userEvent.setup();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '91');
      const category = screen.getByRole('combobox', { name: 'Client category' });
      expect(within(category).queryByRole('option', { name: 'Bookkeeping' })).toBeNull();
      await user.selectOptions(category, '94');
      expect(screen.queryByRole('combobox', { name: 'Task' })).toBeNull();
      await user.click(screen.getByRole('button', { name: 'Clock in' }));
      expect(attempts[0]).toMatchObject({ practice_choice: { client_id: '91', category_id: '94' } });
      expect(attempts[0]?.practice_choice).not.toHaveProperty('task_id');
    });

    it('clocks in with no client when none is chosen and sends no practice choice', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const attempts: Array<Record<string, unknown> | null> = [];
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockedOut()),
        'POST /employee/clock/in': ({ body }) => {
          attempts.push(body);
          return Response.json({ code: 'overlapping_shift' }, { status: 409 });
        },
      }));

      render(<EmployeeApp />);
      await userEvent.click(await screen.findByRole('button', { name: 'Clock in' }));
      expect(attempts[0]).not.toHaveProperty('practice_choice');
    });

    it('tells the worker an archived or merged pick did not start their time and refreshes the list', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      let clockReads = 0;
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => {
          clockReads += 1;
          // After the conflict the refreshed list no longer has Alpha Co.
          return Response.json(clockedOut(clockReads > 1
            ? { ...practiceChoices, clients: practiceChoices.clients.filter((client) => client.id !== '92') }
            : practiceChoices));
        },
        'POST /employee/clock/in': () => Response.json({ code: 'work_choice_merged', name: 'Alpha Co' }, { status: 409 }),
      }));

      render(<EmployeeApp />);
      const user = userEvent.setup();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
      await user.click(screen.getByRole('button', { name: 'Clock in' }));

      expect(await screen.findByText(/merged into another client\. Your time was not started/)).toBeTruthy();
      expect(document.body.textContent).not.toContain('Cornerstone Tax');
      await waitFor(() => {
        const client = screen.getByRole('combobox', { name: 'Client' }) as HTMLSelectElement;
        expect(within(client).queryByRole('option', { name: 'Alpha Co' })).toBeNull();
        expect(client.value).toBe('');
      });
      // Nothing is left to retry: the pick was refused, not lost in transit.
      expect(sessionStorage.getItem('emp-clock-pending:30')).toBeNull();
    });

    it('keeps the recorded names on an active shift and notes a client Tax has since merged or archived', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const practice = {
        id: '1', client_id: '92', client_name: 'Alpha Co', client_status: 'merged', internal: false,
        category_id: '93', category_name: 'Bookkeeping', category_status: 'archived',
        task_id: null, task_name: null, task_status: null, work_date: '2026-12-05',
      };
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json({ ...clockedOut(), status: 'working', active_shift: shiftWithPractice(practice), recent_shifts: [] }),
      }));

      render(<EmployeeApp />);
      const line = await screen.findByTestId('practice-choice-line');
      expect(line.textContent).toContain('Alpha Co · Bookkeeping');
      expect(line.textContent).toContain('Since archived or merged. This shift keeps what you chose.');
      expect(line.textContent).not.toContain('Cornerstone Tax');
    });

    it('warns, in neutral words, when the list has not updated lately, and Reload list updates it in place', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      let reads = 0;
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => {
          reads += 1;
          return Response.json(clockedOut({ ...practiceChoices, catalog: { ...practiceChoices.catalog, stale: reads === 1 } }));
        },
      }));

      render(<EmployeeApp />);
      const hint = await screen.findByText(/This list hasn't updated lately\. A newly added client may appear after the next scheduled update or an office refresh\./);
      expect(hint.textContent).not.toContain('Cornerstone Tax');
      expect(screen.queryByRole('button', { name: 'Refresh clients' })).toBeNull();
      await userEvent.click(screen.getByRole('button', { name: 'Reload list' }));
      await waitFor(() => expect(screen.queryByText(/This list hasn't updated lately/)).toBeNull());
      expect(reads).toBeGreaterThan(1);
    });

    describe('Reload list', () => {
      function reloadRoutes(second: () => Response | Promise<Response>): ReturnType<typeof vi.fn<typeof fetch>> {
        let reads = 0;
        return respond({
          ...baseRoutes,
          'GET /employee/clock': () => {
            reads += 1;
            return reads === 1 ? Response.json(clockedOut()) : second();
          },
        });
      }

      it('updates the choices in place, without blanking the clock or losing a pick that is still available', async () => {
        signedIn();
        window.history.pushState({}, '', '/clock');
        let release!: (response: Response) => void;
        const held = new Promise<Response>((resolve) => { release = resolve; });
        vi.stubGlobal('fetch', reloadRoutes(() => held));

        render(<EmployeeApp />);
        const user = userEvent.setup();
        await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
        await user.selectOptions(screen.getByRole('combobox', { name: 'Client category' }), '93');
        await user.selectOptions(screen.getByRole('combobox', { name: 'Task' }), '95');
        const reload = screen.getByRole('button', { name: 'Reload list' });
        expect(reload.className).toContain('emp-btn-sm');
        await user.click(reload);

        // While the read is in flight the clock is still there, with the worker's picks.
        expect((reload as HTMLButtonElement).disabled).toBe(true);
        expect(screen.getByRole('button', { name: 'Clock in' })).toBeTruthy();
        expect((screen.getByRole('combobox', { name: 'Client' }) as HTMLSelectElement).value).toBe('92');
        expect((screen.getByRole('combobox', { name: 'Task' }) as HTMLSelectElement).value).toBe('95');

        release(Response.json(clockedOut({
          ...practiceChoices,
          clients: [...practiceChoices.clients, { id: '96', name: 'Gamma Co', internal: false }],
        })));
        const client = screen.getByRole('combobox', { name: 'Client' }) as HTMLSelectElement;
        await waitFor(() => expect(within(client).getByRole('option', { name: 'Gamma Co' })).toBeTruthy());
        expect(client.value).toBe('92');
        expect((screen.getByRole('combobox', { name: 'Client category' }) as HTMLSelectElement).value).toBe('93');
        expect((screen.getByRole('combobox', { name: 'Task' }) as HTMLSelectElement).value).toBe('95');
        expect((screen.getByRole('button', { name: 'Reload list' }) as HTMLButtonElement).disabled).toBe(false);
      });

      it('clears a pick the reloaded list no longer has, and only that one', async () => {
        signedIn();
        window.history.pushState({}, '', '/clock');
        vi.stubGlobal('fetch', reloadRoutes(() => Response.json(clockedOut({ ...practiceChoices, tasks: [] }))));

        render(<EmployeeApp />);
        const user = userEvent.setup();
        await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
        await user.selectOptions(screen.getByRole('combobox', { name: 'Client category' }), '93');
        await user.selectOptions(screen.getByRole('combobox', { name: 'Task' }), '95');
        await user.click(screen.getByRole('button', { name: 'Reload list' }));

        await waitFor(() => expect(screen.queryByRole('combobox', { name: 'Task' })).toBeNull());
        expect((screen.getByRole('combobox', { name: 'Client' }) as HTMLSelectElement).value).toBe('92');
        expect((screen.getByRole('combobox', { name: 'Client category' }) as HTMLSelectElement).value).toBe('93');
      });

      it('shows a note beside the list, and keeps the clock, when the reload fails or the phone is offline', async () => {
        signedIn();
        window.history.pushState({}, '', '/clock');
        vi.stubGlobal('fetch', reloadRoutes(() => { throw new TypeError('Failed to fetch'); }));

        render(<EmployeeApp />);
        const user = userEvent.setup();
        await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
        await user.click(screen.getByRole('button', { name: 'Reload list' }));

        expect((await screen.findByTestId('choices-notice')).textContent).toMatch(/couldn't be reloaded|offline/);
        expect(screen.getByRole('button', { name: 'Clock in' })).toBeTruthy();
        expect((screen.getByRole('combobox', { name: 'Client' }) as HTMLSelectElement).value).toBe('92');
        expect(screen.queryByText(/could not load your time clock/i)).toBeNull();
        expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
        // And a later success clears the note.
        vi.stubGlobal('fetch', respond({ ...baseRoutes, 'GET /employee/clock': () => Response.json(clockedOut()) }));
        await user.click(screen.getByRole('button', { name: 'Reload list' }));
        await waitFor(() => expect(screen.queryByTestId('choices-notice')).toBeNull());
      });

      it('ignores a superseded reload failure after a newer refresh succeeds and re-enables Reload list', async () => {
        signedIn();
        window.history.pushState({}, '', '/clock');
        let rejectFirstReload!: (err: Error) => void;
        let clockReads = 0;
        vi.stubGlobal('fetch', respond({
          ...baseRoutes,
          'GET /employee/clock': () => {
            clockReads += 1;
            if (clockReads === 1) return Response.json(clockedOut());
            if (clockReads === 2) {
              return new Promise<Response>((_resolve, reject) => { rejectFirstReload = reject; });
            }
            return Response.json(clockedOut({
              ...practiceChoices,
              clients: [...practiceChoices.clients, { id: '96', name: 'Gamma Co', internal: false }],
            }));
          },
          'POST /employee/clock/in': () => Response.json({
            code: 'work_choice_retired',
            name: 'Alpha Co',
            kind: 'client',
          }, { status: 409 }),
        }));

        render(<EmployeeApp />);
        const user = userEvent.setup();
        await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
        const reloadButton = screen.getByRole('button', { name: 'Reload list' }) as HTMLButtonElement;
        await user.click(reloadButton);
        expect(reloadButton.disabled).toBe(true);

        // A clock-in 409 triggers a newer refreshClock while the first reload is still in flight.
        await user.click(screen.getByRole('button', { name: 'Clock in' }));
        const client = screen.getByRole('combobox', { name: 'Client' }) as HTMLSelectElement;
        await waitFor(() => expect(within(client).getByRole('option', { name: 'Gamma Co' })).toBeTruthy());

        // The older reload finally rejects — it must not show a stale notice and must re-enable Reload list.
        rejectFirstReload(new TypeError('Failed to fetch'));
        await waitFor(() => expect((screen.getByRole('button', { name: 'Reload list' }) as HTMLButtonElement).disabled).toBe(false));
        expect(screen.queryByTestId('choices-notice')).toBeNull();
      });
    });

    it('names the client a merged one now belongs to, and falls back to plain words when none is given', async () => {
      for (const replacement of [{ id: '91', name: 'Internal – Cornerstone' }, null]) {
        cleanup();
        sessionStorage.clear();
        signedIn();
        window.history.pushState({}, '', '/clock');
        vi.stubGlobal('fetch', respond({
          ...baseRoutes,
          'GET /employee/clock': () => Response.json(clockedOut()),
          'POST /employee/clock/in': () => Response.json({ code: 'work_choice_merged', name: 'Alpha Co', kind: 'client', replacement }, { status: 409 }),
        }));

        render(<EmployeeApp />);
        const user = userEvent.setup();
        await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
        await user.click(screen.getByRole('button', { name: 'Clock in' }));

        if (replacement) {
          expect(await screen.findByText('That client was merged into Internal – Cornerstone. Your time was not started. Choose Internal – Cornerstone instead.')).toBeTruthy();
        } else {
          expect(await screen.findByText(/merged into another client\. Your time was not started\. Choose the current client/)).toBeTruthy();
        }
      }
    });

    it('explains a retired choice and leaves nothing pending', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockedOut()),
        'POST /employee/clock/in': () => Response.json({ code: 'work_choice_retired', name: 'Alpha Co', kind: 'client' }, { status: 409 }),
      }));

      render(<EmployeeApp />);
      const user = userEvent.setup();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
      await user.click(screen.getByRole('button', { name: 'Clock in' }));

      expect(await screen.findByText('That client, category or task is no longer available. Your time was not started. Choose from the updated list below.')).toBeTruthy();
      expect(sessionStorage.getItem('emp-clock-pending:30')).toBeNull();
      expect(screen.queryByRole('button', { name: /Retry/ })).toBeNull();
      expect(document.body.textContent).not.toContain('Cornerstone Tax');
    });

    it('clears the category and task when the client changes, and sends no stale category', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const attempts: Array<Record<string, unknown> | null> = [];
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockedOut()),
        'POST /employee/clock/in': ({ body }) => {
          attempts.push(body);
          return Response.json({ code: 'overlapping_shift' }, { status: 409 });
        },
      }));

      render(<EmployeeApp />);
      const user = userEvent.setup();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
      await user.selectOptions(screen.getByRole('combobox', { name: 'Client category' }), '93');
      await user.selectOptions(screen.getByRole('combobox', { name: 'Task' }), '95');
      await user.selectOptions(screen.getByRole('combobox', { name: 'Client' }), '91');

      expect((screen.getByRole('combobox', { name: 'Client category' }) as HTMLSelectElement).value).toBe('');
      expect(screen.queryByRole('combobox', { name: 'Task' })).toBeNull();
      await user.click(screen.getByRole('button', { name: 'Clock in' }));
      expect(attempts[0]?.practice_choice).toEqual({ client_id: '91' });
    });

    it('gives each refused pick its own plain-words message', async () => {
      const expected: Record<string, RegExp> = {
        client_required: /Choose a client for this work, or leave the client blank/,
        invalid_work_choice: /One of those choices isn't on the list any more\. Reload the list/,
        category_required_for_task: /Choose a category before choosing a task\./,
        category_not_for_client: /That category doesn't go with the client you chose/,
      };
      for (const [code, message] of Object.entries(expected)) {
        cleanup();
        sessionStorage.clear();
        signedIn();
        window.history.pushState({}, '', '/clock');
        vi.stubGlobal('fetch', respond({
          ...baseRoutes,
          'GET /employee/clock': () => Response.json(clockedOut()),
          'POST /employee/clock/in': () => Response.json({ code }, { status: 422 }),
        }));

        render(<EmployeeApp />);
        const user = userEvent.setup();
        await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
        await user.click(screen.getByRole('button', { name: 'Clock in' }));

        const shown = await screen.findByText(message);
        // None of them names a client the worker didn't pick.
        if (code !== 'category_not_for_client') expect(shown.textContent).not.toContain('Internal');
        expect(document.body.textContent).not.toContain('Cornerstone Tax');
      }
    });

    it('replays the same clock-in, with the same key and the same client choice, when Retry is used after a reload', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const attempts: Array<Record<string, unknown> | null> = [];
      const practice = {
        id: '1', client_id: '92', client_name: 'Alpha Co', client_status: 'active', internal: false,
        category_id: '93', category_name: 'Bookkeeping', category_status: 'active',
        task_id: null, task_name: null, task_status: null, work_date: '2026-12-05',
      };
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockedOut()),
        'POST /employee/clock/in': ({ body }) => {
          attempts.push(body);
          if (attempts.length === 1) throw new TypeError('Failed to fetch');
          return Response.json({
            action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam',
            punch: shiftWithPractice(practice).punches[0], shift: shiftWithPractice(practice),
          }, { status: 201, headers: { 'X-Idempotent-Replay': 'true' } });
        },
      }));

      const first = render(<EmployeeApp />);
      const user = userEvent.setup();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Client' }), '92');
      await user.selectOptions(screen.getByRole('combobox', { name: 'Client category' }), '93');
      await user.click(screen.getByRole('button', { name: 'Clock in' }));
      expect(await screen.findByText(/We don't know if your punch saved/)).toBeTruthy();

      first.unmount();
      render(<EmployeeApp />);
      await user.click(await screen.findByRole('button', { name: 'Retry clock in' }));

      await waitFor(() => expect(attempts).toHaveLength(2));
      expect(attempts[1]?.action_key).toBe(attempts[0]?.action_key);
      expect(attempts[1]?.practice_choice).toEqual({ client_id: '92', category_id: '93' });
      expect(attempts[1]?.practice_choice).toEqual(attempts[0]?.practice_choice);
    });

    it('keeps the recorded client, category and task on a completed shift in Recent shifts, noting any since archived or merged', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      const practice = {
        id: '1', client_id: '92', client_name: 'Alpha Co', client_status: 'merged', internal: false,
        category_id: '93', category_name: 'Bookkeeping', category_status: 'active',
        task_id: '95', task_name: 'Bank reconciliation', task_status: 'archived', work_date: '2026-12-04',
      };
      const completed = {
        ...shiftWithPractice(practice),
        id: '721', status: 'completed', clocked_out_at: '2026-12-04T17:00:00+10:00', clock_out_work_date: '2026-12-04',
        clock_in_work_date: '2026-12-04', clocked_in_at: '2026-12-04T08:00:00+10:00', worked_seconds: 32400,
      };
      const plain = { ...completed, id: '722', practice_choice: null };
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json({ ...clockedOut(), recent_shifts: [completed, plain] }),
      }));

      render(<EmployeeApp />);
      const history = await screen.findByRole('list', { name: 'Recent shifts' });
      const lines = await within(history).findAllByTestId('practice-choice-line');
      expect(lines).toHaveLength(1);
      expect(lines[0]?.textContent).toContain('Alpha Co · Bookkeeping · Bank reconciliation');
      expect(lines[0]?.textContent).toContain('Since archived or merged. This shift keeps what you chose.');
      expect(history.textContent).not.toContain('Cornerstone Tax');
    });

    it('shows no client picker when the company has no choices yet', async () => {
      signedIn();
      window.history.pushState({}, '', '/clock');
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockedOut(null)),
      }));

      render(<EmployeeApp />);
      await screen.findByRole('button', { name: 'Clock in' });
      expect(screen.queryByTestId('practice-choices')).toBeNull();
    });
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
    expect(await screen.findByText(/We don't know if your punch saved/)).toBeTruthy();
    expect(sessionStorage.getItem('emp-clock-pending:15')).toContain(seenKeys[0]);

    // Simulate a full page refresh: unmount and remount while sessionStorage persists.
    firstRender.unmount();
    render(<EmployeeApp />);

    expect(await screen.findByText(/We don't know if your previous clock-in saved before this page reloaded/)).toBeTruthy();
    const retryButton = await screen.findByRole('button', { name: 'Retry clock in' });
    await userEvent.click(retryButton);

    expect(await screen.findByText(/Clock-in already saved.*No duplicate punch was created/)).toBeTruthy();
    expect(seenKeys).toHaveLength(2);
    expect(seenKeys[1]).toBe(seenKeys[0]);
    expect(sessionStorage.getItem('emp-clock-pending:15')).toBeNull();
    expect((await screen.findByTestId('clock-status-chip')).textContent).toMatch(/^Clocked in at \d{1,2}:\d{2} [AP]M$/);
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

  it('records paid rest and qualifying unpaid meal breaks and displays worked and break totals', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');

    const activeShift = {
      id: '950',
      status: 'working',
      entry_source: 'phone',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0,
      break_totals: {
        paid_rest_seconds: 0,
        unpaid_meal_seconds: 0,
        on_duty_meal_seconds: 0,
        qualifying_unpaid_meal_seconds: 0,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        qualifying_unpaid_meal_count: 0,
      },
      active_break: null,
      punches: [
        {
          id: '951',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-05T08:00:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
        },
      ],
      breaks: [],
      exceptions: [],
      recoveries: [],
    };

    const activeBreak = {
      id: '960',
      break_type: 'paid_rest',
      capture_channel: 'phone',
      status: 'active',
      started_at: '2026-12-05T10:00:00+10:00',
      ended_at: null,
      start_work_date: '2026-12-05',
      end_work_date: null,
      workweek_started_on: '2026-11-29',
      timezone: 'Pacific/Guam',
      duration_seconds: null,
      paid: true,
      qualifying_unpaid_meal: false,
      notes: null,
    };

    const completedBreak = {
      ...activeBreak,
      status: 'completed',
      ended_at: '2026-12-05T10:15:00+10:00',
      end_work_date: '2026-12-05',
      duration_seconds: 900,
    };

    let serverShift: Record<string, unknown> = activeShift;

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: serverShift.status,
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T10:15:00+10:00',
        local_date: '2026-12-05',
        rest_break_minutes: 20,
        break_types: ['paid_rest', 'unpaid_meal'],
        active_shift: serverShift,
        recent_shifts: [serverShift],
      }),
      'POST /employee/clock/breaks/start': ({ body }) => {
        serverShift = { ...activeShift, status: 'on_break', active_break: activeBreak, breaks: [activeBreak] };
        return Response.json(
          {
            action: 'break_start',
            action_key: body?.action_key,
            saved: true,
            status: 'on_break',
            timezone: 'Pacific/Guam',
            break: activeBreak,
            shift: serverShift,
          },
          { status: 201 },
        );
      },
      'POST /employee/clock/breaks/end': ({ body }) => {
        serverShift = {
          ...activeShift,
          status: 'working',
          paid_break_seconds: 900,
          break_totals: { ...activeShift.break_totals, paid_rest_seconds: 900, paid_break_seconds: 900 },
          active_break: null,
          breaks: [completedBreak],
        };
        return Response.json(
          {
            action: 'break_end',
            action_key: body?.action_key,
            saved: true,
            status: 'working',
            timezone: 'Pacific/Guam',
            break: completedBreak,
            shift: serverShift,
          },
          { status: 200 },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const paidRestBtn = await screen.findByRole('button', { name: 'Short break · paid' });
    expect(screen.getByRole('button', { name: 'Lunch · unpaid' })).toBeTruthy();
    expect(screen.getByTestId('clock-break-hint').textContent).toBe('Short break: 20 min. Lunch: unpaid.');
    expect(screen.queryByRole('button', { name: /On-duty meal/ })).toBeNull();
    await userEvent.click(paidRestBtn);

    expect(await screen.findByText(/Short break started at Dec 5, 2026/)).toBeTruthy();
    expect(screen.getByTestId('clock-status-chip').textContent).toBe('On break');

    const endBreakBtn = await screen.findByRole('button', { name: 'End break' });
    await userEvent.click(endBreakBtn);

    expect(await screen.findByText(/Short break ended \(15m\) · counted as paid work time/)).toBeTruthy();
    expect(screen.getByTestId('clock-status-chip').textContent).toMatch(/^Clocked in at \d{1,2}:\d{2} [AP]M$/);
    expect(screen.getAllByText(/Short break 15m/).length).toBeGreaterThanOrEqual(1);
  });

  it('says a long break is paid for now and lists its review as sent to the manager', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const totals = {
      paid_rest_seconds: 0, unpaid_meal_seconds: 0, on_duty_meal_seconds: 0, qualifying_unpaid_meal_seconds: 0,
      paid_break_seconds: 0, unpaid_break_seconds: 0, qualifying_unpaid_meal_count: 0,
    };
    const activeBreak = {
      id: '970', break_type: 'paid_rest', capture_channel: 'phone', status: 'active',
      started_at: '2026-12-05T10:00:00+10:00', ended_at: null, start_work_date: '2026-12-05', end_work_date: null,
      workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam', duration_seconds: null, paid: true,
      qualifying_unpaid_meal: false, fully_relieved: null, notes: null,
    };
    const completedBreak = { ...activeBreak, status: 'completed', ended_at: '2026-12-05T10:40:00+10:00', end_work_date: '2026-12-05', duration_seconds: 2400 };
    const review = {
      id: '980', shift_id: '960', exception_type: 'long_break_review', authority_kind: 'worker_report',
      capture_channel: 'phone', related_shift_id: null, recorded_at: '2026-12-05T10:40:00+10:00',
      work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam', worker_consented: false,
      employer_consented: false, extraordinary_emergency: false,
      reason: 'The break was longer than its limit, so it stays paid until a manager checks it.',
      evidence_summary: 'Paid rest open 40 min; limit 30 min. Worker answer: none.',
      actor_name: 'Ana Cruz', actor_label: 'Ana Cruz', authorization_status: 'not_applicable', effective_eligible: false,
      metadata: { break_id: '970' },
    };
    const baseShift = {
      id: '960', status: 'on_break', entry_source: 'phone', timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: null, clock_in_work_date: '2026-12-05',
      clock_out_work_date: null, workweek_started_on: '2026-11-29', crosses_midnight: false, worked_seconds: null,
      paid_break_seconds: 0, unpaid_break_seconds: 0, break_totals: totals, active_break: activeBreak,
      punches: [{ id: '961', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-05T08:00:00+10:00',
        work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam' }],
      breaks: [activeBreak], exceptions: [], recoveries: [],
    };
    let serverShift: Record<string, unknown> = baseShift;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: serverShift.status, can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-05T10:40:00+10:00',
        local_date: '2026-12-05', active_shift: serverShift, recent_shifts: [serverShift],
      }),
      'POST /employee/clock/breaks/end': ({ body }) => {
        serverShift = {
          ...baseShift, status: 'working', active_break: null, breaks: [completedBreak], exceptions: [review],
          paid_break_seconds: 2400, break_totals: { ...totals, paid_rest_seconds: 2400, paid_break_seconds: 2400 },
        };
        return Response.json({
          action: 'break_end', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam',
          break: completedBreak, shift: serverShift, review_exceptions: [{ id: '980', exception_type: 'long_break_review' }],
        });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: 'End break' }));

    expect(await screen.findByText(/Short break ended \(40m\) · paid for now\. Your manager will check it\./)).toBeTruthy();
    expect(screen.getAllByText('Long break').length).toBeGreaterThanOrEqual(1);
    expect(screen.getAllByText('Sent to your manager to check').length).toBeGreaterThanOrEqual(1);
  });

  it.each(['reload', 'later failed punch'])('retains overnight outage recovery after a %s', async (scenario) => {
    signedIn();
    window.history.replaceState(null, '', '/clock');

    const recoveredShift = {
      id: '970',
      status: 'completed',
      entry_source: 'manual_recovery',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T16:30:00+10:00',
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: '2026-12-05',
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: 30600,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0,
      break_totals: {
        paid_rest_seconds: 0,
        unpaid_meal_seconds: 0,
        on_duty_meal_seconds: 0,
        qualifying_unpaid_meal_seconds: 0,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        qualifying_unpaid_meal_count: 0,
      },
      active_break: null,
      punches: [],
      breaks: [],
      exceptions: [],
      recoveries: [
        {
          id: '975',
          recovery_kind: 'outage_shift',
          recovery_source: 'outage',
          reason: 'Network outage prevented phone punch',
          occurred_at: '2026-12-06T09:00:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
          actor_name: 'Ana Cruz',
          changes_summary: {
            summary: 'Created recovered shift (outage)',
            before: null,
            after: { status: 'completed', worked_seconds: 30600 },
          },
        },
      ],
    };

    let recoveredSaved = false;
    const submitted: Array<RouteContext['body']> = [];
    let resumeHistory: () => void = () => { throw new Error('History read was not started'); };
    const historyReadStarted = vi.fn();

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        const snapshot = Response.json({
          status: 'clocked_out',
          can_clock: true,
          timezone: 'Pacific/Guam',
          server_now: '2026-12-06T09:00:00+10:00',
          local_date: '2026-12-06',
          active_shift: null,
          recent_shifts: recoveredSaved ? [recoveredShift] : [],
        });
        if (scenario !== 'later failed punch' || !recoveredSaved) return snapshot;
        historyReadStarted();
        return new Promise<Response>((resolve) => { resumeHistory = () => resolve(snapshot); });
      },
      'POST /employee/clock/in': () => { throw new TypeError('Clock-in request did not reach the server'); },
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        const replayed = recoveredSaved;
        recoveredSaved = true;
        if (scenario === 'reload' && !replayed) throw new TypeError('Lost the saved response');
        return Response.json(
          {
            action: 'manual_recovery',
            action_key: body?.action_key,
            saved: true,
            status: 'completed',
            timezone: 'Pacific/Guam',
            recovery: recoveredShift.recoveries[0],
            shift: recoveredShift,
          },
          { status: 201, headers: replayed ? { "X-Idempotent-Replay": "true" } : {} },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    const app = render(<EmployeeApp />);
    const openRecoveryBtn = await screen.findByRole('button', { name: /Add missed time/i });
    await userEvent.click(openRecoveryBtn);

    const reasonInput = await screen.findByLabelText(/What happened/i);
    await userEvent.type(reasonInput, 'Network outage prevented phone punch');
    fireEvent.change(screen.getByLabelText(/Clock-in date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(screen.getByLabelText(/Clock-in time/i), { target: { value: '22:00' } });
    fireEvent.change(screen.getByLabelText(/Clock-out time/i), { target: { value: '06:00' } });
    await userEvent.click(screen.getByRole('button', { name: /Add break/i }));
    fireEvent.change(screen.getByLabelText('Break 1 start date'), { target: { value: '2026-12-06' } });
    fireEvent.change(screen.getByLabelText('Break 1 end date'), { target: { value: '2026-12-06' } });
    fireEvent.change(screen.getByLabelText('Break 1 start time'), { target: { value: '02:00' } });
    fireEvent.change(screen.getByLabelText('Break 1 end time'), { target: { value: '02:30' } });
    await userEvent.click(screen.getByRole('button', { name: /Save missed time/i }));

    if (scenario === 'reload') {
      await screen.findByRole('button', { name: /Retry recovery/i });
      app.unmount();
      render(<EmployeeApp />);
      await userEvent.click(await screen.findByRole('button', { name: /Retry recovery/i }));
      expect(submitted).toHaveLength(2);
      expect(submitted[1]).toEqual(submitted[0]);
      expect(await screen.findByText(/This time is already saved/)).toBeTruthy();
    } else {
      await waitFor(() => expect(historyReadStarted).toHaveBeenCalledTimes(1));
      await userEvent.click(screen.getByRole('button', { name: 'Clock in' }));
      await screen.findByRole('button', { name: 'Retry clock in' });
      await act(async () => { resumeHistory(); });
      expect(submitted).toHaveLength(1);
    }
    // With the after-lunch question off (the default) no answer is sent: the company's lunch policy applies (W-B1).
    expect(submitted[0]?.breaks).toEqual([{
      break_type: 'unpaid_meal',
      started_at: '2026-12-06T02:00:00+10:00',
      ended_at: '2026-12-06T02:30:00+10:00',
    }]);

    const shiftsList = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(shiftsList).getByText('Added later')).toBeTruthy();
    expect(within(shiftsList).getByText(/By Ana Cruz/)).toBeTruthy();
    expect(within(shiftsList).getByText(/Reason: Network outage prevented phone punch/)).toBeTruthy();
    expect(within(shiftsList).getByText(/This shift was added later/)).toBeTruthy();
  });

  it('does not let an older manual recovery response clobber a newer live clock-in or regress Guam localDate', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');

    const liveShift = {
      id: '980',
      status: 'working',
      entry_source: 'phone',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-06T09:05:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-06',
      clock_out_work_date: null,
      workweek_started_on: '2026-12-06',
      crosses_midnight: false,
      worked_seconds: null,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0,
      break_totals: {
        paid_rest_seconds: 0,
        unpaid_meal_seconds: 0,
        on_duty_meal_seconds: 0,
        qualifying_unpaid_meal_seconds: 0,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        qualifying_unpaid_meal_count: 0,
      },
      active_break: null,
      punches: [
        {
          id: '981',
          punch_type: 'clock_in',
          capture_channel: 'phone',
          occurred_at: '2026-12-06T09:05:00+10:00',
          work_date: '2026-12-06',
          workweek_started_on: '2026-12-06',
          timezone: 'Pacific/Guam',
        },
      ],
      breaks: [],
      exceptions: [],
      recoveries: [],
    };

    const historicalRecoveredShift = {
      ...liveShift,
      id: '979',
      status: 'completed',
      entry_source: 'manual_recovery',
      clocked_in_at: '2026-12-03T08:00:00+10:00',
      clocked_out_at: '2026-12-03T16:00:00+10:00',
      clock_in_work_date: '2026-12-03',
      clock_out_work_date: '2026-12-03',
      workweek_started_on: '2026-11-29',
      worked_seconds: 28800,
      punches: [],
      recoveries: [
        {
          id: '978',
          recovery_kind: 'outage_shift',
          recovery_source: 'outage',
          reason: 'Older outage shift',
          occurred_at: '2026-12-06T09:00:00+10:00',
          work_date: '2026-12-03',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
          actor_name: 'Ana Cruz',
          changes_summary: { summary: 'Created recovered shift (outage)', before: null, after: { status: 'completed' } },
        },
      ],
    };

    let resolveRecovery!: (response: Response) => void;
    let clockedIn = false;

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: clockedIn ? 'working' : 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T09:05:00+10:00',
        local_date: '2026-12-06',
        active_shift: clockedIn ? liveShift : null,
        recent_shifts: clockedIn ? [liveShift, historicalRecoveredShift] : [],
      }),
      'POST /employee/clock/in': ({ body }) => {
        clockedIn = true;
        return Response.json({
          action: 'clock_in',
          action_key: body?.action_key,
          saved: true,
          status: 'working',
          timezone: 'Pacific/Guam',
          punch: liveShift.punches[0],
          shift: liveShift,
        }, { status: 201 });
      },
      'POST /employee/clock/recoveries': () => new Promise<Response>((resolve) => {
        resolveRecovery = resolve;
      }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    await userEvent.type(await screen.findByLabelText(/What happened/i), 'Older outage shift');
    await userEvent.click(screen.getByRole('button', { name: /Save missed time/i }));

    // While manual recovery is in flight, user clocks in on the live clock
    await userEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    expect((await screen.findByTestId('clock-status-chip')).textContent).toBe('Clocked in at 9:05 AM');

    // Now the older recovery response arrives
    await act(async () => {
      resolveRecovery(Response.json({
        action: 'manual_recovery',
        action_key: 'rec-stale-key',
        saved: true,
        status: 'completed',
        timezone: 'Pacific/Guam',
        recovery: historicalRecoveredShift.recoveries[0],
        shift: historicalRecoveredShift,
      }, { status: 201 }));
    });

    // Live clocked-in state survives and localDate did not regress to 2026-12-03
    expect(await screen.findByText(/Missed time saved/)).toBeTruthy();
    expect(screen.getByTestId('clock-status-chip').textContent).toMatch(/^Clocked in at \d{1,2}:\d{2} [AP]M$/);
    expect(screen.queryByText(/Continues past midnight/)).toBeNull();
  });

  it('omits active-break fields on outage_shift recovery during an unrelated active unpaid meal and sends exact active_break_id on missed_clock_out', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');

    const activeUnpaidMeal = {
      id: '991',
      break_type: 'unpaid_meal',
      capture_channel: 'phone',
      status: 'active',
      started_at: '2026-12-06T12:00:00+10:00',
      ended_at: null,
      start_work_date: '2026-12-06',
      end_work_date: null,
      workweek_started_on: '2026-12-06',
      timezone: 'Pacific/Guam',
      duration_seconds: null,
      fully_relieved: null,
      paid: true,
      qualifying_unpaid_meal: false,
      notes: null,
    };

    const activeShiftOnMeal = {
      id: '990',
      status: 'on_break',
      entry_source: 'phone',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-06T08:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-06',
      clock_out_work_date: null,
      workweek_started_on: '2026-12-06',
      crosses_midnight: false,
      worked_seconds: null,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0,
      break_totals: {
        paid_rest_seconds: 0,
        unpaid_meal_seconds: 0,
        on_duty_meal_seconds: 0,
        qualifying_unpaid_meal_seconds: 0,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        qualifying_unpaid_meal_count: 0,
      },
      active_break: activeUnpaidMeal,
      punches: [],
      breaks: [activeUnpaidMeal],
      exceptions: [],
      recoveries: [],
    };

    const recordedBodies: Array<Record<string, unknown>> = [];
    let currentShift: typeof activeShiftOnMeal | null = activeShiftOnMeal;

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: currentShift ? 'on_break' : 'clocked_out',
        can_clock: true,
        // The relief checkboxes show only where the company asks (W-B1).
        meal_relief_question: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T12:20:00+10:00',
        local_date: '2026-12-06',
        active_shift: currentShift,
        recent_shifts: currentShift ? [currentShift] : [],
      }),
      'POST /employee/clock/recoveries': ({ body }) => {
        if (body) recordedBodies.push(body);
        if (recordedBodies.length === 2) {
          const replacement = { ...activeUnpaidMeal, id: '992' };
          currentShift = { ...activeShiftOnMeal, active_break: replacement, breaks: [replacement] };
          return Response.json({ code: 'break_mismatch' }, { status: 409 });
        }
        if (recordedBodies.length === 3) {
          currentShift = null;
          throw new TypeError('Lost the saved recovery response');
        }
        return Response.json(
          {
            action: 'manual_recovery',
            action_key: body?.action_key,
            saved: true,
            status: 'completed',
            timezone: 'Pacific/Guam',
            recovery: {
              id: '999',
              recovery_kind: body?.recovery_kind ?? 'outage_shift',
              recovery_source: 'outage',
              reason: String(body?.reason ?? 'Recovery'),
              occurred_at: '2026-12-06T12:20:00+10:00',
              work_date: '2026-12-05',
              workweek_started_on: '2026-11-29',
              timezone: 'Pacific/Guam',
              actor_name: 'Ana Cruz',
              changes_summary: { summary: 'Saved recovery', before: null, after: { status: 'completed' } },
            },
            shift: { ...activeShiftOnMeal, id: '995', status: 'completed', entry_source: 'manual_recovery', active_break: null },
          },
          { status: 201, headers: recordedBodies.length === 4 ? { "X-Idempotent-Replay": "true" } : {} },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    const app = render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    await userEvent.type(await screen.findByLabelText(/What happened/i), 'Yesterday outage shift');
    await userEvent.click(screen.getByRole('button', { name: /Save missed time/i }));

    expect(await screen.findByText(/Missed time saved/)).toBeTruthy();
    expect(recordedBodies).toHaveLength(1);
    expect(recordedBodies[0].recovery_kind).toBe('outage_shift');
    expect(recordedBodies[0]).not.toHaveProperty('active_break_fully_relieved');
    expect(recordedBodies[0]).not.toHaveProperty('active_break_ended_at');
    expect(recordedBodies[0]).not.toHaveProperty('active_break_id');

    // Now open again and switch to missed_clock_out -> must send exact active_break_id
    await userEvent.click(screen.getByRole('button', { name: /Add missed time/i }));
    await userEvent.selectOptions(screen.getByLabelText(/What to fix/i), 'missed_clock_out');
    const breakEndTimeInputs = screen.getAllByLabelText(/Active break end time/i);
    expect(breakEndTimeInputs).toHaveLength(1);
    await userEvent.type(breakEndTimeInputs[0], '12:30');
    await userEvent.click(screen.getByRole('checkbox', { name: /Fully off duty for the whole lunch/ }));
    await userEvent.type(screen.getByLabelText(/What happened/i), 'Missed clock out on meal');
    await userEvent.click(screen.getByRole('button', { name: /Save missed time/i }));

    expect(recordedBodies).toHaveLength(2);
    expect(recordedBodies[1].recovery_kind).toBe('missed_clock_out');
    expect(recordedBodies[1].active_break_id).toBe('991');

    await screen.findByText(/Your active break changed/);
    expect(screen.queryByLabelText(/Active break end time/i)).toBeNull();
    expect((screen.getByRole('button', { name: /Save missed time/i }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.click(screen.getByRole('button', { name: 'Use current shift' }));
    expect((screen.getByRole('checkbox', { name: /Fully off duty for the whole lunch/ }) as HTMLInputElement).checked).toBe(false);
    const refreshedBreakEnd = screen.getByLabelText(/Active break end time/i) as HTMLInputElement;
    expect(refreshedBreakEnd.value).toBe('');
    fireEvent.change(screen.getByLabelText(/Active break end date/i), { target: { value: '2026-12-06' } });
    await userEvent.type(refreshedBreakEnd, '12:30');
    await userEvent.click(screen.getByRole('button', { name: /Save missed time/i }));
    await waitFor(() => expect(recordedBodies).toHaveLength(3));
    expect(recordedBodies[2].active_break_id).toBe('992');
    expect(recordedBodies[2].active_break_fully_relieved).toBe(false);

    await screen.findByRole('button', { name: /Retry recovery/i });
    app.unmount();
    render(<EmployeeApp />);
    expect((await screen.findByTestId('clock-status-chip')).textContent).toBe('Clocked out');
    await userEvent.click(screen.getByRole('button', { name: /Retry recovery/i }));
    expect(await screen.findByText(/This time is already saved/)).toBeTruthy();
    expect(recordedBodies[3]).toEqual(recordedBodies[2]);
  });

  it('keeps a missed clock-out draft tied to its shift when the server reports it already closed', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const originalShift = {
      id: '1050',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-06T08:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-06',
      clock_out_work_date: null,
      workweek_started_on: '2026-12-06',
      punches: [],
    };
    let activeShift = originalShift;
    const submit = vi.fn(() => {
      activeShift = { ...originalShift, id: '1051', clocked_in_at: '2026-12-06T14:30:00+10:00' };
      return Response.json({ code: 'shift_already_completed' }, { status: 409 });
    });
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 19, company_name: 'Test Company', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'working',
        can_clock: true,
        timezone: 'Pacific/Guam',
        local_date: '2026-12-06',
        server_now: '2026-12-06T17:00:00+10:00',
        active_shift: activeShift,
        recent_shifts: [activeShift],
      }),
      'POST /employee/clock/recoveries': submit,
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    await userEvent.selectOptions(screen.getByLabelText(/What to fix/i), 'missed_clock_out');
    fireEvent.change(screen.getByLabelText(/What happened/i), { target: { value: 'Forgot to clock out of the morning shift' } });
    await userEvent.click(screen.getByRole('button', { name: 'Save missed time' }));
    expect(submit).toHaveBeenCalledWith(expect.objectContaining({ body: expect.objectContaining({ shift_id: '1050' }) }));
    expect(await screen.findByText(/The active shift changed/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save missed time' }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.click(screen.getByRole('button', { name: 'Use current shift' }));
    expect((screen.getByLabelText(/Clock-out time/i) as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText(/What happened/i) as HTMLTextAreaElement).value).toBe('');
    expect(submit).toHaveBeenCalledTimes(1);
  });

  it('shows the same finished overnight shift as 8 hours on the clock and in review', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const workedSeconds = 28_799;
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 19, company_name: 'Test Company', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Test Worker', status: 'active', features: { phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam',
        server_now: '2026-12-06T06:00:00+10:00', local_date: '2026-12-06',
        practice_choices: { clients: [] },
        recent_shifts: [{
          id: '1040', status: 'completed', timezone: 'Pacific/Guam',
          clocked_in_at: '2026-12-05T22:00:00+10:00', clocked_out_at: '2026-12-06T05:59:59+10:00',
          clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-06',
          workweek_started_on: '2026-11-29', crosses_midnight: true, worked_seconds: workedSeconds,
          punches: [], breaks: [], exceptions: [],
        }],
      }),
    }));

    render(<EmployeeApp />);
    const shifts = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(shifts).getByTestId('shift-times').textContent).toMatch(/ · 8h$/);
    expect(formatSecondsAsHours(workedSeconds)).toBe('8.00 h');
    expect(screen.queryByRole('link', { name: /Log my day/ })).toBeNull();
  });

  it('lets a worker select the Guam workday for a waiver before an overnight shift ends', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const overnight = {
      id: '1040',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T22:30:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      policy_summary: {
        workday_meal_waivers: {
          '2026-12-05': { work_date: '2026-12-05', worked_seconds: 5400 },
          '2026-12-06': { work_date: '2026-12-06', worked_seconds: 19800 },
        },
      },
      punches: [],
    };
    const sendException = vi.fn(({ body }: RouteContext) => {
      if (sendException.mock.calls.length === 1) throw new TypeError('Lost the saved exception response');
      return Response.json({
        action: 'record_exception',
        action_key: body?.action_key,
        saved: true,
        status: 'working',
        timezone: 'Pacific/Guam',
        shift: overnight,
      }, { status: 201 });
    });
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 19, company_name: 'Test Company', status: 'active' }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', features: { phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'working',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T05:30:00+10:00',
        local_date: '2026-12-06',
        active_shift: overnight,
        recent_shifts: [overnight],
      }),
      'POST /employee/clock/exceptions': sendException,
    }));

    const app = render(<EmployeeApp />);
    const user = userEvent.setup();
    expect(screen.queryByText(/Document waiver|split-shift exception/)).toBeNull();
    const waiverButton = await screen.findByRole('button', { name: 'Add a skipped-lunch or long-day note' });
    expect(waiverButton.className).toContain('min-h-[44px]'); // phone touch target (audit SF-4)
    await user.click(waiverButton);
    await user.selectOptions(screen.getByLabelText(/Guam workday/), '2026-12-06');
    const noteForm = screen.getByRole('form', { name: 'Skipped lunch or long-day note' });
    await user.click(within(noteForm).getByRole('checkbox', { name: /I agree to skip my 30-minute lunch/ }));
    await user.type(within(noteForm).getByLabelText('What happened'), 'Mutual waiver');
    await user.type(within(noteForm).getByLabelText('Who agreed, or a reference'), 'Signed evidence');
    await user.click(within(noteForm).getByRole('button', { name: 'Save note' }));
    await screen.findByRole('button', { name: 'Retry note' });
    app.unmount();
    render(<EmployeeApp />);
    await user.click(await screen.findByRole('button', { name: 'Retry note' }));
    await waitFor(() => expect(sendException).toHaveBeenCalledTimes(2));
    expect(sendException.mock.calls[0][0].body).toEqual(expect.objectContaining({ work_date: '2026-12-06' }));
    expect(sendException.mock.calls[1][0].body).toEqual(sendException.mock.calls[0][0].body);
    expect(await screen.findByText('Clock action saved.')).toBeTruthy();
  });

  it('reconciles affected prior shift waiver status across history from authoritative GET after a policy-affecting recovery', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');

    const basePriorShift = {
      id: '880',
      status: 'completed',
      entry_source: 'phone',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T13:30:00+10:00',
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: '2026-12-05',
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: 19800,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0,
      break_totals: {
        paid_rest_seconds: 0,
        unpaid_meal_seconds: 0,
        on_duty_meal_seconds: 0,
        qualifying_unpaid_meal_seconds: 0,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        qualifying_unpaid_meal_count: 0,
      },
      active_break: null,
      punches: [],
      breaks: [],
      recoveries: [],
    };

    const effectiveWaiver = {
      id: '881',
      exception_type: 'meal_waiver',
      authority_kind: 'employer_attestation',
      capture_channel: 'employer_review',
      related_shift_id: null,
      recorded_at: '2026-12-05T13:45:00+10:00',
      work_date: '2026-12-05',
      workweek_started_on: '2026-11-29',
      timezone: 'Pacific/Guam',
      worker_consented: false,
      employer_consented: true,
      extraordinary_emergency: false,
      reason: 'Short 5.5h day',
      evidence_summary: 'Signed note',
      actor_name: 'Rosa Admin',
      authorization_status: 'effective',
      effective_eligible: true,
    };

    const recoveredExtraShift = {
      ...basePriorShift,
      id: '882',
      entry_source: 'manual_recovery',
      clocked_in_at: '2026-12-05T14:00:00+10:00',
      clocked_out_at: '2026-12-05T16:00:00+10:00',
      worked_seconds: 7200,
      exceptions: [],
      recoveries: [
        {
          id: '883',
          recovery_kind: 'outage_shift',
          recovery_source: 'outage',
          reason: 'Extra 2h recovered shift',
          occurred_at: '2026-12-06T09:00:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
          actor_name: 'Ana Cruz',
          changes_summary: { summary: 'Created recovered shift (outage)', before: null, after: { status: 'completed' } },
        },
      ],
    };

    let extraRecovered = false;

    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 16, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T09:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: null,
        recent_shifts: extraRecovered
          ? [
            recoveredExtraShift,
            {
              ...basePriorShift,
              exceptions: [{ ...effectiveWaiver, authorization_status: 'ineligible', effective_eligible: false }],
            },
          ]
          : [{ ...basePriorShift, exceptions: [effectiveWaiver] }],
      }),
      'POST /employee/clock/recoveries': ({ body }) => {
        extraRecovered = true;
        return Response.json(
          {
            action: 'manual_recovery',
            action_key: body?.action_key,
            saved: true,
            status: 'completed',
            timezone: 'Pacific/Guam',
            recovery: recoveredExtraShift.recoveries[0],
            shift: recoveredExtraShift,
          },
          { status: 201 },
        );
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const notes = await screen.findByRole('list', { name: 'Shift notes' });
    expect(within(notes).getByText('Confirmed')).toBeTruthy();
    expect(notes.textContent).toContain('What happened: Short 5.5h day · Reference: Signed note');
    expect(notes.textContent).toContain('Confirmed by Rosa Admin');

    await userEvent.click(screen.getByRole('button', { name: /Add missed time/i }));
    await userEvent.type(screen.getByLabelText(/What happened/i), 'Extra 2h recovered shift');
    await userEvent.click(screen.getByRole('button', { name: /Save missed time/i }));

    // Reconciled from authoritative GET /employee/clock: prior shift's note is now over the 6-hour limit
    expect(await screen.findByText('Over 6-hour limit')).toBeTruthy();
    expect(within(screen.getByRole('list', { name: 'Shift notes' })).queryByText('Confirmed')).toBeNull();
  });

  it('does not request /employee/clock/cutoff_notice on Home when cutoff_controls_enabled is false', async () => {
    signedIn();
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 17, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        cutoff_controls_enabled: false,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T09:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: null,
        recent_shifts: [],
      }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect((await within(clockCard).findByTestId('clock-status-chip')).textContent).toBe('Clocked out');
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/employee/clock/cutoff_notice'))).toBe(false);
  });

  it('requests and displays /employee/clock/cutoff_notice on Home when cutoff_controls_enabled is true', async () => {
    signedIn();
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 18, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        cutoff_controls_enabled: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T09:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: null,
        recent_shifts: [],
      }),
      'GET /employee/clock/cutoff_notice': () => Response.json({
        cutoff_notice: {
          notice_id: '143.0.1797490800',
          stage: '24h',
          cutoff_at: '2026-12-17T17:00:00+10:00',
          time_zone: 'Pacific/Guam',
          period: { start_date: '2026-12-01', end_date: '2026-12-15' },
          acknowledged: false,
        },
        waiting_for_approval: {
          count: 2,
          cutoff_at: '2026-12-17T17:00:00+10:00',
          cutoff_passed: false,
          time_zone: 'Pacific/Guam',
          period: { start_date: '2026-12-01', end_date: '2026-12-15' },
        },
      }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect(await within(clockCard).findByText(/Time cutoff for Dec 1–15 is Thu, Dec 17/)).toBeTruthy();
    expect(within(clockCard).getByText('2 shifts waiting for approval.')).toBeTruthy();
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/employee/clock/cutoff_notice'))).toBe(true);
  });

  it('submits structured site, work category, and breaks on worker outage recovery without leaking pay rates', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const submitted: Array<Record<string, unknown> | null> = [];
    const recoveredShift = {
      id: '1201',
      status: 'completed',
      entry_source: 'manual_recovery',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T16:30:00+10:00',
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: '2026-12-05',
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: 28_800,
      paid_break_seconds: 900,
      unpaid_break_seconds: 1800,
      punches: [],
      breaks: [],
      exceptions: [],
      recoveries: [{
        id: '1301',
        recovery_kind: 'outage_shift',
        recovery_source: 'outage',
        reason: 'Phone died on site',
        occurred_at: '2026-12-06T09:00:00+10:00',
        work_date: '2026-12-05',
        workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        actor_name: 'Ana Cruz',
        changes_summary: { summary: 'Created recovered shift (outage)', before: null, after: {} },
      }],
    };
    const fetchMock = respond({
      '/employee/links': () => Response.json({ links: [{ id: 21, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        break_types: ['paid_rest', 'unpaid_meal'],
        meal_relief_question: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T09:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: null,
        recent_shifts: submitted.length > 0 ? [recoveredShift] : [],
        work_choices: {
          assignment_version: 4,
          allowed_sites: [
            { id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true },
            { id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: false },
          ],
          allowed_work_categories: [
            { id: '201', name: 'Flight Hours', code: 'FLT' },
            { id: '202', name: 'Admin Duties', code: 'ADM' },
          ],
        },
      }),
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery',
          action_key: body?.action_key,
          saved: true,
          status: 'completed',
          timezone: 'Pacific/Guam',
          recovery: recoveredShift.recoveries[0],
          shift: recoveredShift,
        }, { status: 201 });
      },
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));

    const recoveryCard = screen.getByRole('region', { name: 'Fix a missed punch' });
    // Zero pay / dollar rate disclosure anywhere in the worker recovery form.
    expect(recoveryCard.textContent).not.toMatch(/\$\d|\bhourly rate\b|\bwage\b/i);

    fireEvent.change(within(recoveryCard).getByLabelText(/Clock-in date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(within(recoveryCard).getByLabelText(/Clock-in time/i), { target: { value: '08:00' } });
    fireEvent.change(within(recoveryCard).getByLabelText(/Clock-out date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(within(recoveryCard).getByLabelText(/Clock-out time/i), { target: { value: '16:30' } });

    // Partial choice (site only) blocks submit and clears when category is chosen.
    await userEvent.selectOptions(within(recoveryCard).getByLabelText('Recovery work site'), '101');
    await userEvent.type(within(recoveryCard).getByLabelText(/What happened/i), 'Phone died on site');
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Save missed time/i }));
    expect(submitted).toHaveLength(0);
    expect(within(recoveryCard).getAllByText(/Choose both a work site and a work category/).length).toBeGreaterThanOrEqual(1);

    await userEvent.selectOptions(within(recoveryCard).getByLabelText('Recovery work category'), '201');

    // Add two breaks, test out-of-window validation, then fix and add/remove a third.
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Add break/i }));
    await userEvent.selectOptions(within(recoveryCard).getByLabelText('Break 1 type'), 'paid_rest');
    fireEvent.change(within(recoveryCard).getByLabelText('Break 1 start date'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 1 end date'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 1 start time'), { target: { value: '07:45' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 1 end time'), { target: { value: '08:00' } });
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Save missed time/i }));
    expect(within(recoveryCard).getByText('Break 1 must fall within the shift window.')).toBeTruthy();
    expect(submitted).toHaveLength(0);

    // Editing clears the inline validation error.
    fireEvent.change(within(recoveryCard).getByLabelText('Break 1 start time'), { target: { value: '10:00' } });
    expect(within(recoveryCard).queryByText('Break 1 must fall within the shift window.')).toBeNull();
    fireEvent.change(within(recoveryCard).getByLabelText('Break 1 end time'), { target: { value: '10:15' } });

    // Add break 2 (unpaid meal) with invalid end <= start first.
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Add break/i }));
    fireEvent.change(within(recoveryCard).getByLabelText('Break 2 start date'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 2 end date'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 2 start time'), { target: { value: '12:30' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 2 end time'), { target: { value: '12:00' } });
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Save missed time/i }));
    expect(within(recoveryCard).getByText('Break 2 must end after it starts.')).toBeTruthy();
    expect(submitted).toHaveLength(0);

    fireEvent.change(within(recoveryCard).getByLabelText('Break 2 start time'), { target: { value: '12:00' } });
    fireEvent.change(within(recoveryCard).getByLabelText('Break 2 end time'), { target: { value: '12:30' } });
    await userEvent.click(within(recoveryCard).getByRole('checkbox', { name: /Fully relieved of all duty/i }));

    // Add and then remove a 3rd break.
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Add break/i }));
    expect(within(recoveryCard).getByLabelText('Break 3 type')).toBeTruthy();
    await userEvent.click(within(recoveryCard).getByRole('button', { name: 'Remove break 3' }));
    expect(within(recoveryCard).queryByLabelText('Break 3 type')).toBeNull();

    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Save missed time/i }));
    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]).toMatchObject({
      recovery_kind: 'outage_shift',
      recovery_source: 'outage',
      reason: 'Phone died on site',
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T16:30:00+10:00',
      site_id: '101',
      work_category_id: '201',
      assignment_version: 4,
      breaks: [
        { break_type: 'paid_rest', started_at: '2026-12-05T10:00:00+10:00', ended_at: '2026-12-05T10:15:00+10:00' },
        { break_type: 'unpaid_meal', started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:30:00+10:00', fully_relieved: true },
      ],
    });
  });

  it('auto-selects a single eligible site in worker recovery and omits work choice on missed clock-out', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const submitted: Array<Record<string, unknown> | null> = [];
    const activeShift = {
      id: '1210',
      status: 'working',
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-06T08:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-06',
      clock_out_work_date: null,
      workweek_started_on: '2026-12-06',
      work_choice: {
        id: '1', shift_id: '1210', punch_id: '1', worker_assignment_id: '1', assignment_version: 2,
        site_id: '101', site_name: 'Main Hangar', site_status: 'active',
        work_category_id: '201', work_category_name: 'Flight Hours', work_category_status: 'active',
        recorded_at: '2026-12-06T08:00:00+10:00', work_date: '2026-12-06', timezone: 'Pacific/Guam',
      },
      punches: [],
      breaks: [],
      exceptions: [],
      recoveries: [],
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 22, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'working',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T18:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: activeShift,
        recent_shifts: [activeShift],
        work_choices: {
          assignment_version: 2,
          allowed_sites: [{ id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true }],
          allowed_work_categories: [
            { id: '201', name: 'Flight Hours', code: 'FLT' },
            { id: '202', name: 'Admin Duties', code: 'ADM' },
          ],
        },
      }),
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery',
          action_key: body?.action_key,
          saved: true,
          status: 'completed',
          timezone: 'Pacific/Guam',
          recovery: {
            id: '1302', recovery_kind: body?.recovery_kind, recovery_source: body?.recovery_source, reason: body?.reason,
            occurred_at: '2026-12-06T18:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06',
            timezone: 'Pacific/Guam', actor_name: 'Ana Cruz', changes_summary: { summary: 'Saved', before: null, after: {} },
          },
          shift: { ...activeShift, status: 'completed', clocked_out_at: '2026-12-06T17:00:00+10:00' },
        }, { status: 200 });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));

    const recoveryCard = screen.getByRole('region', { name: 'Fix a missed punch' });
    // Single eligible site is auto-selected; multi-category starts blank.
    expect((within(recoveryCard).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('101');
    expect((within(recoveryCard).getByLabelText('Recovery work category') as HTMLSelectElement).value).toBe('');

    // Switching to missed_clock_out hides work choice & breaks pickers and does not send site_id/work_category_id/breaks.
    await userEvent.selectOptions(within(recoveryCard).getByLabelText(/What to fix/i), 'missed_clock_out');
    expect(within(recoveryCard).queryByLabelText('Recovery work site')).toBeNull();
    expect(within(recoveryCard).getByText('Recorded at clock-in: Main Hangar · Flight Hours')).toBeTruthy();

    await userEvent.type(within(recoveryCard).getByLabelText(/What happened/i), 'Forgot to clock out');
    await userEvent.click(within(recoveryCard).getByRole('button', { name: /Save missed time/i }));
    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]).toMatchObject({ recovery_kind: 'missed_clock_out', shift_id: '1210' });
    expect(submitted[0]).not.toHaveProperty('site_id');
    expect(submitted[0]).not.toHaveProperty('work_category_id');
    expect(submitted[0]).not.toHaveProperty('breaks');
  });

  it('resolves historical assignment choices at shift start and allows untagged submission when no assignment covers that date', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const submitted: Array<Record<string, unknown> | null> = [];
    const savedShift = {
      id: '1230', status: 'completed', entry_source: 'manual_recovery', timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T16:00:00+10:00',
      clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', workweek_started_on: '2026-11-29',
      crosses_midnight: false, worked_seconds: 28_800, punches: [], breaks: [], exceptions: [],
      recoveries: [{
        id: '1330', recovery_kind: 'outage_shift', recovery_source: 'outage', reason: 'Recovered',
        occurred_at: '2026-12-06T09:00:00+10:00', work_date: '2026-12-05', workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam', actor_name: 'Ana Cruz', changes_summary: { summary: 'Saved', before: null, after: {} },
      }],
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 23, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T12:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: null,
        recent_shifts: [],
        work_choices: {
          assignment_version: 5,
          allowed_sites: [{ id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: true }],
          allowed_work_categories: [{ id: '202', name: 'Admin Duties', code: 'ADM' }],
          history: [
            {
              assignment_version: 5,
              effective_from: '2026-12-06T00:00:00.000000+10:00',
              effective_to: null,
              allowed_sites: [{ id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: true }],
              allowed_work_categories: [{ id: '202', name: 'Admin Duties', code: 'ADM' }],
            },
            {
              assignment_version: 4,
              effective_from: '2026-12-01T00:00:00.000000+10:00',
              effective_to: '2026-12-06T00:00:00.000000+10:00',
              allowed_sites: [{ id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true }],
              allowed_work_categories: [{ id: '201', name: 'Flight Hours', code: 'FLT' }],
            },
          ],
        },
      }),
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed',
          timezone: 'Pacific/Guam', recovery: savedShift.recoveries[0], shift: savedShift,
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    const card = screen.getByRole('region', { name: 'Fix a missed punch' });

    // Today's date (2026-12-06) initially resolves v5 (North Ramp / Admin Duties).
    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('102');
    expect((within(card).getByLabelText('Recovery work category') as HTMLSelectElement).value).toBe('202');

    // Change shift start to yesterday (2026-12-05) -> switches to v4 (Main Hangar / Flight Hours)!
    fireEvent.change(within(card).getByLabelText(/Clock-in date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(within(card).getByLabelText(/Clock-out date/i), { target: { value: '2026-12-05' } });
    const siteSelect = within(card).getByLabelText('Recovery work site') as HTMLSelectElement;
    const catSelect = within(card).getByLabelText('Recovery work category') as HTMLSelectElement;
    expect(Array.from(siteSelect.options).map((o) => o.text)).toEqual(['No site selected', 'Main Hangar (Primary)']);
    expect(Array.from(catSelect.options).map((o) => o.text)).toEqual(['No work category selected', 'Flight Hours']);
    await userEvent.selectOptions(siteSelect, '101');
    await userEvent.selectOptions(catSelect, '201');
    await userEvent.type(within(card).getByLabelText(/What happened/i), 'Yesterday outage');
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));

    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]).toMatchObject({
      site_id: '101',
      work_category_id: '201',
      assignment_version: 4,
    });

    // Reopen and enter a date before v4 (2026-11-20) -> shows clear untagged notice and omits site/category/version.
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    const card2 = screen.getByRole('region', { name: 'Fix a missed punch' });
    fireEvent.change(within(card2).getByLabelText(/Clock-in date/i), { target: { value: '2026-11-20' } });
    fireEvent.change(within(card2).getByLabelText(/Clock-out date/i), { target: { value: '2026-11-20' } });
    expect(within(card2).getByTestId('recovery-no-assignment-for-date').textContent).toContain(
      "Assignment details for that shift date aren't available here — you can still submit this shift untagged.",
    );
    expect(within(card2).queryByLabelText('Recovery work site')).toBeNull();
    // The job and site that were filled in are not dropped quietly: the worker confirms going without.
    expect(within(card2).getByTestId('recovery-choices-refresh-warning').textContent).toContain("aren't listed for that date");
    await userEvent.click(within(card2).getByRole('button', { name: /Continue without site & category/i }));
    await userEvent.type(within(card2).getByLabelText(/What happened/i), 'Older untagged shift');
    await userEvent.click(within(card2).getByRole('button', { name: /Save missed time/i }));

    await waitFor(() => expect(submitted).toHaveLength(2));
    expect(submitted[1]).not.toHaveProperty('site_id');
    expect(submitted[1]).not.toHaveProperty('work_category_id');
    expect(submitted[1]).not.toHaveProperty('assignment_version');
  });

  it('never silently substitutes a removed site on background refresh and blocks submit until confirmed', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    let clockReads = 0;
    const submitted: Array<Record<string, unknown> | null> = [];
    const savedShift = {
      id: '1235', status: 'completed', entry_source: 'manual_recovery', timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T12:00:00+10:00',
      clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', workweek_started_on: '2026-12-06',
      crosses_midnight: false, worked_seconds: 14_400, punches: [], breaks: [], exceptions: [],
      recoveries: [{
        id: '1335', recovery_kind: 'outage_shift', recovery_source: 'outage', reason: 'Confirmed untagged',
        occurred_at: '2026-12-06T12:30:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06',
        timezone: 'Pacific/Guam', actor_name: 'Ana Cruz', changes_summary: { summary: 'Saved', before: null, after: {} },
      }],
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 24, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        clockReads += 1;
        const sites = clockReads === 1
          ? [
            { id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true },
            { id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: false },
          ]
          : [{ id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: true }];
        return Response.json({
          status: 'clocked_out',
          can_clock: true,
          timezone: 'Pacific/Guam',
          server_now: '2026-12-06T12:30:00+10:00',
          local_date: '2026-12-06',
          active_shift: null,
          recent_shifts: [],
          practice_choices: {
            catalog: { revision: '1', synced_at: '2026-12-06T08:00:00+10:00', stale: false },
            clients: [{ id: '1', name: 'Client A', internal: false }],
            categories: [],
            tasks: [],
          },
          work_choices: {
            assignment_version: clockReads === 1 ? 4 : 5,
            allowed_sites: sites,
            allowed_work_categories: [{ id: '201', name: 'Flight Hours', code: 'FLT' }],
            history: [{
              assignment_version: clockReads === 1 ? 4 : 5,
              effective_from: '2026-12-01T00:00:00.000000+10:00',
              effective_to: null,
              allowed_sites: sites,
              allowed_work_categories: [{ id: '201', name: 'Flight Hours', code: 'FLT' }],
            }],
          },
        });
      },
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed',
          timezone: 'Pacific/Guam', recovery: savedShift.recoveries[0], shift: savedShift,
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    const card = screen.getByRole('region', { name: 'Fix a missed punch' });

    await userEvent.selectOptions(within(card).getByLabelText('Recovery work site'), '101');
    fireEvent.change(within(card).getByLabelText(/Clock-out time/i), { target: { value: '12:00' } });
    await userEvent.type(within(card).getByLabelText(/What happened/i), 'Confirmed untagged');

    // Trigger background refresh via Reload list -> Site 101 vanishes, leaving only Site 102.
    await userEvent.click(screen.getByRole('button', { name: /Reload list/i }));
    await waitFor(() => expect(clockReads).toBe(2));

    // Must NOT silently substitute Site 102! Must clear site to '' and show warning banner.
    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('');
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();

    // Adjusting clock-in time by 1 minute within the SAME assignment window must
    // preserve the warning, NOT auto-select Site 102, and keep submission blocked!
    fireEvent.change(within(card).getByLabelText(/Clock-in time/i), { target: { value: '08:01' } });
    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('');
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();

    // Submitting without confirming is blocked.
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    expect(submitted).toHaveLength(0);

    // Explicit "Continue without site & category" clears the warning and allows untagged submission.
    await userEvent.click(within(card).getByRole('button', { name: /Continue without site & category/i }));
    expect(within(card).queryByTestId('recovery-choices-refresh-warning')).toBeNull();
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]).not.toHaveProperty('site_id');
    expect(submitted[0]).not.toHaveProperty('work_category_id');
  });

  it('triggers refresh warning on category-only invalidation and preserves it across same-window time edits', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    let clockReads = 0;
    const submitted: Array<Record<string, unknown> | null> = [];
    const savedShift = {
      id: '1236', status: 'completed', entry_source: 'manual_recovery', timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-06T08:01:00+10:00', clocked_out_at: '2026-12-06T12:00:00+10:00',
      clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', workweek_started_on: '2026-12-06',
      crosses_midnight: false, worked_seconds: 14_340, punches: [], breaks: [], exceptions: [],
      recoveries: [{
        id: '1336', recovery_kind: 'outage_shift', recovery_source: 'outage', reason: 'Reconfirmed category',
        occurred_at: '2026-12-06T12:30:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06',
        timezone: 'Pacific/Guam', actor_name: 'Ana Cruz', changes_summary: { summary: 'Saved', before: null, after: {} },
      }],
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 26, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        clockReads += 1;
        const categories = clockReads === 1
          ? [
            { id: '201', name: 'Flight Hours', code: 'FLT' },
            { id: '202', name: 'Admin Duties', code: 'ADM' },
          ]
          : [{ id: '202', name: 'Admin Duties', code: 'ADM' }];
        return Response.json({
          status: 'clocked_out',
          can_clock: true,
          timezone: 'Pacific/Guam',
          server_now: '2026-12-06T12:30:00+10:00',
          local_date: '2026-12-06',
          active_shift: null,
          recent_shifts: [],
          practice_choices: {
            catalog: { revision: '1', synced_at: '2026-12-06T08:00:00+10:00', stale: false },
            clients: [{ id: '1', name: 'Client A', internal: false }],
            categories: [],
            tasks: [],
          },
          work_choices: {
            assignment_version: 5,
            allowed_sites: [{ id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true }],
            allowed_work_categories: categories,
            history: [{
              assignment_version: 5,
              effective_from: '2026-12-01T00:00:00.000000+10:00',
              effective_to: null,
              allowed_sites: [{ id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true }],
              allowed_work_categories: categories,
            }],
          },
        });
      },
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed',
          timezone: 'Pacific/Guam', recovery: savedShift.recoveries[0], shift: savedShift,
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    const card = screen.getByRole('region', { name: 'Fix a missed punch' });

    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('101');
    await userEvent.selectOptions(within(card).getByLabelText('Recovery work category'), '201');
    fireEvent.change(within(card).getByLabelText(/Clock-out time/i), { target: { value: '12:00' } });
    await userEvent.type(within(card).getByLabelText(/What happened/i), 'Reconfirmed category');

    // Background refresh removes Category 201 (leaving only 202), while Site 101 remains valid.
    await userEvent.click(screen.getByRole('button', { name: /Reload list/i }));
    await waitFor(() => expect(clockReads).toBe(2));

    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('101');
    expect((within(card).getByLabelText('Recovery work category') as HTMLSelectElement).value).toBe('');
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();

    // Edit start time by 1 minute inside the same window -> warning stays, 202 is NOT auto-selected, submit blocked.
    fireEvent.change(within(card).getByLabelText(/Clock-in time/i), { target: { value: '08:01' } });
    expect((within(card).getByLabelText('Recovery work category') as HTMLSelectElement).value).toBe('');
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    expect(submitted).toHaveLength(0);

    // Explicitly selecting Category 202 clears warning and submits cleanly.
    await userEvent.selectOptions(within(card).getByLabelText('Recovery work category'), '202');
    expect(within(card).queryByTestId('recovery-choices-refresh-warning')).toBeNull();
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]).toMatchObject({ site_id: '101', work_category_id: '202', assignment_version: 5 });
  });

  it('preserves historical window context and pending refresh warning when clearing and retyping start date/time', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    let clockReads = 0;
    const submitted: Array<Record<string, unknown> | null> = [];
    const savedShift = {
      id: '1237', status: 'completed', entry_source: 'manual_recovery', timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T08:01:00+10:00', clocked_out_at: '2026-12-05T16:00:00+10:00',
      clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', workweek_started_on: '2026-11-29',
      crosses_midnight: false, worked_seconds: 28_740, punches: [], breaks: [], exceptions: [],
      recoveries: [{
        id: '1337', recovery_kind: 'outage_shift', recovery_source: 'outage', reason: 'Historical retype check',
        occurred_at: '2026-12-06T12:30:00+10:00', work_date: '2026-12-05', workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam', actor_name: 'Ana Cruz', changes_summary: { summary: 'Saved', before: null, after: {} },
      }],
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 27, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => {
        clockReads += 1;
        const v4Sites = clockReads === 1
          ? [
            { id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true },
            { id: '103', name: 'South Dock', code: 'SD', timezone: 'Pacific/Guam', is_primary: false },
          ]
          : [{ id: '103', name: 'South Dock', code: 'SD', timezone: 'Pacific/Guam', is_primary: true }];
        return Response.json({
          status: 'clocked_out',
          can_clock: true,
          timezone: 'Pacific/Guam',
          server_now: '2026-12-06T12:30:00+10:00',
          local_date: '2026-12-06',
          active_shift: null,
          recent_shifts: [],
          practice_choices: {
            catalog: { revision: '1', synced_at: '2026-12-06T08:00:00+10:00', stale: false },
            clients: [{ id: '1', name: 'Client A', internal: false }],
            categories: [],
            tasks: [],
          },
          work_choices: {
            assignment_version: 5,
            allowed_sites: [{ id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: true }],
            allowed_work_categories: [{ id: '202', name: 'Admin Duties', code: 'ADM' }],
            history: [
              {
                assignment_version: 5,
                effective_from: '2026-12-06T00:00:00.000000+10:00',
                effective_to: null,
                allowed_sites: [{ id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: true }],
                allowed_work_categories: [{ id: '202', name: 'Admin Duties', code: 'ADM' }],
              },
              {
                assignment_version: 4,
                effective_from: '2026-12-01T00:00:00.000000+10:00',
                effective_to: '2026-12-06T00:00:00.000000+10:00',
                allowed_sites: v4Sites,
                allowed_work_categories: [{ id: '201', name: 'Flight Hours', code: 'FLT' }],
              },
            ],
          },
        });
      },
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed',
          timezone: 'Pacific/Guam', recovery: savedShift.recoveries[0], shift: savedShift,
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    const card = screen.getByRole('region', { name: 'Fix a missed punch' });

    // Move to yesterday (historical v4) and pick Site 101 + Category 201.
    fireEvent.change(within(card).getByLabelText(/Clock-in date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(within(card).getByLabelText(/Clock-out date/i), { target: { value: '2026-12-05' } });
    await userEvent.selectOptions(within(card).getByLabelText('Recovery work site'), '101');
    await userEvent.selectOptions(within(card).getByLabelText('Recovery work category'), '201');
    await userEvent.type(within(card).getByLabelText(/What happened/i), 'Historical retype check');

    // Background refresh removes Site 101 from v4 (leaving only Site 103).
    await userEvent.click(screen.getByRole('button', { name: /Reload list/i }));
    await waitFor(() => expect(clockReads).toBe(2));
    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('');
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();

    // Clear Clock-in date & Clock-in time (temporarily blank while retyping), then retype yesterday 08:01 (still v4).
    fireEvent.change(within(card).getByLabelText(/Clock-in date/i), { target: { value: '' } });
    fireEvent.change(within(card).getByLabelText(/Clock-in time/i), { target: { value: '' } });
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();
    fireEvent.change(within(card).getByLabelText(/Clock-in date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(within(card).getByLabelText(/Clock-in time/i), { target: { value: '08:01' } });

    // Warning must stay visible, Site 103 must NOT be auto-selected, and submission stays blocked!
    expect((within(card).getByLabelText('Recovery work site') as HTMLSelectElement).value).toBe('');
    expect(within(card).getByTestId('recovery-choices-refresh-warning')).toBeTruthy();
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    expect(submitted).toHaveLength(0);

    // Explicitly selecting Site 103 resolves warning and submits cleanly with historical v4.
    await userEvent.selectOptions(within(card).getByLabelText('Recovery work site'), '103');
    expect(within(card).queryByTestId('recovery-choices-refresh-warning')).toBeNull();
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]).toMatchObject({ site_id: '103', work_category_id: '201', assignment_version: 4 });
  });

  it('validates overlapping breaks, enforces the 10-break limit, and supports overnight breaks and on-duty meals without fully_relieved', async () => {
    signedIn();
    window.history.replaceState(null, '', '/clock');
    const submitted: Array<Record<string, unknown> | null> = [];
    const savedShift = {
      id: '1240', status: 'completed', entry_source: 'manual_recovery', timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-05T22:00:00+10:00', clocked_out_at: '2026-12-06T06:00:00+10:00',
      clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-06', workweek_started_on: '2026-11-29',
      crosses_midnight: true, worked_seconds: 28_800, punches: [], breaks: [], exceptions: [],
      recoveries: [{
        id: '1340', recovery_kind: 'outage_shift', recovery_source: 'outage', reason: 'Overnight coverage',
        occurred_at: '2026-12-06T09:00:00+10:00', work_date: '2026-12-05', workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam', actor_name: 'Ana Cruz', changes_summary: { summary: 'Saved', before: null, after: {} },
      }],
    };
    vi.stubGlobal('fetch', respond({
      '/employee/links': () => Response.json({ links: [{ id: 25, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out',
        can_clock: true,
        break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'],
        timezone: 'Pacific/Guam',
        server_now: '2026-12-06T09:00:00+10:00',
        local_date: '2026-12-06',
        active_shift: null,
        recent_shifts: [],
      }),
      'POST /employee/clock/recoveries': ({ body }) => {
        submitted.push(body);
        return Response.json({
          action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed',
          timezone: 'Pacific/Guam', recovery: savedShift.recoveries[0], shift: savedShift,
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Add missed time/i }));
    const card = screen.getByRole('region', { name: 'Fix a missed punch' });

    // Overnight shift: Dec 5 22:00 -> Dec 6 06:00.
    fireEvent.change(within(card).getByLabelText(/Clock-in date/i), { target: { value: '2026-12-05' } });
    fireEvent.change(within(card).getByLabelText(/Clock-in time/i), { target: { value: '22:00' } });
    fireEvent.change(within(card).getByLabelText(/Clock-out date/i), { target: { value: '2026-12-06' } });
    fireEvent.change(within(card).getByLabelText(/Clock-out time/i), { target: { value: '06:00' } });
    await userEvent.type(within(card).getByLabelText(/What happened/i), 'Overnight coverage');

    // Test 10-break boundary.
    const addBreakBtn = within(card).getByRole('button', { name: /Add break/i }) as HTMLButtonElement;
    for (let i = 0; i < 10; i += 1) await userEvent.click(addBreakBtn);
    expect(addBreakBtn.disabled).toBe(true);
    expect(within(card).getByText('You can record up to 10 breaks per shift.')).toBeTruthy();

    // Remove down to 2 breaks and test overlapping break rejection.
    for (let n = 10; n >= 3; n -= 1) {
      await userEvent.click(within(card).getByRole('button', { name: `Remove break ${n}` }));
    }
    expect(addBreakBtn.disabled).toBe(false);

    await userEvent.selectOptions(within(card).getByLabelText('Break 1 type'), 'on_duty_meal');
    fireEvent.change(within(card).getByLabelText('Break 1 start date'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(card).getByLabelText('Break 1 start time'), { target: { value: '23:45' } });
    fireEvent.change(within(card).getByLabelText('Break 1 end date'), { target: { value: '2026-12-06' } });
    fireEvent.change(within(card).getByLabelText('Break 1 end time'), { target: { value: '00:15' } });

    await userEvent.selectOptions(within(card).getByLabelText('Break 2 type'), 'paid_rest');
    fireEvent.change(within(card).getByLabelText('Break 2 start date'), { target: { value: '2026-12-06' } });
    fireEvent.change(within(card).getByLabelText('Break 2 start time'), { target: { value: '00:05' } });
    fireEvent.change(within(card).getByLabelText('Break 2 end date'), { target: { value: '2026-12-06' } });
    fireEvent.change(within(card).getByLabelText('Break 2 end time'), { target: { value: '00:20' } });

    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));
    expect(within(card).getByText('Breaks cannot overlap each other.')).toBeTruthy();
    expect(submitted).toHaveLength(0);

    // Fix Break 2 after Break 1 -> succeeds; verify on_duty_meal omits fully_relieved.
    fireEvent.change(within(card).getByLabelText('Break 2 start time'), { target: { value: '02:00' } });
    fireEvent.change(within(card).getByLabelText('Break 2 end time'), { target: { value: '02:15' } });
    await userEvent.click(within(card).getByRole('button', { name: /Save missed time/i }));

    await waitFor(() => expect(submitted).toHaveLength(1));
    expect(submitted[0]?.breaks).toEqual([
      { break_type: 'on_duty_meal', started_at: '2026-12-05T23:45:00+10:00', ended_at: '2026-12-06T00:15:00+10:00' },
      { break_type: 'paid_rest', started_at: '2026-12-06T02:00:00+10:00', ended_at: '2026-12-06T02:15:00+10:00' },
    ]);
    expect((submitted[0]?.breaks as Array<Record<string, unknown>>)[0]).not.toHaveProperty('fully_relieved');
  });
});
