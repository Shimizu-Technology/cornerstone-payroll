// @vitest-environment jsdom
// Polish on the employee phone clock: review badges, plain words, the job and
// site the next clock-in starts on, and a refresh that never blanks the page.
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';

type Json = Record<string, unknown>;

function respond(routes: Record<string, () => Response | Promise<Response>>): typeof fetch {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const handler = routes[`${(init?.method ?? 'GET').toUpperCase()} ${path}`];
    return handler ? handler() : new Response(null, { status: 404 });
  });
}

const baseRoutes = {
  'GET /employee/links': () => Response.json({ links: [{ id: 40, company_name: 'Demo Bakery Co', status: 'active', demo: true }] }),
  'GET /employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
};

function shift(overrides: Json = {}): Json {
  return {
    id: '801', status: 'completed', entry_source: 'phone', timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-05T08:05:00+10:00', clocked_out_at: '2026-12-05T12:05:00+10:00',
    clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', workweek_started_on: '2026-11-29',
    crosses_midnight: false, worked_seconds: 14_400, paid_break_seconds: 0, unpaid_break_seconds: 0,
    active_break: null, punches: [], breaks: [], exceptions: [], recoveries: [],
    ...overrides,
  };
}

function recovery(overrides: Json = {}): Json {
  return {
    id: '31', recovery_kind: 'outage_shift', recovery_source: 'missed_punch', entry_kind: 'completed_work', reason: 'Stayed to close',
    occurred_at: '2026-12-05T18:00:00+10:00', work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam', actor_name: 'Ana Cruz',
    changes_summary: { summary: 'Logged completed work', before: null, after: {} },
    ...overrides,
  };
}

const logged = (overrides: Json = {}): Json => shift({ entry_source: 'manual_recovery', recoveries: [recovery()], ...overrides });

const sites = [
  { id: '101', name: 'Harbor Kitchen', code: 'HK', timezone: 'Pacific/Guam', is_primary: false },
  { id: '102', name: 'Main Line', code: 'ML', timezone: 'Pacific/Guam', is_primary: true },
];
const categories = [
  { id: '201', name: 'Prep line', code: 'P' },
  { id: '202', name: 'Dish station', code: 'D' },
];
const workChoice = {
  id: '1', shift_id: '801', punch_id: '1', worker_assignment_id: '1', assignment_version: 3,
  site_id: '101', site_name: 'Harbor Kitchen', site_status: 'active',
  work_category_id: '201', work_category_name: 'Prep line', work_category_status: 'active',
  recorded_at: '2026-12-05T08:05:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam',
};
const toDish = {
  id: '9', sequence_number: 1, from_work_category_name: 'Prep line', to_work_category_id: '202', to_work_category_name: 'Dish station',
  switched_at: '2026-12-05T10:00:00+10:00', capture_channel: 'phone',
};

function clockState(recent: Json[], overrides: Json = {}): Json {
  return {
    status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-06T10:00:00+10:00', local_date: '2026-12-06',
    active_shift: null, recent_shifts: recent,
    work_choices: { assignment_version: 3, allowed_sites: sites, allowed_work_categories: categories },
    ...overrides,
  };
}

function show(recent: Json[], overrides: Json = {}): void {
  vi.stubGlobal('fetch', respond({ ...baseRoutes, 'GET /employee/clock': () => Response.json(clockState(recent, overrides)) }));
  render(<EmployeeApp />);
}

beforeEach(() => {
  window.history.pushState({}, '', '/clock');
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});
afterAll(() => { vi.unstubAllEnvs(); });
afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

describe('the badge on a finished shift', () => {
  it.each([
    ['logged work still pending', logged({ review_status: 'pending' }), 'Waiting for approval'],
    ['logged work sent back', logged({ review_status: 'needs_correction' }), 'Needs correction'],
    ['approved logged work', logged({ review_status: 'approved' }), 'Approved'],
    ['logged work turned down', logged({ review_status: 'denied' }), 'Not approved'],
    ['a freshly completed phone shift', shift({ review_status: 'pending' }), 'Waiting for approval'],
    ['a server that does not say', logged(), 'Saved'],
  ])('%s', async (_name, row, label) => {
    show([row]);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByText(label)).toBeTruthy();
    for (const other of ['Waiting for approval', 'Approved', 'Not approved', 'Needs correction', 'Saved'].filter((text) => text !== label)) {
      expect(within(list).queryByText(other)).toBeNull();
    }
  });
});

