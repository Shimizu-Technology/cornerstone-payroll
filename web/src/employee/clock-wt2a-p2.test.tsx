// @vitest-environment jsdom
// Dec 19 QA walkthrough P2 fixes (WT2-A): rows #1, #2, #4, #5 and #10.
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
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

const baseRoutes = {
  '/employee/links': () => Response.json({ links: [{ id: 40, company_name: 'Harbor Finch Kitchen Demo', status: 'active', demo: true }] }),
  '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
};

function completedShift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801',
    status: 'completed',
    entry_source: 'phone',
    timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-05T14:12:00+10:00',
    clocked_out_at: '2026-12-05T15:45:00+10:00',
    clock_in_work_date: '2026-12-05',
    clock_out_work_date: '2026-12-05',
    workweek_started_on: '2026-11-29',
    crosses_midnight: false,
    worked_seconds: 5580,
    paid_break_seconds: 0,
    unpaid_break_seconds: 0,
    active_break: null,
    punches: [],
    breaks: [],
    exceptions: [],
    recoveries: [],
    ...overrides,
  };
}

function clockState(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    status: 'clocked_out',
    can_clock: true,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-06T10:00:00+10:00',
    local_date: '2026-12-06',
    active_shift: null,
    recent_shifts: [],
    ...overrides,
  };
}

function entryShift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    shift_id: '801',
    can_withdraw: false,
    withdraw_blocked_reason: null,
    can_request_change: true,
    change_blocked_reason: null,
    effective: { clocked_in_at: '2026-12-05T04:12:00.000000Z', clocked_out_at: '2026-12-05T05:45:00.000000Z', unpaid_break_seconds: 0 },
    change_request: null,
    ...overrides,
  };
}

