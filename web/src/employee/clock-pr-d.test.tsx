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
    const category = screen.getByRole('combobox', { name: 'Work category' }) as HTMLSelectElement;
    expect(category.value).toBe('');
    expect(screen.getByTestId('clock-partial-choice').textContent).toContain('Pick a work category too');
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
    const button = await screen.findByRole('button', { name: 'Add a skipped-meal or long-day note' });
    expect(screen.queryByText(/Document waiver|split-shift exception|attestation/i)).toBeNull();
    await user.click(button);
    const form = screen.getByRole('form', { name: 'Skipped meal or long-day note' });
    expect(within(form).getByRole('checkbox', { name: 'I agree to skip my 30-minute meal break for this workday' })).toBeTruthy();
    expect(within(form).getByText('Your manager also has to agree before this counts.')).toBeTruthy();
    expect(within(form).getByLabelText('What happened')).toBeTruthy();
    expect(within(form).getByRole('button', { name: 'Save note' })).toBeTruthy();
    expect(form.textContent).not.toMatch(/attestation|Exception type|Supporting documentation/i);
  });
});