it('uses the company name in both the break total and the saved break', async () => {
  show([shift({
    break_totals: { unpaid_break_seconds: 1800 },
    breaks: [{
      id: '91', status: 'completed', break_type: 'unpaid_meal', break_type_label: 'Midday pause',
      started_at: '2026-12-05T11:00:00+10:00', ended_at: '2026-12-05T11:30:00+10:00',
      start_work_date: '2026-12-05', workweek_started_on: '2026-11-29', duration_seconds: 1800,
      qualifying_unpaid_meal: true, meal_relief_source: 'company_policy',
    }],
  })]);
  const list = within(await screen.findByRole('list', { name: 'Recent shifts' }));
  expect(list.getByTestId('shift-break-totals').textContent).toBe('Midday pause (unpaid) 30m');
  expect(list.getByText(/Midday pause · 30m/)).toBeTruthy();
});

describe('the long-day badge', () => {
  it.each([
    [false, false, 'Long day (over 14h)'],
    [true, false, 'Long day (over 14h)'],
    [false, true, 'Long-day note saved'],
    [true, true, 'Long-day note saved'],
  ])('overnight %s, note saved %s: %s', async (overnight, noted, label) => {
    show([shift({ policy_summary: {
      split_shift_exceeds_14_hours: true, overnight_split_shift: overnight, split_shift_emergency_recorded: noted, workday_meal_waivers: {},
    } })]);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByText(label)).toBeTruthy();
    expect(list.textContent).not.toMatch(/split|>14h/i);
    await userEvent.setup().click(within(list).getByRole('button', { name: 'Add a skipped-lunch or long-day note' }));
    await userEvent.setup().selectOptions(within(list).getByLabelText('What is this about?'), 'split_shift_emergency');
    expect(within(list).getByLabelText('An emergency needed me to work shifts spread over more than 14 hours')).toBeTruthy();
  });
});

describe('where the next clock-in starts', () => {
  const picked = async (): Promise<{ site: string; category: string | null }> => {
    const site = await screen.findByRole('combobox', { name: 'Site' }) as HTMLSelectElement;
    const chips = within(screen.getByTestId('clock-work-chips')).getAllByRole('button');
    return { site: site.value, category: chips.find((chip) => chip.getAttribute('aria-pressed') === 'true')?.textContent ?? null };
  };
  const starts = async (expected: { site: string; category: string | null }): Promise<void> => {
    await screen.findByTestId('clock-work-chips');
    await waitFor(async () => expect(await picked()).toEqual(expected));
  };

  it('is the job the last shift ended on, not the one it started on', async () => {
    show([shift({ work_choice: workChoice, work_category_switches: [toDish] })]);
    await starts({ site: '101', category: 'Dish station' });
  });

  it('puts Clock in above the pickers once a job is picked, and below them when one still has to be chosen', async () => {
    const buttonFirst = async (): Promise<boolean> => {
      const chips = await screen.findByTestId('clock-work-chips');
      const button = screen.getByRole('button', { name: 'Clock in' });
      return Boolean(button.compareDocumentPosition(chips) & Node.DOCUMENT_POSITION_FOLLOWING);
    };
    show([shift({ work_choice: workChoice, work_category_switches: [toDish] })]);
    await starts({ site: '101', category: 'Dish station' });
    expect(await buttonFirst()).toBe(true);
    // Changing the pick never moves the button under the finger.
    await userEvent.setup().click(within(screen.getByTestId('clock-work-chips')).getAllByRole('button')[0]);
    expect(await buttonFirst()).toBe(true);
    cleanup();

    show([shift({ work_choice: workChoice, work_category_switches: [{ ...toDish, to_work_category_id: '299', to_work_category_name: 'Night bake' }] })]);
    await starts({ site: '102', category: null });
    expect(await buttonFirst()).toBe(false);
  });

  it('falls back to the usual site when the last job is no longer theirs, rather than an earlier job', async () => {
    show([shift({ work_choice: workChoice, work_category_switches: [{ ...toDish, to_work_category_id: '299', to_work_category_name: 'Night bake' }] })]);
    await starts({ site: '102', category: null });
  });

  it('is the primary site with a job picked up only after clocking in', async () => {
    show([shift({ work_category_switches: [toDish] })]);
    await starts({ site: '102', category: 'Dish station' });
  });

  it('is the primary site for a worker whose only history is time they logged without a job', async () => {
    show([logged({ review_status: 'pending' })]);
    await starts({ site: '102', category: null });
  });

  it('stays blank after a real punch with no job, even with logged time since', async () => {
    show([
      logged({ id: '802', clocked_in_at: '2026-12-05T18:00:00+10:00', clocked_out_at: '2026-12-05T19:00:00+10:00' }),
      shift(),
    ]);
    await starts({ site: '', category: null });
  });
});

