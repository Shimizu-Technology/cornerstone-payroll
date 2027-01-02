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
    timezone: 'Pacific/Guam',
    server_now: '2026-12-06T10:14:00+10:00',
    local_date: '2026-12-06',
    active_shift: shift(),
    recent_shifts: [],
    ...overrides,
  };
}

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

const sites = [
  { id: '101', name: 'Harbor Kitchen', code: 'HK', timezone: 'Pacific/Guam', is_primary: false },
  { id: '102', name: 'Main Line', code: 'ML', timezone: 'Pacific/Guam', is_primary: true },
];
const manyCategories = Array.from({ length: 7 }, (_, i) => ({ id: String(300 + i), name: `Station ${i + 1}`, code: `S${i}` }));

const workChoice = {
  id: '1', shift_id: '790', punch_id: '1', worker_assignment_id: '1', assignment_version: 3,
  site_id: '102', site_name: 'Main Line', site_status: 'active',
  work_category_id: '201', work_category_name: 'Prep line', work_category_status: 'active',
  recorded_at: '2026-12-05T08:00:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam',
};

describe('phone clock fixes (PR-D)', () => {
  it('asks once before a normal-length clock-out; Keep working sends nothing (#8)', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      // 08:00 to 12:30: a normal 4h 30m shift.
      'GET /employee/clock': () => Response.json(clockState({ server_now: '2026-12-06T12:30:00+10:00' })),
      'POST /employee/clock/out': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'not_clocked_in', error: 'x' }, { status: 409 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Clock out' }));
    const check = screen.getByRole('alertdialog');
    expect(check.getAttribute('data-check-kind')).toBe('normal');
    expect(check.textContent).toContain('Clock out now?');
    expect(check.textContent).toContain("You've worked 4h 30m on this shift.");
    expect(check.className).not.toContain('amber');
    expect(within(check).getByRole('button', { name: 'I stopped earlier' })).toBeTruthy();
    expect(posts).toHaveLength(0);
    await user.click(within(check).getByRole('button', { name: 'Keep working' }));
    expect(screen.queryByRole('alertdialog')).toBeNull();
    expect(posts).toHaveLength(0);

    await user.click(screen.getByRole('button', { name: 'Clock out' }));
    await user.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Clock out now' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ shift_id: '801' });
  });

  it('starts a first-time worker with over six categories on their primary site (#14)', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'clocked_out', active_shift: null, recent_shifts: [],
        work_choices: { assignment_version: 3, allowed_sites: sites, allowed_work_categories: manyCategories },
      })),
      'POST /employee/clock/in': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'already_clocked_in', error: 'x' }, { status: 409 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const site = await screen.findByRole('combobox', { name: 'Site' }) as HTMLSelectElement;
    expect(screen.queryByTestId('clock-work-chips')).toBeNull();
    await waitFor(() => expect(site.value).toBe('102'));
    const category = screen.getByRole('combobox', { name: 'Job' }) as HTMLSelectElement;
    expect(category.value).toBe('');
    expect(screen.getByTestId('clock-partial-choice').textContent).toContain('Pick a job too');
    expect((screen.getByRole('button', { name: 'Clock in' }) as HTMLButtonElement).disabled).toBe(true);

    // The worker can still change the site freely.
    await user.selectOptions(site, '101');
    expect(site.value).toBe('101');
    await user.selectOptions(category, '303');
    await user.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ site_id: '101', work_category_id: '303', assignment_version: 3 });
  });

  it('starts on the only site when there is just one, and keeps a worker who clocked in with no job blank (#14)', async () => {
    const untagged = shift({ id: '790', status: 'completed', clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T12:00:00+10:00', clock_in_work_date: '2026-12-05', worked_seconds: 14400 });
    let recent: Array<Record<string, unknown>> = [];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'clocked_out', active_shift: null, recent_shifts: recent,
        work_choices: { assignment_version: 3, allowed_sites: [sites[0]], allowed_work_categories: manyCategories },
      })),
    }));
    const { unmount } = render(<EmployeeApp />);
    const site = await screen.findByRole('combobox', { name: 'Site' }) as HTMLSelectElement;
    await waitFor(() => expect(site.value).toBe('101'));
    unmount();

    recent = [untagged];
    render(<EmployeeApp />);
    const blank = await screen.findByRole('combobox', { name: 'Site' }) as HTMLSelectElement;
    expect(blank.value).toBe('');
    expect((screen.getByRole('button', { name: 'Clock in' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('says what Clock in will record as the site and job change, and agrees with the button', async () => {
    const posts: Array<Record<string, unknown> | null> = [];
    const jobs = [{ id: '201', name: 'Prep line', code: 'P' }, { id: '202', name: 'Grill', code: 'G' }];
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        status: 'clocked_out', active_shift: null,
        recent_shifts: [shift({ id: '790', status: 'completed', clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T12:00:00+10:00', clock_in_work_date: '2026-12-05', worked_seconds: 14400, work_choice: workChoice })],
        work_choices: { assignment_version: 3, allowed_sites: sites, allowed_work_categories: jobs },
      })),
      'POST /employee/clock/in': ({ body }) => {
        posts.push(body);
        return Response.json({ code: 'already_clocked_in', error: 'x' }, { status: 409 });
      },
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const line = await screen.findByTestId('clock-in-as');
    const button = screen.getByRole('button', { name: 'Clock in' }) as HTMLButtonElement;
    expect(line.textContent).toBe('Prep line at Main Line');
    expect(button.disabled).toBe(false);

    await user.selectOptions(screen.getByRole('combobox', { name: 'Site' }), '');
    expect(line.textContent).toBe('Pick both where and which job below.');
    expect(button.disabled).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Prep line' }));
    expect(line.textContent).toBe('No site or job picked. You can still clock in.');
    expect(button.disabled).toBe(false);
    await user.click(button);
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]?.site_id ?? null).toBeNull();
    expect(posts[0]?.work_category_id ?? null).toBeNull();
  });

  it('shows every work category a shift switched through in Recent shifts (#7)', async () => {
    const switched = shift({
      id: '790', status: 'completed', clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T16:00:00+10:00',
      clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', worked_seconds: 28800,
      work_choice: workChoice,
      work_category_switches: [
        { id: '9', sequence_number: 1, from_work_category_name: 'Prep line', to_work_category_id: '202', to_work_category_name: 'Dish station', switched_at: '2026-12-05T11:30:00+10:00', capture_channel: 'phone' },
      ],
    });
    const plain = shift({
      id: '789', status: 'completed', clocked_in_at: '2026-12-04T08:00:00+10:00', clocked_out_at: '2026-12-04T12:00:00+10:00',
      clock_in_work_date: '2026-12-04', clock_out_work_date: '2026-12-04', worked_seconds: 14400,
      work_choice: { ...workChoice, shift_id: '789' }, work_category_switches: [],
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, recent_shifts: [switched, plain] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Recent shifts' });
    const rows = within(list).getAllByRole('listitem').filter((row) => row.parentElement === list);
    const line = within(rows[0]).getByTestId('shift-work-line');
    expect(line.textContent).toContain('Main Line · Prep line → Dish station');
    expect(line.textContent).toContain('Changed work at 11:30 AM');
    const plainLine = within(rows[1]).getByTestId('shift-work-line');
    expect(plainLine.textContent).toBe('Main Line · Prep line');
  });

  it('labels the skipped-meal and long-day note in plain words (#15)', async () => {
    const done = shift({ id: '790', status: 'completed', clocked_out_at: '2026-12-06T10:00:00+10:00', clock_out_work_date: '2026-12-06', worked_seconds: 7200 });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, recent_shifts: [done] })),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const button = await screen.findByRole('button', { name: 'Add a skipped-lunch or long-day note' });
    expect(screen.queryByText(/Document waiver|split-shift exception|attestation/i)).toBeNull();
    await user.click(button);
    const form = screen.getByRole('form', { name: 'Skipped lunch or long-day note' });
    expect(within(form).getByRole('checkbox', { name: 'I agree to skip my 30-minute lunch for this workday' })).toBeTruthy();
    expect(within(form).getByText('Your manager also has to agree before this counts.')).toBeTruthy();
    expect(within(form).getByLabelText('What happened')).toBeTruthy();
    expect(within(form).getByRole('button', { name: 'Save note' })).toBeTruthy();
    expect(form.textContent).not.toMatch(/attestation|Exception type|Supporting documentation/i);
  });

  // Row 69: the legal words stay on the manager's side.
  const LEGAL_WORDS = /mutual|waiver|split-shift|split shift|documented|extraordinary|employer a|attest|ineligible|evidence/i;
  const savedNote = (id: string, overrides: Record<string, unknown>) => ({
    id, exception_type: 'meal_waiver', authority_kind: 'worker_report', capture_channel: 'phone', related_shift_id: null,
    recorded_at: '2026-12-06T10:05:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
    worker_consented: true, employer_consented: false, extraordinary_emergency: false,
    reason: 'Short day', evidence_summary: 'Agreed with Rosa', actor_name: 'Ana Cruz',
    authorization_status: 'pending_employer_attestation', effective_eligible: false, ...overrides,
  });

  it('shows saved notes and their status in plain words (row 69)', async () => {
    const done = shift({
      id: '791', status: 'completed', clocked_out_at: '2026-12-06T10:00:00+10:00', clock_out_work_date: '2026-12-06', worked_seconds: 7200,
      exceptions: [
        savedNote('1', {}),
        savedNote('2', { exception_type: 'split_shift_emergency', authorization_status: 'pending_employer_approval' }),
        savedNote('3', { authority_kind: 'employer_attestation', authorization_status: 'effective', effective_eligible: true, actor_name: 'Rosa Admin' }),
        savedNote('4', { authorization_status: 'ineligible' }),
      ],
    });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, recent_shifts: [done] })),
    }));
    render(<EmployeeApp />);
    const list = await screen.findByRole('list', { name: 'Shift notes' });
    const rows = within(list).getAllByRole('listitem').map((row) => row.textContent ?? '');
    expect(rows[0]).toContain('Waiting for manager');
    expect(rows[0]).toContain('What happened: Short day · Reference: Agreed with Rosa');
    expect(rows[0]).toContain('Reported by Ana Cruz');
    expect(rows[1]).toContain('Emergency long day (over 14 hours)');
    expect(rows[1]).toContain('Waiting for manager');
    expect(rows[2]).toContain('Confirmed by Rosa Admin');
    expect(rows[3]).toContain('Over 6-hour limit');
    expect(document.body.textContent).not.toMatch(LEGAL_WORDS);
    expect(document.body.textContent).not.toMatch(/Documented exceptions|Pending employer/i);
  });

  // The statuses the API sends: 409 for a shift that can't take the note, 422 for a missing check box.
  it.each([
    ['meal_waiver_ineligible_duration', 409, 'You can only note a skipped lunch on a workday of 6 hours or less.'],
    ['work_date_required', 409, 'Choose which workday (Guam time) this skipped lunch is for.'],
    ['split_shift_required', 409, 'A long-day note needs another shift within 24 hours.'],
    ['split_shift_not_completed', 409, 'Finish both shifts before saving a long-day note.'],
    ['ambiguous_split_shift_pair', 409, 'More than one shift fits this 24-hour span. Pick which shift it goes with.'],
    ['mutual_consent_required', 422, 'Check the box to confirm you agreed to skip your lunch.'],
    ['extraordinary_emergency_required', 422, 'Check the box to confirm an emergency required working past 14 hours.'],
  ])('explains the %s refusal (%i) in plain words (row 69)', async (code, status, message) => {
    const done = shift({ id: '792', status: 'completed', clocked_out_at: '2026-12-06T10:00:00+10:00', clock_out_work_date: '2026-12-06', worked_seconds: 7200 });
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'clocked_out', active_shift: null, recent_shifts: [done] })),
      'POST /employee/clock/exceptions': () => Response.json({ code, error: 'A mutual meal waiver needs employer attestation.' }, { status }),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Add a skipped-lunch or long-day note' }));
    const form = screen.getByRole('form', { name: 'Skipped lunch or long-day note' });
    await user.type(within(form).getByLabelText('What happened'), 'Short day');
    await user.type(within(form).getByLabelText('Who agreed, or a reference'), 'Rosa');
    await user.click(within(form).getByRole('button', { name: 'Save note' }));
    expect(await within(form).findByText(message)).toBeTruthy();
    expect(document.body.textContent).not.toMatch(LEGAL_WORDS);
  });
});
