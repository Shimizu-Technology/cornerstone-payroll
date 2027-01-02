// @vitest-environment jsdom
// A 1099 contractor's Home in the employee app (Dec 23 walkthrough): contractors keep the time
// clock (flight instructors log hours), but Home drops the 40-hour week, says "the company"
// instead of "your employer" or "your manager", and shows the schedule card only when they have
// scheduled shifts. A W-2 employee's Home is unchanged. Fictional people only.
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { contractorWording } from './contractor-wording';

const SCHEDULE_MESSAGE = 'You have no shift scheduled now. If you clock in, your manager reviews the time.';
const LOCATION_NOTICE = 'Your employer checks your location once, when you clock in on your phone, to confirm you are at your work site.';

function scheduleDay(date: string, shifts: unknown[] = []): Record<string, unknown> {
  return { date, shifts, approved_leave: [] };
}

function routes(
  workerType: 'w2' | '1099',
  { scheduledShifts = false, scheduleFails = () => false, scheduleHangs = () => false }: {
    scheduledShifts?: boolean; scheduleFails?: () => boolean; scheduleHangs?: () => boolean;
  } = {},
): ReturnType<typeof vi.fn<typeof fetch>> {
  const upcoming = scheduledShifts
    ? [{ id: '61', work_date: '2026-12-24', starts_at: '2026-12-24T08:00:00+10:00', ends_at: '2026-12-24T12:00:00+10:00', earliest_clock_in_at: '2026-12-24T07:45:00+10:00', duration_seconds: 14400, state: 'upcoming' }]
    : [];
  const table: Record<string, () => Response> = {
    '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Harbor Finch Air Services', status: 'active' }] }),
    '/employee/context': () => Response.json({
      first_name: 'Elliot', status: 'active', worker_type: workerType,
      features: { stubs: false, phone_clock: true, ...(workerType === 'w2' ? { leave_requests: true } : {}) },
    }),
    '/employee/clock': () => Response.json({
      status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-23T15:01:00+10:00', local_date: '2026-12-23',
      active_shift: null, recent_shifts: [],
      clock_rules: { early_clock_in_minutes: null, schedule_required: false },
      schedule_window: {
        state: 'unscheduled', message: SCHEDULE_MESSAGE, flexible_hours: true, schedule_required: false,
        today_shifts: [], next_shift: null, matched_shift: null,
      },
      hours_alerts: {
        work_date: '2026-12-23', workweek_started_on: '2026-12-20', workweek_ends_on: '2026-12-26', triggered: false,
        daily: null,
        weekly: { threshold_minutes: 2400, worked_seconds: 0, exceeded: false },
      },
      location_rules: { enforcement: 'flag', unavailable_action: 'flag', pinned_site_ids: [], notice: LOCATION_NOTICE },
    }),
    '/employee/schedule': () => (scheduleFails() ? new Response(null, { status: 500 }) : Response.json({
      my_schedule: {
        week_start: '2026-12-20', week_end: '2026-12-26', previous_week_start: '2026-12-13', next_week_start: '2026-12-27', today: '2026-12-23',
        days: ['20', '21', '22', '23', '24', '25', '26'].map((d) => scheduleDay(`2026-12-${d}`)),
      },
      upcoming_shifts: upcoming,
      can_select_work: false, assignment_version: null, assigned_at: null, schedule: null, review_group: null,
      allowed_sites: [], allowed_work_categories: [], recorded_choices: [],
      recorded_choices_pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 0 },
    })),
  };
  return vi.fn<typeof fetch>(async (input) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    if (path === '/employee/schedule' && scheduleHangs()) return new Promise<Response>(() => {});
    const handler = table[path];
    return handler ? handler() : new Response(null, { status: 404 });
  });
}