describe('plain words', () => {
  const meal = (overrides: Json): Json => ({
    id: '71', break_type: 'unpaid_meal', status: 'completed', start_work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam',
    started_at: '2026-12-05T10:00:00+10:00', ended_at: '2026-12-05T10:12:00+10:00', duration_seconds: 720,
    minimum_unpaid_meal_seconds: 1800, paid: true, qualifying_unpaid_meal: false, fully_relieved: false, notes: null,
    ...overrides,
  });

  it('gives the length as the reason a short meal was paid, and Interrupted only for a long one', async () => {
    show([shift({ breaks: [
      meal({}),
      meal({ id: '72', duration_seconds: 2400, ended_at: '2026-12-05T10:40:00+10:00' }),
      meal({ id: '73', duration_seconds: 2400, fully_relieved: true, qualifying_unpaid_meal: true, paid: false }),
    ] })]);
    const breaks = within(await screen.findByRole('list', { name: 'Recorded breaks' })).getAllByRole('listitem').map((row) => row.textContent);
    expect(breaks[0]).toContain('Lunch · 12m (Paid · under 30 min)');
    expect(breaks[1]).toContain('(Paid · interrupted)');
    expect(breaks[2]).toContain('(Unpaid · 30+ min off duty)');
  });

  it('puts the punch time in the badge and labels the time now', async () => {
    const active = shift({ status: 'working', clocked_in_at: '2026-12-06T08:05:00+10:00', clocked_out_at: null, clock_in_work_date: '2026-12-06', clock_out_work_date: null, worked_seconds: null });
    show([active], { status: 'working', active_shift: active });
    expect((await screen.findByTestId('clock-status-chip')).textContent).toBe('Clocked in at 8:05 AM');
    expect(screen.getByTestId('clock-live-time').textContent).toMatch(/^Now Sun, Dec 6, 10:00 AM Guam time$/);
  });

  it('says what staff changed without audit words, and never a raw time zone name', async () => {
    show([shift({ recoveries: [recovery({
      entry_kind: 'recovery', recovery_kind: 'missed_clock_out', reason: 'Left without clocking out',
      changes_summary: { summary: 'Staff clocked the worker out', before: null, after: {} },
    })] })]);
    expect(await screen.findByText('Your manager or office clocked you out.')).toBeTruthy();
    expect(screen.getByText('Time added or changed')).toBeTruthy();
    await userEvent.setup().click(screen.getByRole('button', { name: 'Add missed time' }));
    expect(document.body.textContent).not.toMatch(/Pacific\/Guam|audit|Manual|recover|flight|lesson/i);
  });
});