beforeEach(() => {
  window.history.pushState({}, '', '/clock');
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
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

describe('#1 an approved change shows its times and hours in Recent shifts', () => {
  it('shows the corrected start, end, unpaid meal and hours, keeping the recorded times as a note', async () => {
    const corrected = completedShift({
      correction: {
        revision_number: 1,
        clocked_in_at: '2026-12-05T14:05:00+10:00',
        clocked_out_at: '2026-12-05T15:45:00+10:00',
        clock_in_work_date: '2026-12-05',
        clock_out_work_date: '2026-12-05',
        worked_seconds: 6000,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        recorded_at: '2026-12-06T09:00:00+10:00',
      },
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [corrected] })),
      'GET /employee/clock/entry_changes': () => Response.json({
        shifts: [entryShift({
          can_request_change: false,
          effective: { clocked_in_at: '2026-12-05T04:05:00.000000Z', clocked_out_at: '2026-12-05T05:45:00.000000Z', unpaid_break_seconds: 0 },
          change_request: {
            id: '901', shift_id: '801', kind: 'change', status: 'approved', reason: 'Started at 2:05',
            requested_clocked_in_at: '2026-12-05T04:05:00.000000Z', requested_clocked_out_at: '2026-12-05T05:45:00.000000Z',
            requested_unpaid_break_seconds: null, requested_at: '2026-12-05T08:00:00Z', decided_at: '2026-12-05T23:00:00Z', decision_reason: null,
          },
        })],
        withdrawn_entries: [],
      }),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    const times = within(list).getByTestId('shift-times');
    expect(times.textContent).toMatch(/2:05\sPM.*3:45\sPM.* · 1h 40m$/);
    expect(times.textContent).not.toContain('2:12');
    expect(within(list).getByTestId('shift-recorded-times').textContent).toMatch(/First recorded 2:12\sPM.*3:45\sPM.* · 1h 33m\./);
    const status = await within(list).findByTestId('entry-change-status');
    expect(status.textContent).toContain('Change approved');
    expect(status.textContent).toMatch(/Asked for 2:05\sPM – 3:45\sPM/);
  });

  it('uses the corrected unpaid break in the break line', async () => {
    const corrected = completedShift({
      unpaid_break_seconds: 1900,
      break_totals: { unpaid_break_seconds: 1900, unpaid_meal_seconds: 1900 },
      worked_seconds: 3680,
      correction: {
        revision_number: 2,
        clocked_in_at: '2026-12-05T14:05:00+10:00',
        clocked_out_at: '2026-12-05T15:45:00+10:00',
        clock_in_work_date: '2026-12-05',
        clock_out_work_date: '2026-12-05',
        worked_seconds: 4200,
        paid_break_seconds: 0,
        unpaid_break_seconds: 1800,
      },
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [corrected] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByTestId('shift-break-totals').textContent).toBe('Unpaid lunch 30m');
    expect(within(list).getByTestId('shift-times').textContent).toMatch(/1h 10m$/);
  });

  const punch = (id: string, type: string, at: string) => ({
    id, punch_type: type, capture_channel: 'manual_recovery', occurred_at: at, work_date: '2026-12-05', workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam',
    location_check: null,
  });
  const punches = [punch('1', 'clock_in', '2026-12-05T14:12:00+10:00'), punch('2', 'clock_out', '2026-12-05T15:45:00+10:00')];

  it('tucks the first punches behind a closed, labelled line once a change is approved', async () => {
    const corrected = completedShift({
      punches,
      correction: {
        revision_number: 1, clocked_in_at: '2026-12-05T14:05:00+10:00', clocked_out_at: '2026-12-05T15:45:00+10:00',
        clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', worked_seconds: 6000, paid_break_seconds: 0, unpaid_break_seconds: 0,
      },
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [corrected] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByTestId('shift-times').textContent).toMatch(/2:05\sPM.*3:45\sPM/);
    expect(within(list).getByTestId('shift-recorded-times').textContent).toContain('Updated by your reviewer. First recorded');
    const original = within(list).getByTestId<HTMLDetailsElement>('shift-original-punches');
    expect(original.open).toBe(false);
    const saved = within(list).getByRole('list', { name: 'Saved punches', hidden: true });
    expect(original.contains(saved)).toBe(true);
    await userEvent.setup().click(within(original).getByText('Original punches (before change)'));
    expect(original.open).toBe(true);
    expect(saved.textContent).toMatch(/Clock in \(added later\).*2:12\sPM/);
  });

  it('keeps the punches in view on a shift with no correction', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [completedShift({ punches })] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByRole('list', { name: 'Saved punches' }).textContent).toMatch(/2:12\sPM/);
    expect(within(list).queryByTestId('shift-original-punches')).toBeNull();
  });

  it('shows a shift with no correction exactly as recorded', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [completedShift()] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByTestId('shift-times').textContent).toMatch(/2:12\sPM.*3:45\sPM.* · 1h 33m$/);
    expect(within(list).queryByTestId('shift-recorded-times')).toBeNull();
  });
});

describe('#2 the Clock out check opens as a sheet above the bottom menu', () => {
  it('is a modal sheet over the page; Escape keeps working and returns focus to Clock out', async () => {
    const posts: unknown[] = [];
    const active = completedShift({ status: 'working', clocked_out_at: null, clock_out_work_date: null, worked_seconds: null, clocked_in_at: '2026-12-06T06:00:00+10:00', clock_in_work_date: '2026-12-06' });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'working', active_shift: active, recent_shifts: [active] })),
      'POST /employee/clock/punches': ({ body }) => { posts.push(body); return new Response(null, { status: 500 }); },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const clockOut = await screen.findByRole('button', { name: 'Clock out' });
    await user.click(clockOut);
    const check = screen.getByRole('alertdialog');
    expect(check.getAttribute('aria-modal')).toBe('true');
    expect(check.textContent).toContain('Clock out now?');
    expect(check.parentElement?.classList.contains('emp-dialog-backdrop')).toBe(true);
    for (const name of ['Clock out now', 'I stopped earlier', 'Keep working']) {
      expect(within(check).getByRole('button', { name })).toBeTruthy();
    }
    await waitFor(() => expect(document.activeElement?.id).toBe('clock-stop-check-heading'));

    await user.keyboard('{Escape}');
    expect(screen.queryByRole('alertdialog')).toBeNull();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Clock out' })));

    // Tapping outside the sheet also keeps working.
    await user.click(screen.getByRole('button', { name: 'Clock out' }));
    await user.click(screen.getByTestId('clock-stop-check-backdrop'));
    expect(screen.queryByRole('alertdialog')).toBeNull();
    expect(posts).toHaveLength(0);
  });
});