beforeEach(() => {
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
  window.history.pushState({}, '', '/');
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

afterAll(() => {
  vi.unstubAllEnvs();
});

async function clockCard(): Promise<HTMLElement> {
  return (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
}

describe('contractor wording', () => {
  it('says "the company" for employer and manager, in either case', () => {
    expect(contractorWording(SCHEDULE_MESSAGE)).toBe('You have no shift scheduled now. If you clock in, the company reviews the time.');
    expect(contractorWording(LOCATION_NOTICE)).toMatch(/^The company checks your location once/);
  });
});

describe('a contractor on Home', () => {
  it('keeps the time clock without the 40-hour week, says "the company", and hides schedule and Time off with no scheduled shifts', async () => {
    const fetchMock = routes('1099');
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    const card = await clockCard();
    expect(await within(card).findByText(/If you clock in, the company reviews the time\./)).toBeTruthy();
    expect(within(card).getByTestId('clock-location-notice').textContent).toMatch(/^The company checks your location once/);
    expect(within(card).queryByTestId('hours-alert')).toBeNull();
    expect(card.textContent).not.toMatch(/40 h|your employer|your manager/i);
    expect(within(card).getByRole('button', { name: /Clock in/ })).toBeTruthy();

    await waitFor(() => expect(fetchMock.mock.calls.some(([input]) => String(input).includes('/employee/schedule'))).toBe(true));
    expect(screen.queryByRole('heading', { name: 'My schedule' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Open schedule' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Time off' })).toBeNull();
  });

  it('shows Open schedule when the contractor has a scheduled shift, still without Time off', async () => {
    vi.stubGlobal('fetch', routes('1099', { scheduledShifts: true }));
    render(<EmployeeApp />);
    expect(await screen.findByRole('link', { name: 'Open schedule' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Time off' })).toBeNull();
  });
});

describe('the contractor schedule card', () => {
  const scheduleCalls = (fetchMock: ReturnType<typeof routes>) =>
    fetchMock.mock.calls.filter(([input]) => String(input).includes('/employee/schedule')).length;

  it('says the schedule could not load, with Try again, instead of hiding it', async () => {
    let fail = true;
    vi.stubGlobal('fetch', routes('1099', { scheduledShifts: true, scheduleFails: () => fail }));
    render(<EmployeeApp />);
    expect(await screen.findByText("We couldn't load your schedule. Try again in a minute.")).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open schedule' })).toBeTruthy();
    fail = false;
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.queryByText("We couldn't load your schedule. Try again in a minute.")).toBeNull());
    expect(screen.getByRole('link', { name: 'Open schedule' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Time off' })).toBeNull();
  });

  it('reloads the schedule on every Home entry and keeps the card on screen while it does', async () => {
    let hang = false;
    const fetchMock = routes('1099', { scheduledShifts: true, scheduleHangs: () => hang });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    fireEvent.click(await screen.findByRole('link', { name: 'Open schedule' }));
    await screen.findByRole('heading', { level: 1, name: 'My schedule' });
    await screen.findByText(/Your week|My upcoming shifts/);
    const before = scheduleCalls(fetchMock);
    hang = true;
    fireEvent.click(screen.getAllByRole('link', { name: 'Home' })[0]);
    // The last copy shows at once, with no blank moment; the fresh read runs behind it.
    await screen.findByRole('heading', { name: 'Time clock' });
    expect(screen.getByRole('link', { name: 'Open schedule' })).toBeTruthy();
    await waitFor(() => expect(scheduleCalls(fetchMock)).toBeGreaterThan(before));
  });
});

describe('a W-2 employee on Home', () => {
  it('is unchanged: the weekly hours, "your manager", the employer notice, Open schedule and Time off', async () => {
    const fetchMock = routes('w2');
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    const card = await clockCard();
    expect((await within(card).findByTestId('hours-alert')).textContent).toContain('This week 0 h of 40 h');
    expect(within(card).getByText(/If you clock in, your manager reviews the time\./)).toBeTruthy();
    expect(within(card).getByTestId('clock-location-notice').textContent).toMatch(/^Your employer checks/);
    expect(await screen.findByRole('link', { name: 'Open schedule' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Time off' })).toBeTruthy();
    // Right under the clock: the schedule isn't in the bottom bar (round 2, point 9).
    const schedule = screen.getByRole('region', { name: 'My schedule' });
    const cards = Array.from(document.querySelectorAll('.emp-card'));
    expect(cards.indexOf(schedule)).toBe(cards.indexOf(card) + 1);
    // The schedule card makes no read of its own for an employee.
    expect(fetchMock.mock.calls.some(([input]) => String(input).includes('/employee/schedule'))).toBe(false);
  });
});