describe('refreshing after a withdrawal', () => {
  it('keeps the page on screen while the fresh lists load, then leaves a note in the same place', async () => {
    let withdrawn = false;
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => { release = resolve; });
    const entry = (id: string, canWithdraw: boolean): Json => ({
      shift_id: id, can_withdraw: canWithdraw, withdraw_blocked_reason: null, can_request_change: true, change_blocked_reason: null,
      effective: { clocked_in_at: '2026-12-04T22:05:00.000000Z', clocked_out_at: '2026-12-05T02:05:00.000000Z', unpaid_break_seconds: 0 }, change_request: null,
    });
    const before = shift({ id: '803', clocked_in_at: '2026-12-05T14:00:00+10:00', clocked_out_at: '2026-12-05T15:00:00+10:00' });
    const after = shift({ id: '790', clocked_in_at: '2026-12-04T08:00:00+10:00', clocked_out_at: '2026-12-04T12:00:00+10:00', clock_in_work_date: '2026-12-04', clock_out_work_date: '2026-12-04' });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': async () => {
        if (withdrawn) await held;
        return Response.json(clockState(withdrawn ? [before, after] : [before, logged({ review_status: 'pending' }), after]));
      },
      'GET /employee/clock/entry_changes': async () => {
        if (withdrawn) await held;
        return Response.json({ shifts: withdrawn ? [entry('803', false)] : [entry('803', false), entry('801', true)], withdrawn_entries: [] });
      },
      'POST /employee/clock/entry_changes/withdrawals': () => {
        withdrawn = true;
        return Response.json({ withdrawal: {
          id: '56', shift_id: '801', kind: 'withdrawal', status: 'withdrawn', reason: 'Wrong day', requested_clocked_in_at: null, requested_clocked_out_at: null,
          requested_unpaid_break_seconds: null, requested_at: '2026-12-06T00:00:00.000000Z', decided_at: null, decision_reason: null,
        } }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Withdraw' }));
    await user.keyboard('Wrong day{Enter}');
    await waitFor(() => expect(screen.queryByRole('form', { name: 'Withdraw this entry' })).toBeNull());

    // Both reads are still in flight: every shift and the clock stay up, with no loading rows.
    const list = screen.getByRole('list', { name: 'Recent shifts' });
    expect(list.children).toHaveLength(3);
    expect(screen.getByRole('button', { name: 'Clock in' })).toBeTruthy();
    expect(screen.queryByLabelText(/^Loading/)).toBeNull();

    release();
    const note = await screen.findByTestId('entry-just-withdrawn');
    expect(Array.from(list.children).indexOf(note)).toBe(1);
    expect(list.children).toHaveLength(3);
    await waitFor(() => expect(document.activeElement).toBe(note));
  });
});

describe('the waiting-for-approval count', () => {
  it('recounts after a withdrawal, though the worker stays clocked out', async () => {
    let withdrawn = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState(withdrawn ? [] : [logged({ review_status: 'pending' })], { cutoff_controls_enabled: true })),
      'GET /employee/clock/cutoff_notice': () => Response.json({
        cutoff_notice: null,
        waiting_for_approval: {
          count: withdrawn ? 1 : 2, cutoff_at: '2026-12-17T17:00:00+10:00', cutoff_passed: false, time_zone: 'Pacific/Guam',
          period: { start_date: '2026-12-01', end_date: '2026-12-15' },
        },
      }),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: withdrawn ? [] : [{
          shift_id: '801', can_withdraw: true, withdraw_blocked_reason: null, can_request_change: true, change_blocked_reason: null,
          effective: { clocked_in_at: '2026-12-04T22:05:00.000000Z', clocked_out_at: '2026-12-05T02:05:00.000000Z', unpaid_break_seconds: 0 }, change_request: null,
        }],
        withdrawn_entries: [],
      }),
      'POST /employee/clock/entry_changes/withdrawals': () => {
        withdrawn = true;
        return Response.json({ withdrawal: {
          id: '56', shift_id: '801', kind: 'withdrawal', status: 'withdrawn', reason: 'Wrong day', requested_clocked_in_at: null, requested_clocked_out_at: null,
          requested_unpaid_break_seconds: null, requested_at: '2026-12-06T00:00:00.000000Z', decided_at: null, decision_reason: null,
        } }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    expect(await screen.findByText('2 shifts waiting for approval.')).toBeTruthy();
    const user = userEvent.setup();
    await user.click(within(await screen.findByTestId('entry-changes-801')).getByRole('button', { name: 'Withdraw' }));
    await user.keyboard('Wrong day{Enter}');
    expect(await screen.findByText('1 shift waiting for approval.')).toBeTruthy();
  });
});

