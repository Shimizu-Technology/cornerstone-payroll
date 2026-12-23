// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { CLOCK_BACKGROUND_REFRESH_MS } from './clock';

type Handler = () => Response;

function respond(routes: Record<string, Handler>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const method = (init?.method ?? 'GET').toUpperCase();
    const handler = routes[`${method} ${path}`] ?? routes[path];
    return handler ? handler() : new Response(null, { status: 404 });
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
});
