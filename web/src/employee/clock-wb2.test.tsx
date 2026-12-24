// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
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
    meal_relief_question: false,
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

const option = (id: string, name: string, kind: string) => ({
  id, company_break_type_id: id, built_in_key: null, name, kind, paid: kind !== 'unpaid_meal',
  expected_minutes: kind === 'paid_rest' ? 10 : null, minimum_unpaid_minutes: kind === 'unpaid_meal' ? 30 : null,
});

function breakResult(action: string, brk: Record<string, unknown>, status: string, actionKey: unknown): Response {
  return Response.json({
    action, action_key: actionKey, saved: true, status, timezone: 'Pacific/Guam',
    break: brk, shift: shift({ status, active_break: status === 'on_break' ? brk : null, breaks: [brk] }),
  });
}

describe('phone clock breaks and lunch (W-B2)', () => {
  it('shows the company break options as buttons and sends the chosen type id', async () => {
    const starts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        break_options: [option('7', 'Smoke break', 'paid_rest'), option('8', 'Lunch', 'unpaid_meal'), option('9', 'Prayer break', 'paid_rest')],
      })),
      'POST /employee/clock/breaks/start': ({ body }) => {
        starts.push(body);
        return breakResult('break_start', { ...lunch, id: '71', break_type: 'paid_rest', company_break_type_id: '9', break_type_label: 'Prayer break' }, 'on_break', body?.action_key);
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const grid = await screen.findByTestId('clock-break-buttons');
    expect(within(grid).getAllByRole('button').map((b) => b.textContent)).toEqual(['Smoke break · paid', 'Lunch · unpaid', 'Prayer break · paid']);
    expect(screen.getByTestId('clock-break-hint').textContent).toContain('Lunch: 30+ min; shorter counts as paid.');
    await user.click(within(grid).getByRole('button', { name: 'Prayer break · paid' }));
    await waitFor(() => expect(starts).toHaveLength(1));
    expect(starts[0]).toMatchObject({ shift_id: '801', break_type: 'paid_rest', company_break_type_id: '9' });
    // A break started by mistake can be ended at once.
    expect((await screen.findByTestId('clock-undo')).textContent).toContain('Started a break by mistake?');
  });

  it('question off: a lunch shows "Clock back in", no relief question, and no fully_relieved', async () => {
    const ends: Array<Record<string, unknown> | null> = [];
    const starts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'on_break',
        server_now: '2026-12-06T12:00:50+10:00',
        active_shift: shift({ status: 'on_break', active_break: lunch, breaks: [lunch] }),
      })),
      'POST /employee/clock/breaks/end': ({ body }) => {
        ends.push(body);
        return breakResult('break_end', { ...lunch, status: 'completed', ended_at: '2026-12-06T12:00:50+10:00', duration_seconds: 50, paid: true }, 'working', body?.action_key);
      },
      'POST /employee/clock/breaks/start': ({ body }) => {
        starts.push(body);
        return breakResult('break_start', { ...lunch, id: '62', started_at: '2026-12-06T12:01:00+10:00' }, 'on_break', body?.action_key);
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Clock back in' }));
    expect(screen.queryByRole('checkbox', { name: /completely off duty/ })).toBeNull();
    await waitFor(() => expect(ends).toHaveLength(1));
    expect(ends[0]).not.toHaveProperty('fully_relieved');
    const undo = await screen.findByTestId('clock-undo');
    expect(undo.textContent).toContain('That lunch was only 50 seconds');
    await user.click(within(undo).getByRole('button', { name: 'Undo' }));
    await waitFor(() => expect(starts).toHaveLength(1));
    expect(starts[0]).toMatchObject({ shift_id: '801', break_type: 'unpaid_meal' });
    // Undoing the undo is not offered.
    await waitFor(() => expect(screen.queryByTestId('clock-undo')).toBeNull());
  });

  it('offers "I worked during lunch" on a finished shift and says when it was sent or refused', async () => {
    const reports: Array<Record<string, unknown> | null> = [];
    const done = shift({
      id: '802', status: 'completed', clocked_out_at: '2026-12-05T16:00:00+10:00', clock_out_work_date: '2026-12-05',
      clocked_in_at: '2026-12-05T08:00:00+10:00', clock_in_work_date: '2026-12-05', worked_seconds: 27000,
    });
    const lunchRow = (id: string, started: string, ended: string) => ({
      break_id: id, shift_id: '802', label: 'Lunch', started_at: started, ended_at: ended, duration_seconds: 1800,
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'clocked_out', active_shift: null, recent_shifts: [done],
        reportable_lunches: [lunchRow('91', '2026-12-05T12:00:00+10:00', '2026-12-05T12:30:00+10:00'), lunchRow('92', '2026-12-05T13:00:00+10:00', '2026-12-05T13:30:00+10:00')],
      })),
      'POST /employee/clock/breaks/worked_lunch_reports': ({ body }) => {
        reports.push(body);
        if (body?.break_id === '92') return Response.json({ code: 'payroll_applied', error: 'This lunch is already in payroll. Ask your manager.' }, { status: 409 });
        return Response.json({ lunch_report: { id: '5', shift_id: '802', break_id: '91', recorded_at: '2026-12-06T10:14:00+10:00', capture_channel: 'phone', status: 'waiting_for_manager' } }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    // Two lunches on one shift: each button names its start time.
    await user.click(await screen.findByRole('button', { name: 'I worked during my 12:00 PM lunch' }));
    expect(await screen.findByTestId('worked-lunch-sent')).toBeTruthy();
    expect(reports[0]).toMatchObject({ break_id: '91' });
    expect(typeof reports[0]?.action_key).toBe('string');
    await user.click(screen.getByRole('button', { name: 'I worked during my 1:00 PM lunch' }));
    expect(await screen.findByText('This lunch is already in payroll. Ask your manager.')).toBeTruthy();
  });

  it('Undo right after a lunch start takes the lunch back instead of saving a short lunch', async () => {
    const ends: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => breakResult('break_start', { ...lunch, started_at: '2026-12-06T10:14:00+10:00' }, 'on_break', body?.action_key),
      'POST /employee/clock/breaks/end': ({ body }) => {
        ends.push(body);
        return Response.json({
          action: 'break_end', action_key: body?.action_key, saved: true, undone: true, status: 'working', timezone: 'Pacific/Guam',
          break: { ...lunch, status: 'undone', started_at: '2026-12-06T10:14:00+10:00', ended_at: '2026-12-06T10:14:00+10:00', duration_seconds: 0 },
          shift: shift({ status: 'working', breaks: [] }),
        });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    const undo = await screen.findByTestId('clock-undo');
    expect(undo.textContent).toContain("Undo takes it back, so it won't show as a break.");
    expect(undo.textContent).not.toContain('paid time');
    await user.click(within(undo).getByRole('button', { name: 'Undo' }));
    await waitFor(() => expect(ends).toHaveLength(1));
    expect(ends[0]).toMatchObject({ break_id: '61', undo: true });
    expect(await screen.findByText("Break taken back. You're on the clock, and it won't show as a break.")).toBeTruthy();
    expect(screen.queryByText(/Lunch.*< 1m/)).toBeNull();
  });

  it('an Undo whose answer was lost still voids the break after a reload and Retry', async () => {
    const ends: Array<Record<string, unknown> | null> = [];
    let lose = true;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => breakResult('break_start', { ...lunch, started_at: '2026-12-06T10:14:00+10:00' }, 'on_break', body?.action_key),
      'POST /employee/clock/breaks/end': ({ body }) => {
        ends.push(body);
        if (lose) throw new TypeError('Failed to fetch');
        return Response.json({
          action: 'break_end', action_key: body?.action_key, saved: true, undone: true, status: 'working', timezone: 'Pacific/Guam',
          break: { ...lunch, status: 'undone', started_at: '2026-12-06T10:14:00+10:00', ended_at: '2026-12-06T10:14:00+10:00', duration_seconds: 0 },
          shift: shift({ status: 'working', breaks: [] }),
        }, { headers: { 'X-Idempotent-Replay': 'true' } });
      },
    }));
    const first = render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    await user.click(within(await screen.findByTestId('clock-undo')).getByRole('button', { name: 'Undo' }));
    await waitFor(() => expect(ends).toHaveLength(1));
    expect(await screen.findByText(/We don't know if your punch saved/)).toBeTruthy();
    expect(JSON.parse(sessionStorage.getItem('emp-clock-pending:40') ?? '{}')).toMatchObject({ action: 'break_end', fromUndo: true });

    first.unmount();
    lose = false;
    render(<EmployeeApp />);
    await user.click(await screen.findByRole('button', { name: 'Retry break end' }));
    await waitFor(() => expect(ends).toHaveLength(2));
    expect(ends[1]).toMatchObject({ action_key: ends[0]?.action_key, break_id: '61', undo: true });
    expect(await screen.findByText('That break was already taken back.')).toBeTruthy();
  });

  it('an ordinary Clock back in after a failed Undo ends the break with a fresh key and no undo', async () => {
    const ends: Array<Record<string, unknown> | null> = [];
    const started = { ...lunch, started_at: '2026-12-06T10:14:00+10:00' };
    let onBreak = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      // The Undo never reached the server, so a refresh still shows the lunch.
      'GET /employee/clock': () => Response.json(clockState(onBreak
        ? { break_types: ['unpaid_meal'], status: 'on_break', active_shift: shift({ status: 'on_break', active_break: started, breaks: [started] }) }
        : { break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => {
        onBreak = true;
        return breakResult('break_start', started, 'on_break', body?.action_key);
      },
      'POST /employee/clock/breaks/end': ({ body }) => {
        ends.push(body);
        if (ends.length === 1) throw new TypeError('Failed to fetch');
        return breakResult('break_end', { ...lunch, status: 'completed', started_at: '2026-12-06T10:14:00+10:00', ended_at: '2026-12-06T10:44:00+10:00', duration_seconds: 1800 }, 'working', body?.action_key);
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    await user.click(within(await screen.findByTestId('clock-undo')).getByRole('button', { name: 'Undo' }));
    await waitFor(() => expect(ends).toHaveLength(1));
    expect(ends[0]).toMatchObject({ undo: true });
    expect(await screen.findByText(/We don't know if your punch saved/)).toBeTruthy();

    await user.click(await screen.findByRole('button', { name: 'Clock back in' }));
    await waitFor(() => expect(ends).toHaveLength(2));
    expect(ends[1]).toMatchObject({ break_id: '61' });
    expect(ends[1]).not.toHaveProperty('undo');
    expect(ends[1]?.action_key).not.toBe(ends[0]?.action_key);
    expect(screen.queryByText('That break was already taken back.')).toBeNull();
  });

  it('says the lunch ended, not taken back, when an older server ignored undo and ended it', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => breakResult('break_start', { ...lunch, started_at: '2026-12-06T10:14:00+10:00' }, 'on_break', body?.action_key),
      // No undone marker: the break was ended like any other.
      'POST /employee/clock/breaks/end': ({ body }) => breakResult('break_end', {
        ...lunch, status: 'completed', started_at: '2026-12-06T10:14:00+10:00', ended_at: '2026-12-06T10:14:06+10:00', duration_seconds: 6,
      }, 'working', body?.action_key),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    await user.click(within(await screen.findByTestId('clock-undo')).getByRole('button', { name: 'Undo' }));
    expect(await screen.findByText(/ended/)).toBeTruthy();
    expect(screen.queryByText(/taken back/)).toBeNull();
  });

  it('says taken back when a committed Undo whose answer was lost replays with the marker', async () => {
    const ends: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => breakResult('break_start', { ...lunch, started_at: '2026-12-06T10:14:00+10:00' }, 'on_break', body?.action_key),
      'POST /employee/clock/breaks/end': ({ body }) => {
        ends.push(body);
        // The server voided the break, but the first answer never arrived.
        if (ends.length === 1) throw new TypeError('Failed to fetch');
        return Response.json({
          action: 'break_end', action_key: body?.action_key, saved: true, undone: true, status: 'working', timezone: 'Pacific/Guam',
          break: { ...lunch, status: 'undone', started_at: '2026-12-06T10:14:00+10:00', ended_at: '2026-12-06T10:14:00+10:00', duration_seconds: 0 },
          shift: shift({ status: 'working', breaks: [] }),
        }, { headers: { 'X-Idempotent-Replay': 'true' } });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    await user.click(within(await screen.findByTestId('clock-undo')).getByRole('button', { name: 'Undo' }));
    await user.click(await screen.findByRole('button', { name: 'Retry break end' }));
    await waitFor(() => expect(ends).toHaveLength(2));
    expect(ends[1]).toMatchObject({ action_key: ends[0]?.action_key, undo: true });
    expect(await screen.findByText('That break was already taken back.')).toBeTruthy();
  });

  it('counts the break-start Undo offer from when the request left, not when a slow answer came', async () => {
    const realNow = Date.now.bind(Date);
    let offset = 0;
    vi.spyOn(Date, 'now').mockImplementation(() => realNow() + offset);
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => {
        // The answer took 21 seconds: the server's undo window is nearly over.
        offset += 21_000;
        return breakResult('break_start', { ...lunch, started_at: '2026-12-06T10:14:00+10:00' }, 'on_break', body?.action_key);
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    expect(await screen.findByText(/Lunch started at/)).toBeTruthy();
    expect(screen.queryByTestId('clock-undo')).toBeNull();
    vi.mocked(Date.now).mockRestore();
  });

  it('an Undo tapped after its window does nothing', async () => {
    const starts: Array<Record<string, unknown> | null> = [];
    const ends: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_types: ['unpaid_meal'] })),
      'POST /employee/clock/breaks/start': ({ body }) => {
        starts.push(body);
        return breakResult('break_start', { ...lunch, started_at: '2026-12-06T10:14:00+10:00' }, 'on_break', body?.action_key);
      },
      'POST /employee/clock/breaks/end': ({ body }) => {
        ends.push(body);
        return new Response(null, { status: 500 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Lunch · unpaid' }));
    await waitFor(() => expect(starts).toHaveLength(1));
    const undo = await screen.findByTestId('clock-undo');
    // The phone slept past the window before its timer fired.
    const realNow = Date.now();
    const later = vi.spyOn(Date, 'now').mockReturnValue(realNow + 61_000);
    await user.click(within(undo).getByRole('button', { name: 'Undo' }));
    later.mockRestore();
    await waitFor(() => expect(screen.queryByTestId('clock-undo')).toBeNull());
    expect(ends).toHaveLength(0);
  });
});
