// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { serverNowMs } from './contracts';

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

const baseRoutes = {
  '/employee/links': () => Response.json({ links: [{ id: 40, company_name: 'Harbor Flight Demo', status: 'active', demo: true }] }),
  '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
};

function shift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801',
    status: 'working',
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
    active_break: null,
    punches: [{ id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-06T08:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' }],
    breaks: [],
    exceptions: [],
    recoveries: [],
    ...overrides,
  };
}

function clockState(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    status: 'working',
    can_clock: true,
    // These cases cover the after-lunch answer, which is asked only where the company turns it on (W-B1).
    meal_relief_question: true,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-06T10:14:00+10:00',
    local_date: '2026-12-06',
    active_shift: shift(),
    recent_shifts: [],
    ...overrides,
  };
}

const lunch = {
  id: '61', break_type: 'unpaid_meal', status: 'active', minimum_unpaid_meal_seconds: 1800,
  started_at: '2026-12-06T12:00:00+10:00', start_work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
};

beforeEach(() => {
  window.history.pushState({}, '', '/clock');
  signedIn();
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

describe('phone clock UX pack (AP-3)', () => {
  it('shows a running net worked timer from the server clock, less unpaid lunch', async () => {
    // 08:00 → 10:14 server time, with a 30-minute unpaid lunch already taken.
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ active_shift: shift({ unpaid_break_seconds: 1800 }) })),
    }));
    render(<EmployeeApp />);
    const timer = await screen.findByTestId('clock-worked-timer');
    expect(timer.textContent).toContain('1h 44m worked');
  });

  it('switches the timer to lunch time while on lunch', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'on_break',
        server_now: '2026-12-06T12:20:00+10:00',
        active_shift: shift({ status: 'on_break', active_break: lunch, breaks: [lunch] }),
      })),
    }));
    render(<EmployeeApp />);
    const timer = await screen.findByTestId('clock-worked-timer');
    expect(timer.textContent).toContain('20m on lunch');
    expect(timer.textContent).toContain('4h 0m worked before this lunch');
    // Lunch says Lunch everywhere on the card (Dec 23 walkthrough), never "On break".
    expect(screen.getByTestId('clock-status-chip').textContent).toBe('On lunch');
    expect(screen.getByRole('button', { name: 'End lunch & clock out' })).toBeTruthy();
    expect(screen.queryByText(/on break/i)).toBeNull();
  });

  it('keeps break wording for a short break', async () => {
    const rest = { ...lunch, id: '62', break_type: 'paid_rest', minimum_unpaid_meal_seconds: null };
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'on_break',
        server_now: '2026-12-06T12:10:00+10:00',
        active_shift: shift({ status: 'on_break', active_break: rest, breaks: [rest] }),
      })),
    }));
    render(<EmployeeApp />);
    const timer = await screen.findByTestId('clock-worked-timer');
    expect(timer.textContent).toContain('10m on break');
    expect(screen.getByTestId('clock-status-chip').textContent).toBe('On break');
    expect(screen.getByRole('button', { name: 'End break' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'End break & clock out' })).toBeTruthy();
  });

  it('asks before clocking out a shift under an hour, and Keep working sends nothing', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ server_now: '2026-12-06T08:20:00+10:00' })),
      'POST /employee/clock/out': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'not_clocked_in', error: 'x' }, { status: 409 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Clock out' }));
    const check = screen.getByRole('alertdialog');
    expect(check.textContent).toContain("You've worked 20m on this shift.");
    expect(within(check).getByRole('button', { name: 'I stopped earlier' })).toBeTruthy();
    await user.click(within(check).getByRole('button', { name: 'Keep working' }));
    expect(screen.queryByRole('alertdialog')).toBeNull();
    expect(posts).toHaveLength(0);

    await user.click(screen.getByRole('button', { name: 'Clock out' }));
    await user.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Clock out now' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).not.toHaveProperty('end_active_break');
  });

  it('asks about a shift open over 12 hours, and I stopped earlier opens the missed clock-out on the end time', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ server_now: '2026-12-06T21:30:00+10:00' })),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Clock out' }));
    const check = screen.getByRole('alertdialog');
    expect(check.textContent).toContain('This shift has been open 13h 30m.');
    await user.click(within(check).getByRole('button', { name: 'I stopped earlier' }));

    const recovery = (await screen.findByRole('heading', { name: 'Fix a missed punch' })).closest('section')!;
    const kind = within(recovery).getByRole('combobox', { name: 'What to fix' }) as HTMLSelectElement;
    expect(kind.value).toBe('missed_clock_out');
    const endTime = within(recovery).getByLabelText('Clock-out time (Guam time)') as HTMLInputElement;
    await waitFor(() => expect(document.activeElement).toBe(endTime));
    expect(endTime.value).toBe('');
  });

  it('ends a lunch break and clocks out in one request, keeping the relief answer', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'on_break',
        server_now: '2026-12-06T16:40:00+10:00',
        active_shift: shift({ status: 'on_break', active_break: lunch, breaks: [lunch] }),
      })),
      'POST /employee/clock/out': ({ body }) => {
        posts.push(body);
        const done = shift({ status: 'completed', clocked_out_at: '2026-12-06T16:40:00+10:00', clock_out_work_date: '2026-12-06', worked_seconds: 14400 });
        return Response.json({
          action: 'clock_out', action_key: body?.action_key, saved: true, status: 'completed', timezone: 'Pacific/Guam',
          punch: { id: '9802', punch_type: 'clock_out', capture_channel: 'phone', occurred_at: '2026-12-06T16:40:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
          break: { ...lunch, status: 'completed', ended_at: '2026-12-06T16:40:00+10:00', duration_seconds: 16800, paid: false, fully_relieved: true },
          shift: done,
        });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    expect(await screen.findByRole('button', { name: 'End lunch' })).toBeTruthy();
    await user.click(screen.getByRole('checkbox', { name: /completely off duty/ }));
    await user.click(screen.getByRole('button', { name: 'End lunch & clock out' }));
    const confirm = screen.getByRole('alertdialog');
    expect(confirm.textContent).toContain('End your lunch and clock out now?');
    expect(posts).toHaveLength(0);
    await user.click(within(confirm).getByRole('button', { name: 'End lunch & clock out now' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ shift_id: '801', end_active_break: true, break_id: '61', fully_relieved: true });
    expect(await screen.findByText(/Lunch ended and clocked out — saved at/)).toBeTruthy();
  });

  it('starts on the last used job and offers work chips, falling back to a list over six', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const lastShift = shift({
      status: 'completed', clocked_out_at: '2026-12-05T17:00:00+10:00', clocked_in_at: '2026-12-05T08:00:00+10:00',
      clock_in_work_date: '2026-12-05',
      work_choice: {
        id: '1', shift_id: '801', punch_id: '1', worker_assignment_id: '1', assignment_version: 3,
        site_id: '102', site_name: 'North Ramp', site_status: 'active',
        work_category_id: '202', work_category_name: 'Ground Lesson', work_category_status: 'active',
        recorded_at: '2026-12-05T08:00:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam',
      },
    });
    let categories = [
      { id: '201', name: 'Flight Instruction', code: 'FLT' },
      { id: '202', name: 'Ground Lesson', code: 'GRD' },
    ];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'clocked_out',
        active_shift: null,
        recent_shifts: [lastShift],
        work_choices: {
          assignment_version: 3,
          allowed_sites: [
            { id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true },
            { id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: false },
          ],
          allowed_work_categories: categories,
        },
      })),
      'POST /employee/clock/in': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'already_clocked_in', error: 'x' }, { status: 409 });
      },
    }));
    const { unmount } = render(<EmployeeApp />);
    const user = userEvent.setup();
    const chips = await screen.findByTestId('clock-work-chips');
    await waitFor(() => expect(within(chips).getByRole('button', { name: 'Ground Lesson' }).getAttribute('aria-pressed')).toBe('true'));
    expect((screen.getByRole('combobox', { name: 'Site' }) as HTMLSelectElement).value).toBe('102');
    expect(screen.getByTestId('clock-last-used-job')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ site_id: '102', work_category_id: '202', assignment_version: 3 });

    // Picking a different chip keeps a valid pair.
    await user.click(within(chips).getByRole('button', { name: 'Flight Instruction' }));
    expect(within(chips).getByRole('button', { name: 'Ground Lesson' }).getAttribute('aria-pressed')).toBe('false');
    unmount();

    categories = Array.from({ length: 7 }, (_, i) => ({ id: String(300 + i), name: `Category ${i}`, code: `C${i}` }));
    render(<EmployeeApp />);
    expect(await screen.findByRole('combobox', { name: 'Work category' })).toBeTruthy();
    expect(screen.queryByTestId('clock-work-chips')).toBeNull();
  });

  it('logs completed work as a payable entry for approval, overnight when it ends after midnight', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, server_now: '2026-12-07T09:00:00+10:00', local_date: '2026-12-07' })),
      'POST /employee/clock/recoveries': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'overlapping_shift', error: 'This work overlaps a shift you already have. Check the times.' }, { status: 409 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const card = (await screen.findByRole('heading', { name: 'Log completed work' })).closest('section')!;
    expect(card.textContent).toContain('approval');
    await user.click(within(card).getByRole('button', { name: 'Log completed work' }));
    const form = within(card).getByTestId('completed-work-form');
    expect(within(form).queryByRole('combobox', { name: 'Why it was missed' })).toBeNull();
    const date = within(form).getByLabelText('Date (Guam time)') as HTMLInputElement;
    await user.clear(date);
    await user.type(date, '2026-12-06');
    await user.type(within(form).getByLabelText('Start time'), '22:00');
    await user.type(within(form).getByLabelText('End time'), '01:30');
    expect(within(form).getByTestId('completed-work-overnight')).toBeTruthy();
    await user.type(within(form).getByLabelText('Note (optional)'), 'Night cross-country lesson');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({
      recovery_kind: 'completed_work',
      clocked_in_at: '2026-12-06T22:00:00+10:00',
      clocked_out_at: '2026-12-07T01:30:00+10:00',
      reason: 'Night cross-country lesson',
    });
    expect(posts[0]).not.toHaveProperty('recovery_source');
  });

  it('refuses logged work that ends in the future without sending it', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, server_now: '2026-12-07T09:00:00+10:00', local_date: '2026-12-07' })),
      'POST /employee/clock/recoveries': ({ body }) => {
        posts.push(body);
        return Response.json({}, { status: 500 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const card = (await screen.findByRole('heading', { name: 'Log completed work' })).closest('section')!;
    await user.click(within(card).getByRole('button', { name: 'Log completed work' }));
    const form = within(card).getByTestId('completed-work-form');
    await user.type(within(form).getByLabelText('Start time'), '08:00');
    await user.type(within(form).getByLabelText('End time'), '11:00');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    expect(await within(form).findByText(/hasn't happened yet/)).toBeTruthy();
    expect(posts).toHaveLength(0);
  });

  describe('the lunch answer is read when End lunch & clock out is sent', () => {
    // Clocked in 08:00, lunch from 08:10, now 08:40: 10m worked, so the check opens.
    const earlyLunch = { ...lunch, started_at: '2026-12-06T08:10:00+10:00' };
    for (const [first, last] of [[true, false], [false, true]] as const) {
      it(`sends fully_relieved: ${last} when the box goes from ${first} to ${last} while the check is open`, async () => {
        const posts: Array<Record<string, unknown> | null> = [];
        vi.stubGlobal('fetch', respond({
          ...baseRoutes,
          'GET /employee/clock': () => Response.json(clockState({
            status: 'on_break',
            server_now: '2026-12-06T08:40:00+10:00',
            active_shift: shift({ status: 'on_break', active_break: earlyLunch, breaks: [earlyLunch] }),
          })),
          'POST /employee/clock/out': ({ body }) => {
            posts.push(body);
            return Response.json({ code: 'not_clocked_in', error: 'x' }, { status: 409 });
          },
        }));
        render(<EmployeeApp />);
        const user = userEvent.setup();
        const relief = await screen.findByRole('checkbox', { name: /completely off duty/ });
        if (first) await user.click(relief);
        await user.click(screen.getByRole('button', { name: 'End lunch & clock out' }));
        const check = screen.getByRole('alertdialog');
        if (last !== first) await user.click(relief);
        expect((relief as HTMLInputElement).checked).toBe(last);
        await user.click(within(check).getByRole('button', { name: 'End lunch & clock out now' }));
        await waitFor(() => expect(posts).toHaveLength(1));
        expect(posts[0]).toMatchObject({ end_active_break: true, break_id: '61', fully_relieved: last });
      });
    }
  });

  it('closes the check when I stopped earlier opens the missed clock-out', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ server_now: '2026-12-06T08:20:00+10:00' })),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Clock out' }));
    await user.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'I stopped earlier' }));
    await waitFor(() => expect(screen.queryByRole('alertdialog')).toBeNull());
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeTruthy();
  });

  it('opens the missed clock-out on the end time from the /clock?recover=missed_clock_out link', async () => {
    window.history.pushState({}, '', '/clock?recover=missed_clock_out');
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ server_now: '2026-12-06T21:30:00+10:00' })),
    }));
    render(<EmployeeApp />);
    const recovery = (await screen.findByRole('heading', { name: 'Fix a missed punch' })).closest('section')!;
    const kind = await within(recovery).findByRole('combobox', { name: 'What to fix' }) as HTMLSelectElement;
    expect(kind.value).toBe('missed_clock_out');
    const endTime = within(recovery).getByLabelText('Clock-out time (Guam time)') as HTMLInputElement;
    await waitFor(() => expect(document.activeElement).toBe(endTime));
    expect(endTime.value).toBe('');
  });

  it('labels a shift logged after finishing as Logged work in Recent shifts', async () => {
    const recovery = (entryKind: string, id: string): Record<string, unknown> => ({
      id, recovery_kind: 'outage_shift', recovery_source: 'missed_punch', entry_kind: entryKind, reason: 'Lesson',
      occurred_at: '2026-12-05T18:00:00+10:00', work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam',
      actor_name: 'Ana Cruz', changes_summary: { summary: 'Logged completed work' },
    });
    const logged = shift({
      id: '770', status: 'completed', entry_source: 'manual_recovery', clocked_out_at: '2026-12-06T10:00:00+10:00',
      clock_out_work_date: '2026-12-06', worked_seconds: 7200, recoveries: [recovery('completed_work', '1')],
    });
    const recovered = shift({
      id: '771', status: 'completed', entry_source: 'manual_recovery', clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T10:00:00+10:00', clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05',
      worked_seconds: 7200, recoveries: [recovery('recovery', '2')],
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, recent_shifts: [logged, recovered] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    const rows = within(list).getAllByRole('listitem').filter((row) => row.parentElement === list);
    expect(within(rows[0]).getByText('Logged work')).toBeTruthy();
    expect(within(rows[0]).queryByText('Added later')).toBeNull();
    expect(within(rows[1]).getByText('Added later')).toBeTruthy();
  });

  describe('server time for the timer and checks', () => {
    const serverNow = '2026-12-06T10:00:00+10:00';
    const server = Date.parse(serverNow);
    afterEach(() => vi.restoreAllMocks());

    it('counts elapsed time on the monotonic clock, so a phone clock jump does not move it', () => {
      vi.spyOn(performance, 'now').mockReturnValue(500 + 90_000);
      // The phone clock jumped three hours forward after the read.
      vi.spyOn(Date, 'now').mockReturnValue(1_000 + 3 * 3600 * 1000);
      expect(serverNowMs({ serverNow, observedAtMs: 1_000, observedAtMonotonicMs: 500 })).toBe(server + 90_000);
    });

    it('never runs backwards when the monotonic reading is behind', () => {
      vi.spyOn(performance, 'now').mockReturnValue(100);
      expect(serverNowMs({ serverNow, observedAtMs: 1_000, observedAtMonotonicMs: 500 })).toBe(server);
    });

    it('falls back to the device clock offset without a monotonic reading', () => {
      vi.spyOn(Date, 'now').mockReturnValue(1_000 + 60_000);
      expect(serverNowMs({ serverNow, observedAtMs: 1_000 })).toBe(server + 60_000);
    });
  });
});
