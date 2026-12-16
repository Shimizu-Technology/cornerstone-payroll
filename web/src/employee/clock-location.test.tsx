// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, within } from '@testing-library/react';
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

function stubGeolocation(answer: 'inside' | 'denied' | 'invalid_numbers' | 'sequence'): ReturnType<typeof vi.fn> {
  let reading = 0;
  const getCurrentPosition = vi.fn((success: PositionCallback, failure?: PositionErrorCallback | null) => {
    if (answer === 'inside') {
      success({ coords: { latitude: 13.4746, longitude: 144.7506, accuracy: 11.6 } } as GeolocationPosition);
    } else if (answer === 'sequence') {
      // Each read lands somewhere else, so a replayed reading is easy to tell from a fresh one.
      reading += 1;
      success({ coords: { latitude: 13.4746 + reading / 10_000, longitude: 144.7506, accuracy: 11.6 } } as GeolocationPosition);
    } else if (answer === 'invalid_numbers') {
      success({ coords: { latitude: Number.NaN, longitude: 144.7506, accuracy: Number.POSITIVE_INFINITY } } as GeolocationPosition);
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
  vi.restoreAllMocks();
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

  it('reports a reading with missing numbers as unavailable instead of sending nulls', async () => {
    stubGeolocation('invalid_numbers');
    const sent: Record<string, unknown>[] = [];
    vi.stubGlobal('fetch', respond(clockRoutes(RULES, ({ body }) => {
      sent.push(body ?? {});
      return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
    })));

    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    await userEvent.click(await within(card).findByRole('button', { name: 'Clock in' }));
    expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();
    expect(sent[0].location).toEqual({ status: 'unavailable', reason: 'position_unavailable' });
  });

  it('ignores a second tap while the location is still being read', async () => {
    let succeed: PositionCallback | null = null;
    const getCurrentPosition = vi.fn((success: PositionCallback) => { succeed = success; });
    Object.defineProperty(navigator, 'geolocation', { value: { getCurrentPosition }, configurable: true });
    const sent: Record<string, unknown>[] = [];
    vi.stubGlobal('fetch', respond(clockRoutes(RULES, ({ body }) => {
      sent.push(body ?? {});
      return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
    })));

    render(<EmployeeApp />);
    const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
    const button = await within(card).findByRole('button', { name: 'Clock in' });
    // Same tick: React hasn't re-rendered the button as busy between the two clicks.
    fireEvent.click(button);
    fireEvent.click(button);
    expect(getCurrentPosition).toHaveBeenCalledTimes(1);

    await act(async () => { succeed?.({ coords: { latitude: 13.4746, longitude: 144.7506, accuracy: 11.6 } } as GeolocationPosition); });
    expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();
    expect(sent).toHaveLength(1);
  });

  describe('Retry of a clock-in that could not be confirmed', () => {
    function offlineOnce(sent: Record<string, unknown>[]): Record<string, (ctx: RouteContext) => Response> {
      return clockRoutes(RULES, ({ body }) => {
        sent.push(body ?? {});
        if (sent.length === 1) throw new TypeError('Failed to fetch');
        return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
      });
    }

    it('resends the same reading while it is fresh', async () => {
      const getCurrentPosition = stubGeolocation('sequence');
      const sent: Record<string, unknown>[] = [];
      vi.stubGlobal('fetch', respond(offlineOnce(sent)));

      render(<EmployeeApp />);
      const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
      await userEvent.click(await within(card).findByRole('button', { name: 'Clock in' }));
      await userEvent.click(await within(card).findByRole('button', { name: /Retry clock in/i }));
      expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();

      expect(getCurrentPosition).toHaveBeenCalledTimes(1);
      expect(sent[1].action_key).toBe(sent[0].action_key);
      expect(sent[1].location).toEqual(sent[0].location);
    });

    it('reads a new location instead of replaying one older than two minutes', async () => {
      const getCurrentPosition = stubGeolocation('sequence');
      const sent: Record<string, unknown>[] = [];
      vi.stubGlobal('fetch', respond(offlineOnce(sent)));

      render(<EmployeeApp />);
      const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
      await userEvent.click(await within(card).findByRole('button', { name: 'Clock in' }));
      const retry = await within(card).findByRole('button', { name: /Retry clock in/i });

      // The phone sat offline on site; the worker taps Retry hours later, somewhere else.
      const later = Date.now() + 3 * 60 * 60_000;
      vi.spyOn(Date, 'now').mockReturnValue(later);
      await userEvent.click(retry);
      expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();

      expect(getCurrentPosition).toHaveBeenCalledTimes(2);
      expect(sent[1].action_key).toBe(sent[0].action_key);
      expect(sent[1].location).not.toEqual(sent[0].location);
      expect(sent[1].location).toMatchObject({ status: 'captured' });
    });

    it('treats a pending attempt saved without a capture time as stale', async () => {
      const getCurrentPosition = stubGeolocation('sequence');
      const sent: Record<string, unknown>[] = [];
      sessionStorage.setItem('emp-clock-pending:11', JSON.stringify({
        action: 'clock_in',
        actionKey: 'old-key',
        location: { status: 'captured', latitude: 13.4746, longitude: 144.7506, accuracyMeters: 12 },
      }));
      vi.stubGlobal('fetch', respond(clockRoutes(RULES, ({ body }) => {
        sent.push(body ?? {});
        return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
      })));

      render(<EmployeeApp />);
      const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
      const retryButton = await within(card).findByRole('button', { name: /Retry clock in/i });

      // Legacy coordinates are scrubbed from sessionStorage immediately on mount, before any retry tap.
      const scrubbed = sessionStorage.getItem('emp-clock-pending:11');
      expect(scrubbed).toBeTruthy();
      expect(scrubbed).toContain('old-key');
      expect(scrubbed).not.toContain('latitude');
      expect(scrubbed).not.toContain('longitude');
      expect(scrubbed).not.toContain('13.4746');
      expect(scrubbed).not.toContain('144.7506');
      const parsedScrubbed = JSON.parse(scrubbed!) as Record<string, unknown>;
      expect(parsedScrubbed).not.toHaveProperty('location');
      expect(parsedScrubbed).not.toHaveProperty('locationCapturedAt');

      await userEvent.click(retryButton);
      expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();

      expect(getCurrentPosition).toHaveBeenCalledTimes(1);
      expect(sent[0].action_key).toBe('old-key');
      expect(sent[0].location).not.toEqual({ status: 'captured', latitude: 13.4746, longitude: 144.7506, accuracy_meters: 12 });
    });

    it('drops saved coordinates when retrying after location rules are turned off, while keeping action_key', async () => {
      const getCurrentPosition = stubGeolocation('inside');
      const sent: Record<string, unknown>[] = [];
      sessionStorage.setItem('emp-clock-pending:11', JSON.stringify({
        action: 'clock_in',
        actionKey: 'saved-when-on',
        location: { status: 'captured', latitude: 13.4746, longitude: 144.7506, accuracyMeters: 12 },
        locationCapturedAt: Date.now(),
      }));
      vi.stubGlobal('fetch', respond(clockRoutes(null, ({ body }) => {
        sent.push(body ?? {});
        return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
      })));

      render(<EmployeeApp />);
      const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
      const retryButton = await within(card).findByRole('button', { name: /Retry clock in/i });

      // Legacy coordinates are scrubbed from sessionStorage immediately on mount, before any retry tap.
      const scrubbed = sessionStorage.getItem('emp-clock-pending:11');
      expect(scrubbed).toBeTruthy();
      expect(scrubbed).toContain('saved-when-on');
      expect(scrubbed).not.toContain('latitude');
      expect(scrubbed).not.toContain('longitude');
      expect(scrubbed).not.toContain('13.4746');
      expect(scrubbed).not.toContain('144.7506');
      const parsedScrubbed = JSON.parse(scrubbed!) as Record<string, unknown>;
      expect(parsedScrubbed).not.toHaveProperty('location');
      expect(parsedScrubbed).not.toHaveProperty('locationCapturedAt');

      await userEvent.click(retryButton);
      expect(await within(card).findByText(/Clocked in — saved at/)).toBeTruthy();

      expect(getCurrentPosition).not.toHaveBeenCalled();
      expect(sent[0].action_key).toBe('saved-when-on');
      expect(sent[0]).not.toHaveProperty('location');
    });

    it('never persists precise coordinates in sessionStorage during submission or after a retryable failure and reload', async () => {
      const getCurrentPosition = stubGeolocation('sequence');
      const sent: Record<string, unknown>[] = [];
      const storedDuringSubmit: (string | null)[] = [];
      vi.stubGlobal('fetch', respond(clockRoutes(RULES, ({ body }) => {
        storedDuringSubmit.push(sessionStorage.getItem('emp-clock-pending:11'));
        sent.push(body ?? {});
        if (sent.length === 1) throw new TypeError('Failed to fetch');
        return Response.json({ action: 'clock_in', action_key: body?.action_key, saved: true, status: 'working', timezone: 'Pacific/Guam', punch: shift.punches[0], shift }, { status: 201 });
      })));

      const first = render(<EmployeeApp />);
      const card = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
      await userEvent.click(await within(card).findByRole('button', { name: 'Clock in' }));
      expect(await within(card).findByRole('button', { name: /Retry clock in/i })).toBeTruthy();

      const storedAfterFailure = sessionStorage.getItem('emp-clock-pending:11');
      for (const raw of [storedDuringSubmit[0], storedAfterFailure]) {
        expect(raw).toBeTruthy();
        expect(raw).toContain(String(sent[0].action_key));
        expect(raw).not.toContain('latitude');
        expect(raw).not.toContain('longitude');
        expect(raw).not.toContain('accuracyMeters');
        expect(raw).not.toContain('13.474');
        expect(raw).not.toContain('144.750');
        const parsed = JSON.parse(raw!) as Record<string, unknown>;
        expect(parsed).not.toHaveProperty('location');
        expect(parsed).not.toHaveProperty('locationCapturedAt');
      }

      // Simulate a full page reload after the retryable network failure.
      first.unmount();
      render(<EmployeeApp />);
      const reloadedCard = (await screen.findByRole('heading', { name: 'Time clock' })).closest('section')!;
      await userEvent.click(await within(reloadedCard).findByRole('button', { name: /Retry clock in/i }));
      expect(await within(reloadedCard).findByText(/Clocked in — saved at/)).toBeTruthy();

      expect(getCurrentPosition).toHaveBeenCalledTimes(2);
      expect(sent[1].action_key).toBe(sent[0].action_key);
      expect(sent[1].location).toMatchObject({ status: 'captured' });
      expect(sessionStorage.getItem('emp-clock-pending:11')).toBeNull();
    });
  });

  it('keeps an open recovery draft intact across a transient clock status reload', async () => {
    stubGeolocation('denied');
    let statusCalls = 0;
    const base = clockRoutes(RULES, () => Response.json({ code: 'location_refused', error: 'Location needed' }, { status: 409 }));
    vi.stubGlobal('fetch', respond({
      ...base,
      'GET /employee/clock': () => {
        statusCalls += 1;
        // Second call (from refreshClock after a rejected punch) fails transiently so reload() transitions through loading -> ready.
        if (statusCalls === 2) return Response.json({ error: 'Temporary hiccup' }, { status: 500 });
        return base['GET /employee/clock']({ body: null });
      },
    }));
    window.history.pushState({}, '', '/clock');

    render(<EmployeeApp />);
    const status = (await screen.findByRole('heading', { name: 'Current status' })).closest('section')!;
    await userEvent.click(await screen.findByRole('button', { name: /Recover missed punch or outage/i }));
    await userEvent.type(await screen.findByLabelText(/Reason for recovery/i), 'Draft reason that must survive reload');
    fireEvent.change(screen.getByLabelText(/Clock-in time/i), { target: { value: '06:15' } });
    fireEvent.change(screen.getByLabelText(/Clock-out time/i), { target: { value: '14:45' } });

    // Trigger a clock-in conflict whose refreshClock hits the transient 500 -> reload().
    await userEvent.click(within(status).getByRole('button', { name: 'Clock in' }));
    expect(await within(status).findByText(/Your employer needs your location to clock in/)).toBeTruthy();

    expect((await screen.findByLabelText(/Reason for recovery/i) as HTMLTextAreaElement).value).toBe('Draft reason that must survive reload');
    expect((screen.getByLabelText(/Clock-in time/i) as HTMLInputElement).value).toBe('06:15');
    expect((screen.getByLabelText(/Clock-out time/i) as HTMLInputElement).value).toBe('14:45');
  });

  it('does not reopen the location recovery form after the recovered time saves', async () => {
    stubGeolocation('denied');
    const recovered = {
      ...shift, id: '802', status: 'completed', clocked_out_at: '2026-12-05T16:00:00+10:00', entry_source: 'manual_recovery',
      punches: [], breaks: [], exceptions: [], recoveries: [],
    };
    vi.stubGlobal('fetch', respond({
      ...clockRoutes(RULES, () => Response.json({ code: 'location_refused', error: 'Location needed' }, { status: 409 })),
      'POST /employee/clock/recoveries': ({ body }) => Response.json({
        action: 'manual_recovery',
        action_key: body?.action_key,
        saved: true,
        status: 'completed',
        timezone: 'Pacific/Guam',
        recovery: {
          id: '999',
          recovery_kind: 'outage_shift',
          recovery_source: 'location_blocked',
          reason: String(body?.reason ?? ''),
          occurred_at: '2026-12-05T17:00:00+10:00',
          work_date: '2026-12-05',
          workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
          actor_name: 'Ana Cruz',
          changes_summary: { summary: 'Saved recovery', before: null, after: { status: 'completed' } },
        },
        shift: recovered,
      }, { status: 201 }),
    }));
    window.history.pushState({}, '', '/clock');

    render(<EmployeeApp />);
    const status = (await screen.findByRole('heading', { name: 'Current status' })).closest('section')!;
    await userEvent.click(await within(status).findByRole('button', { name: 'Clock in' }));
    await userEvent.click(await within(status).findByRole('button', { name: 'Record the time I worked' }));
    await userEvent.type(await screen.findByLabelText(/Reason for recovery/i), 'Location was off at the dock');
    fireEvent.change(screen.getByLabelText(/Clock-in time/i), { target: { value: '05:00' } });
    fireEvent.change(screen.getByLabelText(/Clock-out time/i), { target: { value: '07:00' } });
    await userEvent.click(screen.getByRole('button', { name: 'Save recovered time' }));

    expect(await screen.findByText(/Manual recovery saved/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save recovered time' })).toBeNull();
    expect(screen.getByRole('button', { name: /Recover missed punch or outage/i })).toBeTruthy();
  });
});
