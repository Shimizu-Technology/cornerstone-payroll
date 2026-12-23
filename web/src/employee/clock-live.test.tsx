// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { CLOCK_BACKGROUND_REFRESH_MS } from './clock';

type Handler = (init?: RequestInit) => Response | Promise<Response>;

function respond(routes: Record<string, Handler>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const method = (init?.method ?? 'GET').toUpperCase();
    const handler = routes[`${method} ${path}`] ?? routes[path];
    return handler ? handler(init) : new Response(null, { status: 404 });
  });
}

const baseRoutes = {
  '/employee/links': () => Response.json({ links: [{ id: 40, company_name: 'Harbor Flight Demo', status: 'active', demo: true }] }),
  '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
};

function shift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801', status: 'working', timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: null,
    clock_in_work_date: '2026-12-06', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false,
    worked_seconds: null, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
    punches: [{ id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-06T08:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' }],
    breaks: [], exceptions: [], recoveries: [],
    ...overrides,
  };
}

const lunch = {
  id: '61', break_type: 'unpaid_meal', status: 'active', minimum_unpaid_meal_seconds: 1800,
  started_at: '2026-12-06T10:15:00+10:00', start_work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
};

function clockState(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    status: 'working', can_clock: true, meal_relief_question: false, timezone: 'Pacific/Guam',
    server_now: '2026-12-06T10:14:30+10:00', local_date: '2026-12-06',
    active_shift: shift(), recent_shifts: [],
    ...overrides,
  };
}

function setVisibility(state: 'visible' | 'hidden') {
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => state });
  document.dispatchEvent(new Event('visibilitychange'));
}

const flush = async (ms = 0) => { await act(async () => { await vi.advanceTimersByTimeAsync(ms); }); };
const timer = () => screen.getByTestId('clock-worked-timer').textContent ?? '';
const clockReads = (fetchMock: ReturnType<typeof respond>) =>
  fetchMock.mock.calls.filter(([input, init]) => String(input).endsWith('/employee/clock') && (init?.method ?? 'GET') === 'GET').length;

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date', 'performance'] });
  // The device clock is a day off: every duration still follows the server.
  vi.setSystemTime(new Date('2026-12-05T03:00:00Z'));
  setVisibility('visible');
  window.history.pushState({}, '', '/clock');
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterAll(() => {
  vi.unstubAllEnvs();
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  setVisibility('visible');
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

describe('phone clock: live time and background refresh', () => {
  it('turns the worked timer over right at the minute, from server time', async () => {
    vi.stubGlobal('fetch', respond({ ...baseRoutes, 'GET /employee/clock': () => Response.json(clockState()) }));
    render(<EmployeeApp />);
    await flush();
    expect(timer()).toContain('2h 14m worked');
    await flush(29_000);
    expect(timer()).toContain('2h 14m worked');
    // 30 seconds after the read: the minute turns now, not up to 15 seconds later.
    await flush(1_200);
    expect(timer()).toContain('2h 15m worked');
  });

  it('reads the clock again every minute while open, so a kiosk lunch shows without reopening', async () => {
    let serverState = clockState();
    const fetchMock = respond({ ...baseRoutes, 'GET /employee/clock': () => Response.json(serverState) });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await flush();
    expect(timer()).toContain('worked');
    const firstReads = clockReads(fetchMock);

    // The worker started lunch on the kiosk.
    serverState = clockState({
      status: 'on_break', server_now: '2026-12-06T10:15:40+10:00',
      active_shift: shift({ status: 'on_break', active_break: lunch, breaks: [lunch] }),
    });
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(clockReads(fetchMock)).toBe(firstReads + 1);
    expect(timer()).toContain('0m on lunch');
    expect(timer()).toContain('2h 15m worked before this lunch');
    // The lunch counts up on its own.
    await flush(20_000);
    expect(timer()).toContain('1m on lunch');
  });

  it('stops reading while hidden and reads again when the app comes back', async () => {
    let serverState = clockState();
    const fetchMock = respond({ ...baseRoutes, 'GET /employee/clock': () => Response.json(serverState) });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await flush();
    const firstReads = clockReads(fetchMock);

    act(() => { setVisibility('hidden'); });
    await flush(CLOCK_BACKGROUND_REFRESH_MS * 5);
    expect(clockReads(fetchMock)).toBe(firstReads);

    // A manager fixed the clock-in to 9:00 while the phone was in a pocket.
    serverState = clockState({ server_now: '2026-12-06T10:19:30+10:00', active_shift: shift({ clocked_in_at: '2026-12-06T09:00:00+10:00' }) });
    act(() => { setVisibility('visible'); });
    await flush();
    expect(clockReads(fetchMock)).toBe(firstReads + 1);
    expect(timer()).toContain('1h 19m worked');
  });

  it('keeps what is shown when a background read fails', async () => {
    let fail = false;
    const fetchMock = respond({
      ...baseRoutes,
      'GET /employee/clock': () => (fail ? new Response(null, { status: 500 }) : Response.json(clockState())),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await flush();
    fail = true;
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(timer()).toContain('2h 15m worked');
    expect(screen.queryByRole('button', { name: /try again/i })).toBeNull();
  });

  it('keeps worked time counting through a paid break, turning over at whichever minute comes first', async () => {
    const rest = { ...lunch, id: '62', break_type: 'paid_rest', started_at: '2026-12-06T10:10:20+10:00' };
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ status: 'on_break', active_shift: shift({ status: 'on_break', active_break: rest, breaks: [rest] }) })),
    }));
    render(<EmployeeApp />);
    await flush();
    // 10:14:30: 2h 14m 30s worked (the paid break included), 4m 10s on break.
    expect(timer()).toContain('4m on break');
    expect(timer()).toContain('2h 14m worked so far, this paid break included');
    await flush(30_100);
    expect(timer()).toContain('2h 15m worked so far');
    expect(timer()).toContain('4m on break');
    await flush(20_000);
    expect(timer()).toContain('5m on break');
  });
});

