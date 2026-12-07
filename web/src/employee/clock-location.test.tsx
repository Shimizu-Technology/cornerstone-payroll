// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';

// p3.03 (#876): the phone reads its location once, at the clock-in tap, and
// only while the employer's site location rules are on. A refused clock-in
// leads straight to recording the worked time for review.

interface RouteContext {
  body: Record<string, unknown> | null;
}

function respond(routes: Record<string, (ctx: RouteContext) => Response>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const method = (init?.method ?? 'GET').toUpperCase();
    const body = typeof init?.body === 'string' ? JSON.parse(init.body) as Record<string, unknown> : null;
    const handler = routes[`${method} ${path}`] ?? routes[path];
    return handler ? handler({ body }) : new Response(null, { status: 404 });
  });
}

const RULES = {
  enforcement: 'require',
  unavailable_action: 'block',
  pinned_site_ids: ['31'],
  notice: 'Your employer checks your location once, when you clock in on your phone.',
};

const shift = {
  id: '801',
  status: 'working',
  timezone: 'Pacific/Guam',
  clocked_in_at: '2026-12-05T08:00:00+10:00',
  clocked_out_at: null,
  clock_in_work_date: '2026-12-05',
  clock_out_work_date: null,
  workweek_started_on: '2026-11-29',
  worked_seconds: null,
  punches: [{
    id: '901',
    punch_type: 'clock_in',
    capture_channel: 'phone',
    occurred_at: '2026-12-05T08:00:00+10:00',
    work_date: '2026-12-05',
    workweek_started_on: '2026-11-29',
    timezone: 'Pacific/Guam',
    location_check: { result: 'inside', decision: 'allowed', site_name: 'Harbor Yard', distance_meters: 12, radius_meters: 150 },
  }],
};

function clockRoutes(locationRules: unknown, clockIn: (ctx: RouteContext) => Response): Record<string, (ctx: RouteContext) => Response> {
  return {
    '/employee/links': () => Response.json({ links: [{ id: 11, company_name: 'Harbor Test Co', status: 'active', demo: true }] }),
    '/employee/context': () => Response.json({ first_name: 'Ana', status: 'active', demo: true, features: { stubs: false, phone_clock: true } }),
    'GET /employee/clock': () => Response.json({
      status: 'clocked_out',
      can_clock: true,
      timezone: 'Pacific/Guam',
      server_now: '2026-12-05T08:00:00+10:00',
      local_date: '2026-12-05',
      active_shift: null,
      recent_shifts: [],
      location_rules: locationRules,
    }),
    'POST /employee/clock/in': clockIn,
  };
}

function stubGeolocation(answer: 'inside' | 'denied'): ReturnType<typeof vi.fn> {
  const getCurrentPosition = vi.fn((success: PositionCallback, failure?: PositionErrorCallback | null) => {
    if (answer === 'inside') {
      success({ coords: { latitude: 13.4746, longitude: 144.7506, accuracy: 11.6 } } as GeolocationPosition);
    } else {
      failure?.({ code: 1, PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3, message: 'denied' } as GeolocationPositionError);
    }
  });
  Object.defineProperty(navigator, 'geolocation', { value: { getCurrentPosition }, configurable: true });
  return getCurrentPosition;
}

beforeEach(() => {
  window.history.pushState({}, '', '/');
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
  Reflect.deleteProperty(navigator, 'geolocation');
});

describe('phone clock site location rules', () => {
  it('never reads the location while the rules are off', async () => {
    const getCurrentPosition = stubGeolocation('inside');
    const sent: Record<string, unknown>[] = [];
    vi.stubGlobal('fetch', respond(clockRoutes(null, ({ body }) => {
      sent.push(body ?? {});
      return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
    })));

    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect(await within(card).findByTestId('clock-status-chip')).toBeTruthy();
    expect(within(card).queryByTestId('clock-location-notice')).toBeNull();

    await userEvent.click(within(card).getByRole('button', { name: 'Clock in' }));
    expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();
    expect(getCurrentPosition).not.toHaveBeenCalled();
    expect(sent[0]).not.toHaveProperty('location');
  });

  it('reads the location once at the tap and sends it with the clock-in', async () => {
    const getCurrentPosition = stubGeolocation('inside');
    const sent: Record<string, unknown>[] = [];
    vi.stubGlobal('fetch', respond(clockRoutes(RULES, ({ body }) => {
      sent.push(body ?? {});
      return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
    })));

    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    expect((await within(card).findByTestId('clock-location-notice')).textContent).toContain('once, when you clock in');
    expect(getCurrentPosition).not.toHaveBeenCalled();

    await userEvent.click(within(card).getByRole('button', { name: 'Clock in' }));
    expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();
    expect(getCurrentPosition).toHaveBeenCalledTimes(1);
    expect(getCurrentPosition.mock.calls[0][2]).toMatchObject({ enableHighAccuracy: true, maximumAge: 0 });
    expect(sent[0].location).toEqual({ status: 'captured', latitude: 13.4746, longitude: 144.7506, accuracy_meters: 12 });
  });

  it('explains a refused location and opens the recovery form for the worked time', async () => {
    stubGeolocation('denied');
    const sent: Record<string, unknown>[] = [];
    vi.stubGlobal('fetch', respond(clockRoutes(RULES, ({ body }) => {
      sent.push(body ?? {});
      return Response.json({ code: 'location_refused', error: 'Location needed' }, { status: 409 });
    })));
    window.history.pushState({}, '', '/clock');

    render(<EmployeeApp />);
    const status = (await screen.findByRole('heading', { name: 'Current status' })).closest('section')!;
    await userEvent.click(await within(status).findByRole('button', { name: 'Clock in' }));

    expect(await within(status).findByText(/Your employer needs your location to clock in/)).toBeTruthy();
    expect(sent[0].location).toEqual({ status: 'refused' });

    await userEvent.click(within(status).getByRole('button', { name: 'Record the time I worked' }));
    const source = await screen.findByRole('combobox', { name: 'Source' });
    expect((source as HTMLSelectElement).value).toBe('location_blocked');
    expect(screen.getByRole('button', { name: 'Save recovered time' })).toBeTruthy();
  });

  it('links from the home card to the clock screen with recovery ready', async () => {
    stubGeolocation('denied');
    vi.stubGlobal('fetch', respond(clockRoutes(RULES, () => Response.json({ code: 'location_outside_site', error: 'Off site' }, { status: 409 }))));

    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    await userEvent.click(await within(card).findByRole('button', { name: 'Clock in' }));
    expect(await within(card).findByText(/You're not at your work site/)).toBeTruthy();

    await userEvent.click(within(card).getByRole('link', { name: 'Record the time I worked' }));
    const source = await screen.findByRole('combobox', { name: 'Source' });
    expect((source as HTMLSelectElement).value).toBe('location_blocked');
  });
});