describe('#4 and #10 Log completed work keeps the job on another date and confirms in view', () => {
  const site = { id: '102', name: 'Harbor Finch Kitchen', code: 'HFK', timezone: 'Pacific/Guam', is_primary: true };
  const categories = [{ id: '201', name: 'Prep line', code: 'PREP' }, { id: '202', name: 'Dish station', code: 'DISH' }];
  function workChoices(effectiveFrom: string): Record<string, unknown> {
    return {
      assignment_version: 5,
      allowed_sites: [site],
      allowed_work_categories: categories,
      history: [{ assignment_version: 5, effective_from: effectiveFrom, effective_to: null, allowed_sites: [site], allowed_work_categories: categories }],
    };
  }
  const savedShift = completedShift({
    id: '990', entry_source: 'manual_recovery', clocked_in_at: '2026-12-06T09:00:00+10:00', clocked_out_at: '2026-12-06T12:00:00+10:00',
    clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', worked_seconds: 10_800,
    recoveries: [{
      id: '1990', recovery_kind: 'outage_shift', recovery_source: 'missed_punch', entry_kind: 'completed_work', reason: 'Prep for lunch',
      occurred_at: '2026-12-07T09:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
      actor_name: 'Ana Cruz', changes_summary: { summary: 'Logged completed work' },
    }],
  });

  async function openForm(effectiveFrom: string, posts: Array<Record<string, unknown> | null>) {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        server_now: '2026-12-07T09:00:00+10:00', local_date: '2026-12-07', work_choices: workChoices(effectiveFrom),
      })),
      'POST /employee/clock/recoveries': ({ body }) => {
        posts.push(body);
        return Response.json({
          action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed', timezone: 'Pacific/Guam',
          recovery: (savedShift.recoveries as unknown[])[0], shift: savedShift,
        }, { status: 201 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const card = (await screen.findByRole('heading', { name: 'Log completed work' })).closest('section')!;
    await user.click(within(card).getByRole('button', { name: 'Log completed work' }));
    const form = within(card).getByTestId('completed-work-form');
    await user.selectOptions(within(form).getByLabelText('Completed work site'), '102');
    await user.selectOptions(within(form).getByLabelText('Completed work category'), '201');
    return { user, card, form };
  }

  it('keeps Prep line at Harbor Finch Kitchen when the date moves to yesterday, and confirms right under the card', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const { user, form } = await openForm('2026-12-01T00:00:00.000000+10:00', posts);
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-06' } });
    await user.type(within(form).getByLabelText('Start time'), '09:00');
    await user.type(within(form).getByLabelText('End time'), '12:00');
    expect((within(form).getByLabelText('Completed work site') as HTMLSelectElement).value).toBe('102');
    expect((within(form).getByLabelText('Completed work category') as HTMLSelectElement).value).toBe('201');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));

    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({
      recovery_kind: 'completed_work', site_id: '102', work_category_id: '201', assignment_version: 5,
      clocked_in_at: '2026-12-06T09:00:00+10:00',
    });
    // The card remounts once the entry saves, so look it up again.
    const savedCard = (await screen.findByRole('heading', { name: 'Log completed work' })).closest('section')!;
    const saved = await within(savedCard).findByTestId('completed-work-saved');
    expect(saved.getAttribute('role')).toBe('status');
    expect(saved.textContent).toContain('Completed work saved (3h) and sent to your manager for approval.');
    await waitFor(() => expect(document.activeElement).toBe(saved));
  });

  it('says so when the date has no such job, blocks sending, and restores the job when the date goes back', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const { user, form } = await openForm('2026-12-07T00:00:00.000000+10:00', posts);
    await user.type(within(form).getByLabelText('Start time'), '09:00');
    await user.type(within(form).getByLabelText('End time'), '12:00');
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-06' } });
    const warning = await within(form).findByTestId('recovery-choices-refresh-warning');
    expect(warning.textContent).toContain("The job and site you picked aren't listed for that date.");
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    expect(posts).toHaveLength(0);

    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-07' } });
    await waitFor(() => expect(within(form).queryByTestId('recovery-choices-refresh-warning')).toBeNull());
    expect((within(form).getByLabelText('Completed work site') as HTMLSelectElement).value).toBe('102');
    expect((within(form).getByLabelText('Completed work category') as HTMLSelectElement).value).toBe('201');
  });

  it('sends without a job only after Continue without site & category', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const { user, form } = await openForm('2026-12-07T00:00:00.000000+10:00', posts);
    await user.type(within(form).getByLabelText('Start time'), '09:00');
    await user.type(within(form).getByLabelText('End time'), '12:00');
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-06' } });
    await user.click(await within(form).findByRole('button', { name: /Continue without site & category/ }));
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).not.toHaveProperty('site_id');
    expect(posts[0]).not.toHaveProperty('work_category_id');
  });
});