describe('recent time change answers', () => {
  const shiftIds = ['801', '802', '803', '804'];
  const requests = shiftIds.map((id, index) => ({
    id: String(900 + index), shift_id: id, kind: 'change', status: index === 2 ? 'rejected' : 'approved',
    reason: 'Fix my start time', requested_clocked_in_at: null, requested_clocked_out_at: null, requested_unpaid_break_seconds: null,
    requested_at: '2026-12-06T00:00:00Z', decided_at: `2026-12-06T0${index + 1}:00:00Z`,
    decision_reason: `Checked shift ${id}.`,
  }));
  const entryShifts = requests.map((request) => ({
    shift_id: request.shift_id, can_withdraw: false, can_request_change: true,
    effective: { clocked_in_at: '2026-12-04T22:05:00.000Z', clocked_out_at: '2026-12-05T02:05:00.000Z', unpaid_break_seconds: 0 },
    change_request: request,
  }));

  it('includes a new answer for an older shift outside the 20 cards and points only to cards still listed', async () => {
    const recentIds = Array.from({ length: 20 }, (_, index) => String(820 - index));
    const outsideRecentShifts = [
      { id: '800', decidedAt: '2026-12-06T08:00:00Z' },
      { id: '799', decidedAt: '2026-12-05T08:00:00Z' },
    ].map(({ id, decidedAt }) => ({
      ...entryShifts[0], shift_id: id,
      effective: { clocked_in_at: '2026-12-03T22:05:00Z', clocked_out_at: '2026-12-04T02:05:00Z', unpaid_break_seconds: 0 },
      change_request: {
        ...requests[0], id, shift_id: id, requested_at: '2026-12-04T03:00:00Z', decided_at: decidedAt,
        decision_reason: `Checked shift ${id}.`,
      },
    }));
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState(recentIds.map(id => shift({ id })), {
        server_now: '2026-12-06T10:00:00Z',
      })),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [...entryShifts, ...outsideRecentShifts], withdrawn_entries: [],
      }),
    }));
    render(<EmployeeApp />);
    const answers = within(await screen.findByRole('region', { name: 'Time change answers' }));
    expect(answers.getAllByRole('listitem').map(item => within(item).getByText(/Reviewer note:/).textContent))
      .toEqual(['Reviewer note: Checked shift 800.', 'Reviewer note: Checked shift 804.', 'Reviewer note: Checked shift 803.']);
    expect(answers.getByText('For older answers, check the shift’s card if it’s still listed under Recent shifts.')).toBeTruthy();
    const history = within(await screen.findByRole('list', { name: 'Recent shifts' }));
    expect(history.getAllByRole('listitem')).toHaveLength(20);
    expect(history.queryByTestId('entry-changes-800')).toBeNull();
    expect(history.queryByTestId('entry-changes-799')).toBeNull();
    expect(within(history.getByTestId('entry-changes-801')).getByText('Reviewer note: Checked shift 801.')).toBeTruthy();
  });

  it('keeps the newest shifts when answers share a time or have none', async () => {
    const shifts = entryShifts.map(entry => ({
      ...entry, change_request: { ...entry.change_request, decided_at: entry.shift_id === '804' ? null : '2026-12-06T00:00:00Z' },
    }));
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState(shiftIds.map(id => shift({ id })))),
      'GET /employee/clock/entry_changes': () => Response.json({ shifts, withdrawn_entries: [] }),
    }));
    render(<EmployeeApp />);
    const answers = within(await screen.findByRole('region', { name: 'Time change answers' }));
    expect(answers.getAllByText(/Reviewer note:/).map(note => note.textContent))
      .toEqual(['Reviewer note: Checked shift 804.', 'Reviewer note: Checked shift 803.', 'Reviewer note: Checked shift 802.']);
  });

  it('drops a refusal when the same shift gets a new request waiting for review', async () => {
    const rejected = entryShifts[2];
    const latest = {
      ...rejected.change_request, id: '920', status: 'pending', requested_at: '2026-12-06T04:00:00Z',
      decided_at: null, decision_reason: null, reason: 'Found the opening time', requested_clocked_in_at: '2026-12-04T22:10:00Z',
      requested_clocked_out_at: '2026-12-05T02:05:00Z',
    };
    let requestedAgain = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([shift({ id: '803', review_status: 'pending' })])),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [{ ...rejected, can_request_change: !requestedAgain, change_request: requestedAgain ? latest : rejected.change_request }],
        withdrawn_entries: [],
      }),
      'POST /employee/clock/entry_changes/change_requests': () => {
        requestedAgain = true;
        return Response.json({ change_request: latest }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const answers = await screen.findByRole('region', { name: 'Time change answers' });
    expect(within(answers).getByText('Change not approved')).toBeTruthy();
    const row = within(await screen.findByTestId('entry-changes-803'));
    await user.click(row.getByRole('button', { name: 'Request change' }));
    const form = within(row.getByRole('form', { name: 'Request a change' }));
    await user.clear(form.getByLabelText('Start time'));
    await user.type(form.getByLabelText('Start time'), '08:10');
    await user.type(form.getByLabelText('Reason'), latest.reason);
    await user.click(form.getByRole('button', { name: 'Send for approval' }));
    expect(await row.findByText('Sent for approval')).toBeTruthy();
    expect(row.queryByText('Change not approved')).toBeNull();
    expect(row.queryByText('Reviewer note: Checked shift 803.')).toBeNull();
    expect(screen.queryByRole('region', { name: 'Time change answers' })).toBeNull();
  });
});