describe('phone clock: the background read never gets in the way', () => {
  const lunchOption = { id: '8', company_break_type_id: '8', built_in_key: null, name: 'Lunch', kind: 'unpaid_meal', paid: false, expected_minutes: null, minimum_unpaid_minutes: 30 };
  const onLunchState = () => clockState({
    status: 'on_break', server_now: '2026-12-06T10:15:10+10:00', break_options: [lunchOption],
    active_shift: shift({ status: 'on_break', active_break: lunch, breaks: [lunch] }),
  });
  const startLunch = () => {
    const grid = screen.getByTestId('clock-break-buttons');
    fireEvent.click(within(grid).getByRole('button', { name: /^Lunch/ }));
  };
  const lunchStarted = (actionKey: unknown) => Response.json({
    action: 'break_start', action_key: actionKey, saved: true, status: 'on_break', timezone: 'Pacific/Guam',
    break: lunch, shift: shift({ status: 'on_break', active_break: lunch, breaks: [lunch] }),
  });
  const keyOf = (init?: RequestInit) => (typeof init?.body === 'string' ? (JSON.parse(init.body) as { action_key?: unknown }).action_key : undefined);

  it('waits while a form field has focus, then reads once it is left', async () => {
    const fetchMock = respond({ ...baseRoutes, 'GET /employee/clock': () => Response.json(clockState()) });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await flush();
    const reads = clockReads(fetchMock);
    const field = document.createElement('input');
    document.body.appendChild(field);
    field.focus();
    await flush(CLOCK_BACKGROUND_REFRESH_MS * 3);
    expect(clockReads(fetchMock)).toBe(reads);
    field.blur();
    field.remove();
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(clockReads(fetchMock)).toBe(reads + 1);
  });

  it('waits while a punch is on its way', async () => {
    let release: (() => void) | null = null;
    const fetchMock = respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({ break_options: [lunchOption] })),
      'POST /employee/clock/breaks/start': (init) => new Promise<Response>((resolve) => { release = () => resolve(lunchStarted(keyOf(init))); }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await flush();
    const reads = clockReads(fetchMock);
    startLunch();
    await flush(CLOCK_BACKGROUND_REFRESH_MS * 3);
    expect(clockReads(fetchMock)).toBe(reads);
    release!();
    await flush();
    // The punch's own read, and no background one alongside it.
    expect(clockReads(fetchMock)).toBe(reads + 1);
  });

  it('drops a background answer that a punch overtook', async () => {
    let call = 0;
    let releaseStale: (() => void) | null = null;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => {
        call += 1;
        if (call === 1) return Response.json(clockState({ break_options: [lunchOption] }));
        // The background read: slow, and still says "working" when it lands.
        if (call === 2) return new Promise<Response>((resolve) => { releaseStale = () => resolve(Response.json(clockState({ break_options: [lunchOption] }))); });
        return Response.json(onLunchState());
      },
      'POST /employee/clock/breaks/start': (init) => lunchStarted(keyOf(init)),
    }));
    render(<EmployeeApp />);
    await flush();
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(call).toBe(2);
    startLunch();
    await flush();
    expect(timer()).toContain('on lunch');
    releaseStale!();
    await flush();
    expect(timer()).toContain('on lunch');
  });

  it('keeps the Undo offer when a read lands, and reads again on return only after 5 seconds', async () => {
    const fetchMock = respond({
      ...baseRoutes,
      'GET /employee/clock': () => (clockReads(fetchMock) <= 1 ? Response.json(clockState({ break_options: [lunchOption] })) : Response.json(onLunchState())),
      'POST /employee/clock/breaks/start': (init) => lunchStarted(keyOf(init)),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await flush();
    startLunch();
    await flush();
    expect(screen.getByTestId('clock-undo').textContent).toContain('by mistake');
    const reads = clockReads(fetchMock);
    // The punch's read was just now: coming back within 5 seconds reads nothing.
    await act(async () => { window.dispatchEvent(new Event('focus')); });
    await flush();
    expect(clockReads(fetchMock)).toBe(reads);
    await flush(6_000);
    await act(async () => { window.dispatchEvent(new Event('focus')); });
    await flush();
    expect(clockReads(fetchMock)).toBe(reads + 1);
    expect(screen.getByTestId('clock-undo').textContent).toContain('by mistake');
  });

  it('passes a signed-out answer to the normal sign-out handling', async () => {
    let signedOut = false;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => (signedOut ? new Response(null, { status: 401 }) : Response.json(clockState())),
    }));
    render(<EmployeeApp />);
    await flush();
    expect(timer()).toContain('worked');
    signedOut = true;
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(screen.queryByTestId('clock-worked-timer')).toBeNull();
    expect(document.body.textContent).toMatch(/sign in/i);
  });

  it('announces an hours alert once, not every time the hours move', async () => {
    let worked = 30_600;
    vi.stubGlobal('fetch', respond({
      ...baseRoutes,
      'GET /employee/clock': () => Response.json(clockState({
        hours_alerts: {
          work_date: '2026-12-06', workweek_started_on: '2026-12-06', workweek_ends_on: '2026-12-12', triggered: true,
          daily: { threshold_minutes: 480, worked_seconds: worked, exceeded: true },
          weekly: { threshold_minutes: 2400, worked_seconds: worked, exceeded: false },
        },
      })),
    }));
    render(<EmployeeApp />);
    await flush();
    const alert = screen.getByTestId('hours-alert');
    // Only the alert sentence sits in the live region; the moving hours are outside it.
    expect(alert.getAttribute('role')).toBeNull();
    const announcement = screen.getByTestId('hours-alert-announcement');
    expect(announcement.getAttribute('role')).toBe('status');
    expect(announcement.textContent).toBe("Hours alert: you passed today's hours alert");
    worked += 3_600;
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(screen.getByTestId('hours-alert').textContent).toContain('Today 9.5 h of 8 h');
    expect(screen.getByTestId('hours-alert-announcement').textContent).toBe("Hours alert: you passed today's hours alert");
  });

  it('recounts the cutoff notice only when the shift changes, and keeps it when a recount fails', async () => {
    let cutoffFails = false;
    let onBreak = false;
    let reads = 0;
    // Like the real API: every read fills each shift's policy summary from "now", on the open shift
    // and on every recent one, so these numbers move on each poll without anything changing.
    const policySummary = (base: number) => ({
      elapsed_seconds: base + reads * 60, workday_worked_seconds: base + reads * 60, split_shift_span_seconds: base + reads * 60,
      qualifying_unpaid_meal_taken: false, on_duty_meal_taken: false, meal_required: true,
      workday_meal_waivers: { '2026-12-06': { work_date: '2026-12-06', worked_seconds: base + reads * 60, meal_required: true } },
    });
    const recent = () => shift({
      id: '790', status: 'completed', clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T16:00:00+10:00',
      clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', worked_seconds: 28_800, policy_summary: policySummary(28_800),
    });
    const fetchMock = respond({
      ...baseRoutes,
      'GET /employee/clock': () => {
        reads += 1;
        const active = onBreak
          ? shift({ status: 'on_break', active_break: lunch, breaks: [lunch], policy_summary: policySummary(8_040) })
          : shift({ policy_summary: policySummary(8_040) });
        return Response.json(clockState({
          cutoff_controls_enabled: true, status: onBreak ? 'on_break' : 'working', active_shift: active, recent_shifts: [recent()],
          // With clock rules on, the open category segment's worked time counts up on every read too.
          work_category: {
            current_work_category: { id: '1', name: 'Kitchen' }, switches: [],
            segments: [{
              work_category_id: '1', work_category_name: 'Kitchen', started_at: '2026-12-06T08:00:00+10:00', ended_at: null,
              worked_seconds: 8_040 + reads * 60,
            }],
          },
        }));
      },
      'GET /employee/clock/cutoff_notice': () => (cutoffFails ? new Response(null, { status: 500 }) : Response.json({
        cutoff_notice: null,
        waiting_for_approval: {
          count: 2, cutoff_at: '2026-12-17T17:00:00+10:00', cutoff_passed: false, time_zone: 'Pacific/Guam',
          period: { start_date: '2026-12-01', end_date: '2026-12-15' },
        },
      })),
    });
    vi.stubGlobal('fetch', fetchMock);
    const cutoffReads = () => fetchMock.mock.calls.filter(([input]) => String(input).includes('/employee/clock/cutoff_notice')).length;
    render(<EmployeeApp />);
    await flush();
    expect(screen.getByRole('region', { name: 'Waiting for approval' })).toBeTruthy();
    const first = cutoffReads();
    // The same shifts read again, with only the server time, the policy summaries and the open
    // category segment moved: no recount.
    await flush(CLOCK_BACKGROUND_REFRESH_MS * 3 + 100);
    expect(reads).toBeGreaterThanOrEqual(4);
    expect(cutoffReads()).toBe(first);
    // The shift changed (a kiosk lunch): it recounts, and a failed recount keeps the notice.
    cutoffFails = true;
    onBreak = true;
    await flush(CLOCK_BACKGROUND_REFRESH_MS + 100);
    expect(cutoffReads()).toBe(first + 1);
    expect(screen.getByRole('region', { name: 'Waiting for approval' })).toBeTruthy();
  });
});