describe('#5 Request change keeps a 31m 40s unpaid break exact', () => {
  const withMeal = completedShift({ unpaid_break_seconds: 1900, break_totals: { unpaid_break_seconds: 1900, unpaid_meal_seconds: 1900 }, worked_seconds: 3680 });
  const effective = { clocked_in_at: '2026-12-05T04:12:00.000000Z', clocked_out_at: '2026-12-05T05:45:00.000000Z', unpaid_break_seconds: 1900 };

  async function openRequest(posts: Array<Record<string, unknown> | null>) {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [withMeal] })),
      'GET /employee/clock/entry_changes': () => Response.json({ shifts: [entryShift({ effective })], withdrawn_entries: [] }),
      'POST /employee/clock/entry_changes/change_requests': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'stop', error: 'Stopped in test.' }, { status: 422 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    expect(within(list).getByTestId('shift-break-totals').textContent).toBe('Unpaid lunch 31m');
    const row = await screen.findByTestId('entry-changes-801');
    await user.click(within(row).getByRole('button', { name: 'Request change' }));
    return { user, form: within(row).getByRole('form', { name: 'Request a change' }) };
  }

  it('starts at 31 like the history, and a time-only change sends no break so the 1900 seconds stay', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const { user, form } = await openRequest(posts);
    const breakField = within(form).getByLabelText('Unpaid break (minutes)') as HTMLInputElement;
    expect(breakField.value).toBe('31');
    const start = within(form).getByLabelText('Start time');
    await user.clear(start);
    await user.type(start, '14:05');
    await user.type(within(form).getByLabelText('Reason'), 'Started at 2:05');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ clocked_in_at: '2026-12-05T14:05:00+10:00', unpaid_break_minutes: null });
  });

  it('sends the minutes the worker typed when they change the break', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const { user, form } = await openRequest(posts);
    const breakField = within(form).getByLabelText('Unpaid break (minutes)');
    await user.clear(breakField);
    await user.type(breakField, '30');
    await user.type(within(form).getByLabelText('Reason'), 'Lunch was 30 minutes');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ unpaid_break_minutes: 30 });
  });
});