describe('asking again after an approved change', () => {
  it.each([['approved', 'Change approved'], ['rejected', 'Change not approved']])(
    'shows the %s answer and reason in the time clock summary', async (status, label) => {
      vi.stubGlobal('fetch', respond({
        ...baseRoutes,
        'GET /employee/clock': () => Response.json(clockState([shift({ review_status: 'pending' })])),
        'GET /employee/clock/entry_changes': () => Response.json({
          shifts: [{
            shift_id: '801', can_withdraw: false, withdraw_blocked_reason: null, can_request_change: true, change_blocked_reason: null,
            effective: { clocked_in_at: '2026-12-04T22:05:00.000000Z', clocked_out_at: '2026-12-05T02:05:00.000000Z', unpaid_break_seconds: 0 },
            change_request: {
              id: '55', shift_id: '801', kind: 'change', status, reason: 'Left at 11:30', requested_clocked_in_at: null, requested_clocked_out_at: null,
              requested_unpaid_break_seconds: null, requested_at: '2026-12-06T00:00:00.000000Z', decided_at: '2026-12-06T01:00:00.000000Z', decision_reason: 'Checked the closing log.',
            },
          }],
          withdrawn_entries: [],
        }),
      }));
      render(<EmployeeApp />);
      const answers = within(await screen.findByRole('region', { name: 'Time change answers' }));
      expect(answers.getByText('Shift starting Dec 5, 2026, 8:05 AM Guam time')).toBeTruthy();
      expect(answers.getByText(label)).toBeTruthy();
      expect(answers.getByText('Reviewer note: Checked the closing log.')).toBeTruthy();
    },
  );

  it('steps back to a text button that still opens the form', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState([shift({ review_status: 'pending' })])),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [{
          shift_id: '801', can_withdraw: false, withdraw_blocked_reason: null, can_request_change: true, change_blocked_reason: null,
          effective: { clocked_in_at: '2026-12-04T22:05:00.000000Z', clocked_out_at: '2026-12-05T02:05:00.000000Z', unpaid_break_seconds: 0 },
          change_request: {
            id: '55', shift_id: '801', kind: 'change', status: 'approved', reason: 'Left at 11:30', requested_clocked_in_at: null, requested_clocked_out_at: null,
            requested_unpaid_break_seconds: null, requested_at: '2026-12-06T00:00:00.000000Z', decided_at: '2026-12-06T01:00:00.000000Z', decision_reason: null,
          },
        }],
        withdrawn_entries: [],
      }),
    }));
    render(<EmployeeApp />);
    const row = await screen.findByTestId('entry-changes-801');
    expect(within(row).queryByRole('button', { name: 'Request change' })).toBeNull();
    const again = within(row).getByRole('button', { name: 'Need another change?' });
    expect(again.classList.contains('emp-btn')).toBe(false);
    await userEvent.setup().click(again);
    expect(within(row).getByRole('form', { name: 'Request a change' })).toBeTruthy();
  });
});
