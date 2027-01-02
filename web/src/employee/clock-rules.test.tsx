// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { parseHoursAlerts } from './clock-rules-contracts';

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
  '/employee/links': () => Response.json({ links: [{ id: 11, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
  // clock_rules: the demo-only flag for category switches (p3.02).
  '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true, clock_rules: true } }),
};

const workingShift = {
  id: '801',
  status: 'working',
  timezone: 'Pacific/Guam',
  clocked_in_at: '2026-12-07T08:00:00+10:00',
  clocked_out_at: null,
  clock_in_work_date: '2026-12-07',
  clock_out_work_date: null,
  workweek_started_on: '2026-12-06',
  crosses_midnight: false,
  worked_seconds: null,
  work_choice: {
    id: '5', shift_id: '801', punch_id: '9', worker_assignment_id: '3', assignment_version: 1, site_id: '1', site_name: 'Harbor Yard',
    site_status: 'active', work_category_id: '1', work_category_name: 'Kitchen', work_category_status: 'active',
    recorded_at: '2026-12-07T08:00:00+10:00', work_date: '2026-12-07', timezone: 'Pacific/Guam',
  },
  punches: [{
    id: '901', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-07T08:00:00+10:00',
    work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
  }],
};

const workChoices = {
  assignment_version: 1,
  allowed_sites: [{ id: '1', name: 'Harbor Yard', code: 'HY', timezone: 'Pacific/Guam', is_primary: true }],
  allowed_work_categories: [{ id: '1', name: 'Kitchen', code: 'KI' }, { id: '2', name: 'Prep', code: 'PR' }],
};

const threeWorkChoices = {
  ...workChoices,
  allowed_work_categories: [...workChoices.allowed_work_categories, { id: '3', name: 'Front counter', code: 'FC' }],
};

function workCategory(currentId: string, currentName: string) {
  return {
    current_work_category: { id: currentId, name: currentName },
    switches: [],
    segments: [{ work_category_id: currentId, work_category_name: currentName, started_at: '2026-12-07T08:00:00+10:00', ended_at: null, worked_seconds: 7200 }],
    by_category: [],
  };
}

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

describe('hours alerts contract', () => {
  it('drops an alert payload with no threshold and marks it triggered when either threshold is passed', () => {
    const base = { work_date: '2026-12-07', workweek_started_on: '2026-12-06', workweek_ends_on: '2026-12-12' };
    expect(parseHoursAlerts({ ...base, daily: null, weekly: null })).toBeNull();
    expect(parseHoursAlerts(null)).toBeNull();
    const parsed = parseHoursAlerts({
      ...base,
      daily: { threshold_minutes: 480, worked_seconds: 1000, exceeded: false },
      weekly: { threshold_minutes: 2400, worked_seconds: 150000, exceeded: true },
    });
    expect(parsed).toMatchObject({ triggered: true, weekly: { exceeded: true }, daily: { exceeded: false } });
  });
});

describe('scheduled clocking rules and hours alerts on the phone clock', () => {
  it('shows hours against the alerts in the same place before and after one is passed, and the required-schedule note', async () => {
    signedIn();
    let passed = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json({
        status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T10:00:00+10:00', local_date: '2026-12-07',
        active_shift: null, recent_shifts: [],
        clock_rules: { early_clock_in_minutes: null, schedule_required: true },
        schedule_window: {
          state: 'schedule_required',
          message: 'You have no shift scheduled today, and this company needs one to clock in. Ask your manager to clock you in if you need to work.',
          flexible_hours: false, schedule_required: true, today_shifts: [], next_shift: null, matched_shift: null,
        },
        hours_alerts: {
          work_date: '2026-12-07', workweek_started_on: '2026-12-06', workweek_ends_on: '2026-12-12', triggered: passed,
          daily: { threshold_minutes: 480, worked_seconds: passed ? 30600 : 9000, exceeded: passed },
          weekly: { threshold_minutes: 2400, worked_seconds: passed ? 30600 : 9000, exceeded: false },
        },
      }),
    }));

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    const alert = await within(clockCard).findByTestId('hours-alert');
    expect(alert.textContent).toContain('Hours so far');
    expect(alert.textContent).toContain('Today 2.5 h of 8 h · This week 2.5 h of 40 h');
    // Nothing has been passed yet, so nothing explains what an alert is.
    expect(alert.textContent).not.toContain("they don't change your pay");
    expect(within(clockCard).getByText(/this company needs one to clock in/)).toBeTruthy();
    expect(within(clockCard).getByText('No shift scheduled today')).toBeTruthy();

    passed = true;
    cleanup();
    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    await waitFor(() => expect(within(card).getByTestId('hours-alert').textContent).toContain("Hours alert: you passed today's hours alert"));
    expect(within(card).getByTestId('hours-alert').textContent).toContain('Today 8.5 h of 8 h');
    expect(within(card).getByTestId('hours-alert').textContent).toMatch(/heads-up.*pay/);
  });

  it('switches work category mid-shift with one action key and shows a refused switch plainly', async () => {
    signedIn();
    let current: [string, string] = ['1', 'Kitchen'];
    const switchBodies: Record<string, unknown>[] = [];
    let refuseNext = false;
    let periodLocked = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json({
        status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T10:00:00+10:00', local_date: '2026-12-07',
        active_shift: workingShift, recent_shifts: [workingShift], work_choices: threeWorkChoices,
        clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null,
        work_category: workCategory(...current),
      }),
      'POST /employee/clock/category_switches': ({ body }) => {
        switchBodies.push(body ?? {});
        if (periodLocked) {
          return Response.json({ code: 'period_locked', error: 'Locked' }, { status: 409 });
        }
        if (refuseNext) {
          return Response.json({ code: 'segment_too_short', error: 'Too soon' }, { status: 422 });
        }
        current = ['2', 'Prep'];
        return Response.json({
          action: 'switch_work_category',
          switch: {
            id: '1', sequence_number: 1, from_work_category_id: '1', from_work_category_name: 'Kitchen', to_work_category_id: '2',
            to_work_category_name: 'Prep', switched_at: '2026-12-07T10:00:00+10:00', capture_channel: 'phone', actor_name: null, reason: null,
          },
          work_category: workCategory('2', 'Prep'),
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect(await within(clockCard).findByText('Harbor Yard · Kitchen')).toBeTruthy();
    expect(within(clockCard).queryByTestId('hours-alert')).toBeNull();

    const picker = within(clockCard).getByRole('combobox', { name: 'Switch to job' });
    expect(within(picker).queryByRole('option', { name: 'Kitchen' })).toBeNull();
    await userEvent.selectOptions(picker, '2');
    await userEvent.click(within(clockCard).getByRole('button', { name: 'Switch work' }));

    expect(await within(clockCard).findByText('Switched to Prep.')).toBeTruthy();
    expect(await within(clockCard).findByText('Harbor Yard · Prep')).toBeTruthy();
    expect(switchBodies).toHaveLength(1);
    expect(switchBodies[0]).toMatchObject({ work_category_id: '2' });
    expect(typeof switchBodies[0].action_key).toBe('string');

    refuseNext = true;
    await userEvent.selectOptions(within(clockCard).getByRole('combobox', { name: 'Switch to job' }), '1');
    await userEvent.click(within(clockCard).getByRole('button', { name: 'Switch work' }));
    expect(await within(clockCard).findByText(/less than a minute after your last change/)).toBeTruthy();
    expect(switchBodies[1]).toMatchObject({ work_category_id: '1' });
    expect(switchBodies[1].action_key).not.toBe(switchBodies[0].action_key);

    refuseNext = false;
    periodLocked = true;
    await userEvent.click(within(clockCard).getByRole('button', { name: 'Switch work' }));
    expect(await within(clockCard).findByText(/pay period is locked/)).toBeTruthy();
  });

  it('holds the switcher for the first minute of a shift, then opens it on its own', async () => {
    signedIn();
    const fetchMock = respond({
      ...baseRoutes,
      // Clocked in 59.5 seconds ago, so the switcher waits about 1.5 seconds more.
      'GET /employee/clock': () => Response.json({
        status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T08:00:59.500+10:00', local_date: '2026-12-07',
        active_shift: workingShift, recent_shifts: [workingShift], work_choices: threeWorkChoices,
        clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null,
        work_category: workCategory('1', 'Kitchen'),
      }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    const switcher = await within(clockCard).findByTestId('work-category-switch');
    const picker = within(switcher).getByRole<HTMLSelectElement>('combobox', { name: 'Switch to job' });
    expect(picker.disabled).toBe(true);
    expect(within(picker).getByRole('option', { name: 'Choose a job' })).toBeTruthy();
    const waitButton = within(switcher).getByRole<HTMLButtonElement>('button', { name: 'You can switch in a moment' });
    expect(waitButton.disabled).toBe(true);
    expect(within(switcher).queryByRole('button', { name: 'Switch work' })).toBeNull();

    await waitFor(() => expect(picker.disabled).toBe(false), { timeout: 4000 });
    expect(within(switcher).queryByRole('button', { name: 'You can switch in a moment' })).toBeNull();
    await userEvent.selectOptions(picker, '2');
    expect(within(switcher).getByRole<HTMLButtonElement>('button', { name: 'Switch work' }).disabled).toBe(false);
    expect(fetchMock.mock.calls.some(([input]) => String(input).includes('/employee/clock/category_switches'))).toBe(false);
  });

  it('waits out the new segment right after a switch instead of offering a switch the server would refuse', async () => {
    signedIn();
    const switchEntry = {
      id: '1', sequence_number: 1, from_work_category_id: '1', from_work_category_name: 'Kitchen', to_work_category_id: '2',
      to_work_category_name: 'Prep', switched_at: '2026-12-07T10:00:00+10:00', capture_channel: 'phone', actor_name: null, reason: null,
    };
    let switched = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json({
        status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T10:00:00+10:00', local_date: '2026-12-07',
        active_shift: workingShift, recent_shifts: [workingShift], work_choices: threeWorkChoices,
        clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null,
        work_category: switched ? { ...workCategory('2', 'Prep'), switches: [switchEntry] } : workCategory('1', 'Kitchen'),
      }),
      'POST /employee/clock/category_switches': () => {
        switched = true;
        return Response.json({
          action: 'switch_work_category',
          switch: switchEntry,
          work_category: { ...workCategory('2', 'Prep'), switches: [switchEntry] },
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    // Two hours into the shift, so the switcher is open.
    await userEvent.selectOptions(await within(clockCard).findByRole('combobox', { name: 'Switch to job' }), '2');
    await userEvent.click(within(clockCard).getByRole('button', { name: 'Switch work' }));

    expect(await within(clockCard).findByText('Harbor Yard · Prep')).toBeTruthy();
    const switcher = within(clockCard).getByTestId('work-category-switch');
    expect(within(switcher).getByText('Switched to Prep.')).toBeTruthy();
    expect(within(switcher).getByRole<HTMLSelectElement>('combobox', { name: 'Switch to job' }).disabled).toBe(true);
    expect(within(switcher).getByRole<HTMLButtonElement>('button', { name: 'You can switch in a moment' }).disabled).toBe(true);
  });

  it('shows the confirmed category at once and warns plainly when the follow-up refresh fails', async () => {
    signedIn();
    let switched = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => (switched
        ? Response.json({ error: 'Unavailable' }, { status: 500 })
        : Response.json({
          status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T10:00:00+10:00', local_date: '2026-12-07',
          active_shift: workingShift, recent_shifts: [workingShift], work_choices: threeWorkChoices,
          clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null,
          work_category: workCategory('1', 'Kitchen'),
        })),
      'POST /employee/clock/category_switches': () => {
        switched = true;
        return Response.json({
          action: 'switch_work_category',
          switch: {
            id: '1', sequence_number: 1, from_work_category_id: '1', from_work_category_name: 'Kitchen', to_work_category_id: '2',
            to_work_category_name: 'Prep', switched_at: '2026-12-07T10:00:00+10:00', capture_channel: 'phone', actor_name: null, reason: null,
          },
          work_category: workCategory('2', 'Prep'),
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect(await within(clockCard).findByText('Harbor Yard · Kitchen')).toBeTruthy();
    await userEvent.selectOptions(within(clockCard).getByRole('combobox', { name: 'Switch to job' }), '2');
    await userEvent.click(within(clockCard).getByRole('button', { name: 'Switch work' }));

    expect(await within(clockCard).findByText('Harbor Yard · Prep')).toBeTruthy();
    expect(within(clockCard).queryByText('Harbor Yard · Kitchen')).toBeNull();
    const switcher = within(clockCard).getByTestId('work-category-switch');
    expect(within(switcher).getByText('Switched to Prep.')).toBeTruthy();
    expect(within(switcher).getByRole('alert').textContent).toMatch(/couldn.t be refreshed just now/);
  });

  it('keeps the confirmation and refresh warning after switching into the only category left to choose', async () => {
    signedIn();
    let switched = false;
    // Only Prep is assigned now; the shift started under Kitchen.
    const onlyPrep = { ...workChoices, allowed_work_categories: [{ id: '2', name: 'Prep', code: 'PR' }] };
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => (switched
        ? Response.json({ error: 'Unavailable' }, { status: 500 })
        : Response.json({
          status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T10:00:00+10:00', local_date: '2026-12-07',
          active_shift: workingShift, recent_shifts: [workingShift], work_choices: onlyPrep,
          clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null,
          work_category: workCategory('1', 'Kitchen'),
        })),
      'POST /employee/clock/category_switches': () => {
        switched = true;
        return Response.json({
          action: 'switch_work_category',
          switch: {
            id: '1', sequence_number: 1, from_work_category_id: '1', from_work_category_name: 'Kitchen', to_work_category_id: '2',
            to_work_category_name: 'Prep', switched_at: '2026-12-07T10:00:00+10:00', capture_channel: 'phone', actor_name: null, reason: null,
          },
          work_category: workCategory('2', 'Prep'),
        }, { status: 201 });
      },
    }));

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    await userEvent.click(await within(clockCard).findByRole('button', { name: 'Switch to Prep' }));
    await userEvent.click(within(clockCard).getByRole('button', { name: 'Switch' }));

    expect(await within(clockCard).findByText('Harbor Yard · Prep')).toBeTruthy();
    const switcher = within(clockCard).getByTestId('work-category-switch');
    expect(within(switcher).getByText('Switched to Prep.')).toBeTruthy();
    expect(within(switcher).getByRole('alert').textContent).toMatch(/couldn.t be refreshed just now/);
    // Nothing else is assigned, so the switch button is gone too.
    expect(within(switcher).queryByRole('combobox', { name: 'Switch to job' })).toBeNull();
    expect(within(switcher).queryByRole('button')).toBeNull();
  });

  it('offers no category switch where the server keeps clock rules closed (a real Phone clock company)', async () => {
    signedIn();
    const fetchMock = respond({
      ...baseRoutes,
      '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: false, features: { stubs: false, phone_clock: true } }),
      'GET /employee/clock': () => Response.json({
        status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T10:00:00+10:00', local_date: '2026-12-07',
        active_shift: workingShift, recent_shifts: [workingShift], work_choices: workChoices,
      }),
    });
    vi.stubGlobal('fetch', fetchMock);

    render(<EmployeeApp />);
    const clockCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect(await within(clockCard).findByText('Harbor Yard · Kitchen')).toBeTruthy();
    expect(within(clockCard).queryByRole('combobox', { name: 'Switch to job' })).toBeNull();
    expect(within(clockCard).queryByTestId('work-category-switch')).toBeNull();
    expect(within(clockCard).queryByTestId('hours-alert')).toBeNull();
    expect(fetchMock.mock.calls.some(([input]) => String(input).includes('/employee/clock/category_switches'))).toBe(false);
  });
});

describe('switching work on the phone clock with one other job', () => {
  const entry = {
    id: '1', sequence_number: 1, from_work_category_id: '1', from_work_category_name: 'Kitchen', to_work_category_id: '2',
    to_work_category_name: 'Prep', switched_at: '2026-12-07T10:00:00+10:00', capture_channel: 'phone', actor_name: null, reason: null,
  };

  /** The clock card with the switch mocked: `answers` are the POST's answers in order, the last one repeating. */
  async function openSwitcher({ choices = workChoices, serverNow = '2026-12-07T10:00:00+10:00', answers = ['ok'], currentName = 'Kitchen' }: {
    choices?: typeof workChoices; serverNow?: string; answers?: ('ok' | 'down' | 'lost' | 'locked')[]; currentName?: string;
  } = {}) {
    signedIn();
    const bodies: Record<string, unknown>[] = [];
    let reads = 0;
    let switched = false;
    const category = () => (switched ? { ...workCategory('2', 'Prep'), switches: [entry] } : workCategory('1', currentName));
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => {
        reads += 1;
        return Response.json({
          status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: serverNow, local_date: '2026-12-07',
          active_shift: workingShift, recent_shifts: [workingShift], work_choices: choices,
          clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null, work_category: category(),
        });
      },
      'POST /employee/clock/breaks/start': () => Response.json({ code: 'already_on_break', error: 'Already on a break' }, { status: 409 }),
      'POST /employee/clock/category_switches': ({ body }) => {
        const answer = answers[Math.min(bodies.length, answers.length - 1)];
        bodies.push(body ?? {});
        // Saved on the server, but the answer never arrived.
        if (answer === 'lost') switched = true;
        if (answer === 'down' || answer === 'lost') throw new TypeError('Failed to fetch');
        if (answer === 'locked') return Response.json({ code: 'period_locked', error: 'Locked' }, { status: 409 });
        switched = true;
        return Response.json({ action: 'switch_work_category', switch: entry, work_category: category() }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    const switcher = within(await within(card).findByTestId('work-category-switch'));
    return { card, switcher, bodies, reads: () => reads };
  }

  it('names the job on the button, asks first in Guam time, then switches', async () => {
    const { card, switcher, bodies } = await openSwitcher();
    expect(switcher.queryByRole('combobox')).toBeNull();
    expect(switcher.queryByRole('button', { name: 'Switch work' })).toBeNull();

    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    const question = switcher.getByRole('heading', { name: 'Switch to Prep?' });
    expect(document.activeElement).toBe(question);
    expect(switcher.getByText('Kitchen ends at 10:00 AM Guam time and Prep starts now.')).toBeTruthy();
    expect(switcher.getAllByRole('button').map((button) => button.textContent)).toEqual(['Switch', 'Cancel']);
    expect(bodies).toHaveLength(0);

    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    expect(await switcher.findByText('Switched to Prep.')).toBeTruthy();
    expect(await within(card).findByText('Harbor Yard · Prep')).toBeTruthy();
    expect(bodies).toHaveLength(1);
    expect(bodies[0]).toMatchObject({ work_category_id: '2' });
    expect(switcher.queryByRole('heading', { name: /^Switch to/ })).toBeNull();
    // The new segment waits its first minute before Kitchen is offered.
    expect(switcher.getByRole<HTMLButtonElement>('button', { name: 'You can switch in a moment' }).disabled).toBe(true);
  });

  it('Cancel closes the question without sending anything', async () => {
    const { switcher, bodies, reads } = await openSwitcher();
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    const readsBefore = reads();
    await userEvent.click(switcher.getByRole('button', { name: 'Cancel' }));
    const open = switcher.getByRole('button', { name: 'Switch to Prep' });
    expect(document.activeElement).toBe(open);
    expect(switcher.queryByRole('heading', { name: 'Switch to Prep?' })).toBeNull();
    expect(bodies).toHaveLength(0);
    expect(reads()).toBe(readsBefore);
  });

  it('holds the button for the first minute', async () => {
    const { switcher } = await openSwitcher({ serverNow: '2026-12-07T08:00:59.500+10:00' });
    const button = switcher.getByRole<HTMLButtonElement>('button', { name: 'You can switch in a moment' });
    expect(button.disabled).toBe(true);
    expect(switcher.queryByRole('button', { name: 'Switch to Prep' })).toBeNull();
    await waitFor(() => expect(button.textContent).toBe('Switch to Prep'), { timeout: 4000 });
    expect(button.disabled).toBe(false);
  });

  it('keeps the question and the action key after a dropped connection', async () => {
    const { switcher, bodies } = await openSwitcher({ answers: ['down', 'ok'] });
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    expect(await switcher.findByText("We couldn't confirm the switch. Tap Switch again to finish it safely.")).toBeTruthy();
    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    expect(await switcher.findByText('Switched to Prep.')).toBeTruthy();
    expect(bodies).toHaveLength(2);
    expect(bodies[1].action_key).toBe(bodies[0].action_key);
  });

  it('Cancel after a dropped connection reads the clock again and drops the old key', async () => {
    const { switcher, bodies, reads } = await openSwitcher({ answers: ['down', 'ok'] });
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    await switcher.findByText(/Tap Switch again/);
    const readsBefore = reads();
    await userEvent.click(switcher.getByRole('button', { name: 'Cancel' }));
    expect(switcher.queryByText(/Tap Switch again/)).toBeNull();
    await waitFor(() => expect(reads()).toBe(readsBefore + 1));
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    await switcher.findByText('Switched to Prep.');
    expect(bodies[1].action_key).not.toBe(bodies[0].action_key);
  });

  it('drops the unconfirmed notice once a refresh shows the switch saved', async () => {
    const { card, switcher } = await openSwitcher({ answers: ['lost'] });
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    await switcher.findByText(/Tap Switch again/);
    // A refused break reads the clock again. Lunch is the only break offered by default (W-B1).
    await userEvent.click(within(card).getByRole('button', { name: /^Lunch/ }));
    expect(await within(card).findByText('Harbor Yard · Prep')).toBeTruthy();
    expect(switcher.queryByRole('heading', { name: /^Switch to/ })).toBeNull();
    expect(switcher.queryByText(/Tap Switch again/)).toBeNull();
  });

  it('names only the new job when the current job has a blank name', async () => {
    const { switcher } = await openSwitcher({
      choices: { ...workChoices, allowed_work_categories: [{ id: '2', name: 'Prep', code: 'PR' }] }, currentName: '   ',
    });
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    expect(switcher.getByText('Prep starts at 10:00 AM Guam time.')).toBeTruthy();
  });

  it('shows a refusal under the question', async () => {
    const { switcher } = await openSwitcher({ answers: ['locked'] });
    await userEvent.click(switcher.getByRole('button', { name: 'Switch to Prep' }));
    await userEvent.click(switcher.getByRole('button', { name: 'Switch' }));
    expect(await switcher.findByText(/pay period is locked/)).toBeTruthy();
    expect(switcher.getByRole('button', { name: 'Cancel' })).toBeTruthy();
  });

  it('keeps the picker with two or more other jobs', async () => {
    const { switcher, bodies } = await openSwitcher({ choices: threeWorkChoices });
    const picker = switcher.getByRole('combobox', { name: 'Switch to job' });
    expect(within(picker).getAllByRole('option').map((option) => option.textContent)).toEqual(['Choose a job', 'Prep', 'Front counter']);
    expect(switcher.queryByRole('button', { name: /^Switch to/ })).toBeNull();
    await userEvent.selectOptions(picker, '2');
    await userEvent.click(switcher.getByRole('button', { name: 'Switch work' }));
    expect(await switcher.findByText('Switched to Prep.')).toBeTruthy();
    expect(bodies).toHaveLength(1);
  });
});