// Gemini review of PR #1452 (P1 row #10, P1 row #4, P2 row #1).
describe('review follow-ups', () => {
  const site = { id: '102', name: 'Harbor Finch Kitchen', code: 'HFK', timezone: 'Pacific/Guam', is_primary: true };
  const prep = { id: '201', name: 'Prep line', code: 'PREP' };
  const dish = { id: '202', name: 'Dish station', code: 'DISH' };
  const activeShift = completedShift({
    id: '995', status: 'working', clocked_in_at: '2026-12-07T09:00:00+10:00', clocked_out_at: null,
    clock_in_work_date: '2026-12-07', clock_out_work_date: null, worked_seconds: null,
    punches: [{ id: '9995', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-07T09:00:00+10:00', work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' }],
  });
  const loggedShift = completedShift({
    id: '990', entry_source: 'manual_recovery', clocked_in_at: '2026-12-07T06:00:00+10:00', clocked_out_at: '2026-12-07T08:00:00+10:00',
    clock_in_work_date: '2026-12-07', clock_out_work_date: '2026-12-07', worked_seconds: 7200,
    recoveries: [{
      id: '1990', recovery_kind: 'outage_shift', recovery_source: 'missed_punch', entry_kind: 'completed_work', reason: 'Prep for lunch',
      occurred_at: '2026-12-07T09:00:00+10:00', work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
      actor_name: 'Ana Cruz', changes_summary: { summary: 'Logged completed work' },
    }],
  });

  function stubClock(): void {
    let clockedIn = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        server_now: '2026-12-07T09:00:00+10:00', local_date: '2026-12-07',
        status: clockedIn ? 'working' : 'clocked_out', active_shift: clockedIn ? activeShift : null,
        work_choices: { assignment_version: 5, allowed_sites: [site], allowed_work_categories: [prep] },
      })),
      'POST /employee/clock/recoveries': ({ body }) => Response.json({
        action: 'manual_recovery', action_key: body?.action_key, saved: true, status: 'completed', timezone: 'Pacific/Guam',
        recovery: (loggedShift.recoveries as unknown[])[0], shift: loggedShift,
      }, { status: 201 }),
      'POST /employee/clock/in': ({ body }) => {
        clockedIn = true;
        return Response.json({
          action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam',
          punch: (activeShift.punches as unknown[])[0], shift: activeShift,
        }, { status: 201 });
      },
    }));
  }

  const logCard = async (): Promise<HTMLElement> => (await screen.findByRole('heading', { name: 'Log completed work' })).closest('section')!;

  async function logWork(user: ReturnType<typeof userEvent.setup>): Promise<void> {
    await user.click(within(await logCard()).getByRole('button', { name: 'Log completed work' }));
    const form = within(await logCard()).getByTestId('completed-work-form');
    await user.type(within(form).getByLabelText('Start time'), '06:00');
    await user.type(within(form).getByLabelText('End time'), '08:00');
    await user.click(within(form).getByRole('button', { name: 'Send for approval' }));
    await within(await logCard()).findByTestId('completed-work-saved');
  }

  it('a Clock in after logging work never shows its confirmation in the Log completed work card', async () => {
    stubClock();
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await logWork(user);
    await user.click(screen.getByRole('button', { name: 'Clock in' }));
    expect(await screen.findByText(/Clocked in — saved at/)).toBeTruthy();
    const card = await logCard();
    expect(within(card).queryByTestId('completed-work-saved')).toBeNull();
    expect(card.contains(document.activeElement)).toBe(false);
  });

  it('opening and cancelling the form clears the last confirmation', async () => {
    stubClock();
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await logWork(user);
    await user.click(within(await logCard()).getByRole('button', { name: 'Log completed work' }));
    await user.click(within(await logCard()).getByRole('button', { name: 'Cancel' }));
    expect(within(await logCard()).queryByTestId('completed-work-saved')).toBeNull();
  });

  it('restores only the half a date dropped, and a worker\'s own pick replaces the set-aside choice', async () => {
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        server_now: '2026-12-07T09:00:00+10:00', local_date: '2026-12-07',
        work_choices: {
          assignment_version: 6, allowed_sites: [site], allowed_work_categories: [prep, dish],
          history: [
            { assignment_version: 6, effective_from: '2026-12-07T00:00:00.000000+10:00', effective_to: null, allowed_sites: [site], allowed_work_categories: [prep, dish] },
            { assignment_version: 5, effective_from: '2026-12-01T00:00:00.000000+10:00', effective_to: '2026-12-07T00:00:00.000000+10:00', allowed_sites: [site], allowed_work_categories: [dish] },
          ],
        },
      })),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(within(await logCard()).getByRole('button', { name: 'Log completed work' }));
    const form = within(await logCard()).getByTestId('completed-work-form');
    const siteSelect = (): HTMLSelectElement => within(form).getByLabelText('Completed work site') as HTMLSelectElement;
    const categorySelect = (): HTMLSelectElement => within(form).getByLabelText('Completed work category') as HTMLSelectElement;
    await user.selectOptions(siteSelect(), '102');
    await user.selectOptions(categorySelect(), '201');
    await user.type(within(form).getByLabelText('Start time'), '06:00');
    await user.type(within(form).getByLabelText('End time'), '08:00');

    // Dec 6 offers the site but not Prep line: only the category is set aside.
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-06' } });
    expect(await within(form).findByTestId('recovery-choices-refresh-warning')).toBeTruthy();
    expect(siteSelect().value).toBe('102');
    expect(categorySelect().value).toBe('');

    // Back to Dec 7: Prep line comes back beside the site that stayed.
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-07' } });
    await waitFor(() => expect(categorySelect().value).toBe('201'));
    expect(siteSelect().value).toBe('102');
    expect(within(form).queryByTestId('recovery-choices-refresh-warning')).toBeNull();

    // Dropped again, then the worker picks "no category" themselves: going back keeps their pick.
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-06' } });
    await waitFor(() => expect(categorySelect().value).toBe(''));
    await user.selectOptions(categorySelect(), '');
    fireEvent.change(within(form).getByLabelText('Date (Guam time)'), { target: { value: '2026-12-07' } });
    await waitFor(() => expect(within(form).getByLabelText('Date (Guam time)')).toHaveProperty('value', '2026-12-07'));
    expect(categorySelect().value).toBe('');
    expect(siteSelect().value).toBe('102');
  });

  it('the Overnight chip follows the corrected work dates', async () => {
    const overnightCorrectedSameDay = completedShift({
      id: '811', crosses_midnight: true, clocked_in_at: '2026-12-05T22:00:00+10:00', clocked_out_at: '2026-12-06T01:00:00+10:00',
      clock_out_work_date: '2026-12-06',
      correction: {
        revision_number: 1, clocked_in_at: '2026-12-05T19:00:00+10:00', clocked_out_at: '2026-12-05T22:00:00+10:00',
        clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', worked_seconds: 10_800, paid_break_seconds: 0, unpaid_break_seconds: 0,
      },
    });
    const sameDayCorrectedOvernight = completedShift({
      id: '812', clock_in_work_date: '2026-12-04', clock_out_work_date: '2026-12-04',
      clocked_in_at: '2026-12-04T14:00:00+10:00', clocked_out_at: '2026-12-04T18:00:00+10:00',
      correction: {
        revision_number: 1, clocked_in_at: '2026-12-04T22:00:00+10:00', clocked_out_at: '2026-12-05T02:00:00+10:00',
        clock_in_work_date: '2026-12-04', clock_out_work_date: '2026-12-05', worked_seconds: 14_400, paid_break_seconds: 0, unpaid_break_seconds: 0,
      },
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ recent_shifts: [overnightCorrectedSameDay, sameDayCorrectedOvernight] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    const rows = within(list).getAllByRole('listitem').filter((row) => row.parentElement === list);
    expect(within(rows[0]).queryByText('Overnight')).toBeNull();
    expect(within(rows[1]).getByText('Overnight')).toBeTruthy();
  });
});
