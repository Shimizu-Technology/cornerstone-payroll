// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from './kiosk';
import { INPUT_LOCK_MS } from './kiosk/tapGuard';
import { workerHoursTotals } from './kiosk/view';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  type KioskClockActionResponse,
  type KioskSessionResponse,
} from './kiosk-api';

const fixtureDevice = {
  id: '10',
  name: 'Lobby Tablet',
  company_name: 'Harbor Demo Co',
  site_id: '5',
  site_name: 'Tamuning Clinic',
  timezone: 'Pacific/Guam',
  paired_at: '2026-12-05T08:00:00+10:00',
  expires_at: '2027-01-04T08:00:00+10:00',
};

function fixtureSession(name: string, token: string, overrides: Partial<KioskSessionResponse> = {}): KioskSessionResponse {
  return {
    session_token: token,
    expires_at: '2026-12-05T08:03:00+10:00',
    ttl_seconds: 120,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-05T08:01:00+10:00',
    local_date: '2026-12-05',
    site: { id: '5', name: 'Tamuning Clinic', timezone: 'Pacific/Guam' },
    worker: {
      display_name: name,
      status: 'clocked_out',
      active_shift: null,
      assignment_version: 3,
      allowed_work_categories: [
        { id: '41', name: 'Front desk', code: 'FD' },
        { id: '42', name: 'Cleaning', code: 'CL' },
      ],
    },
    ...overrides,
  };
}

const fixtureClockIn: KioskClockActionResponse = {
  action: 'clock_in',
  action_key: 'kiosk-in-1',
  saved: true,
  status: 'working',
  timezone: 'Pacific/Guam',
  site: { id: '5', name: 'Tamuning Clinic' },
  punch: {
    id: '101',
    punch_type: 'clock_in',
    capture_channel: 'kiosk',
    occurred_at: '2026-12-05T08:01:15+10:00',
    work_date: '2026-12-05',
    timezone: 'Pacific/Guam',
  },
  shift: {
    id: '201',
    status: 'working',
    timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-05T08:01:15+10:00',
    clocked_out_at: null,
    clock_in_work_date: '2026-12-05',
    clock_out_work_date: null,
    workweek_started_on: '2026-11-29',
    crosses_midnight: false,
    worked_seconds: null,
  },
};

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

function typeSpaced(digits: string) {
  // 200 ms apart, like a person, so a repeated digit isn't a glove bounce.
  for (const digit of digits) {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
}

/** A forward button waits out the 1 s lock after a screen change (4.22), like a person would. */
async function tapForward(name: string | RegExp) {
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name }));
  await flush();
}

/** Notices the countdown and exits send on their own; none of them may reach the network here. */
function mockNotices() {
  vi.spyOn(kioskApi, 'sendIntent').mockResolvedValue({});
  vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({});
  vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
}

// Today's server has no identification setting, so the tablet asks for the
// worker number, then the PIN, on its own keypad.
async function enterCodeAndPin(code: string, pin: string) {
  typeSpaced(code);
  await tapForward('Continue');
  typeSpaced(pin);
  await tapForward('Continue');
}

async function renderPairedKiosk() {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_fixture');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device: fixtureDevice,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-05T08:01:00+10:00',
    local_date: '2026-12-05',
  });
  mockNotices();
  render(<KioskScreen />);
  await flush();
  expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
}

const greeting = (name: string) => screen.queryByRole('heading', { name: `Hi, ${name}` });

async function signIn(code: string, displayName: string) {
  await enterCodeAndPin(code, '2468');
  expect(greeting(displayName)).toBeTruthy();
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

describe('KioskScreen', () => {
  beforeEach(() => {
    window.localStorage.clear();
    vi.restoreAllMocks();
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('sends tablet requests to the configured versioned API path without Clerk credentials', async () => {
    const send = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({}));
    const base = 'https://payroll-api.example.test/api/v1/';
    await kioskApi.pair('fixture-pairing-code', base);
    await kioskApi.startSession('fixture-device', 'W100', '2468', base);
    await kioskApi.clockIn('fixture-device', 'fixture-session', { actionKey: 'fixture-key' }, base);

    expect(send.mock.calls.map(([url]) => url)).toEqual([
      'https://payroll-api.example.test/api/v1/kiosk/pair',
      'https://payroll-api.example.test/api/v1/kiosk/sessions',
      'https://payroll-api.example.test/api/v1/kiosk/clock/in',
    ]);
    const options = send.mock.calls[2][1];
    expect(options?.headers).toMatchObject({
      'X-Kiosk-Device-Token': 'fixture-device',
      'X-Kiosk-Session-Token': 'fixture-session',
    });
    expect(options?.headers).not.toHaveProperty('Authorization');
    expect(options?.credentials).toBe('omit');
  });

  it('pairs a kiosk, lets two workers clock in in turn through the countdown, and clears worker display between sessions', async () => {
    vi.useFakeTimers(FAKE_TIMERS);
    mockNotices();
    vi.spyOn(kioskApi, 'pair').mockResolvedValue({ device_token: 'kiosk_dev_test_token', device: fixtureDevice });
    const statusSpy = vi.spyOn(kioskApi, 'status');
    const startSpy = vi.spyOn(kioskApi, 'startSession')
      .mockResolvedValueOnce(fixtureSession('Ana C.', 'kiosk_ses_ana', {
        worker: { display_name: 'Ana C.', status: 'clocked_out', active_shift: null, assignment_version: 1, allowed_work_categories: [] },
      }))
      .mockResolvedValueOnce(fixtureSession('Ben S.', 'kiosk_ses_ben', {
        worker: { display_name: 'Ben S.', status: 'clocked_out', active_shift: null, assignment_version: 1, allowed_work_categories: [] },
      }));
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockResolvedValue(fixtureClockIn);
    const endSpy = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    render(<KioskScreen />);
    await flush();

    // Pair the tablet, then start it from Time clock ready with no extra /status call (4.18).
    fireEvent.change(screen.getByLabelText('Pairing code'), { target: { value: 'kx7m9-p2q4w' } });
    await tapForward('Connect this time clock');
    expect(screen.getByRole('heading', { name: 'This time clock is ready' })).toBeTruthy();
    await tapForward('Start the time clock');
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
    expect(statusSpy).not.toHaveBeenCalled();
    expect(screen.getByText('Harbor Demo Co')).toBeTruthy();
    expect(screen.getByText(/Tamuning Clinic/)).toBeTruthy();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('kiosk_dev_test_token');

    // Worker 1 signs in, clocks in with 1 tap (saved immediately at tap time), and taps Done.
    await signIn('101', 'Ana C.');
    await tapForward('Clock in');
    expect(clockIn).toHaveBeenCalledTimes(1);
    expect(screen.getByRole('heading', { name: "You're clocked in" })).toBeTruthy();
    expect(screen.getByText('Saved')).toBeTruthy();
    expect(document.querySelector('[data-kiosk-time]')?.textContent).toBe('8:01 AM');
    // Session stays open during the 5 s Undo window and closes cleanly when Done is tapped.
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    expect(endSpy).not.toHaveBeenCalled();

    await tapForward('Done');
    expect(endSpy).toHaveBeenCalledWith('kiosk_dev_test_token', 'kiosk_ses_ana');
    expect(greeting('Ana C.')).toBeNull();
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();

    // Worker 2 signs in and sees only Ben S. (zero trace of Ana C.)
    await enterCodeAndPin('102', '1357');
    expect(greeting('Ben S.')).toBeTruthy();
    expect(screen.queryByText(/Ana C\./)).toBeNull();
    expect(startSpy).toHaveBeenCalledTimes(2);
  });

  it('shows live hours_summary totals and lets a worker Undo a just-saved punch within 10 seconds', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      worker: {
        display_name: 'Ana C.',
        status: 'clocked_out',
        active_shift: null,
        assignment_version: 1,
        allowed_work_categories: [],
        hours_summary: {
          today_date: '2026-12-05',
          week_start_date: '2026-12-01',
          today_completed_seconds: 3_600,
          week_completed_seconds: 28_800,
        },
      },
    }));
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockResolvedValue(fixtureClockIn);
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockResolvedValue({
      undone: true,
      undone_action: 'clock_in',
      original_action_key: 'k',
      server_now: '2026-12-05T08:01:02.000+10:00',
      worker: {
        status: 'clocked_out',
        active_shift: null,
        active_break: null,
        assignment_version: 1,
        allowed_work_categories: [],
        break_types: ['paid_rest', 'unpaid_meal'],
        hours_summary: {
          today_date: '2026-12-05',
          week_start_date: '2026-12-01',
          today_completed_seconds: 3_600,
          week_completed_seconds: 28_800,
        },
      },
    });
    const endSpy = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    await signIn('101', 'Ana C.');
    expect(document.querySelector('[data-kiosk-today-hours]')?.textContent).toBe('1 h 0 min');
    expect(document.querySelector('[data-kiosk-week-hours]')?.textContent).toBe('8 h 0 min');

    await tapForward('Clock in');
    expect(clockIn).toHaveBeenCalledTimes(1);
    const sentKey = clockIn.mock.calls[0][2].actionKey;
    expect(screen.getByRole('heading', { name: "You're clocked in" })).toBeTruthy();

    // Tap Undo immediately (no 1 s forward lock on Undo).
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(undoSpy).toHaveBeenCalledWith('kiosk_dev_fixture', 'kiosk_ses_ana', { actionKey: sentKey });
    expect(greeting('Ana C.')).toBeTruthy();
    expect(screen.getByText('Undone. Your clock-in was taken back.')).toBeTruthy();
    expect(screen.getByText("You're still clocked out.")).toBeTruthy();
    expect(endSpy).not.toHaveBeenCalled();

    // Clock in again and let the auto-return clear to idle and end the session, once Undo's 12 s are up.
    await tapForward('Clock in');
    expect(screen.getByRole('heading', { name: "You're clocked in" })).toBeTruthy();
    await flush(12_200);
    expect(endSpy).toHaveBeenCalledWith('kiosk_dev_fixture', 'kiosk_ses_ana');
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
  });

  it('clears the stored device token and shows the turned-off stop screen, with setup only for managers, when revoked', async () => {
    window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_revoked');
    vi.spyOn(kioskApi, 'status').mockRejectedValue(
      new KioskApiError('This kiosk is not paired or has been revoked.', 401, 'kiosk_device_unauthorized'),
    );

    render(<KioskScreen />);

    await screen.findByText('This time clock was turned off in Payroll.');
    expect(screen.queryByText(/not paired or has been revoked/)).toBeNull();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBeNull();
    expect(screen.queryByLabelText('Pairing code')).toBeNull();

    fireEvent.click(screen.getByText('For managers'));
    fireEvent.click(screen.getByRole('button', { name: 'Set up this time clock' }));
    expect(screen.getByRole('heading', { name: 'Set up this time clock' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Back' })).toBeTruthy();
  });

  it('offers a status retry instead of a new pairing when a stored pairing cannot be checked', async () => {
    window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_fixture');
    const statusSpy = vi.spyOn(kioskApi, 'status')
      .mockRejectedValueOnce(new KioskApiError('Unable to reach kiosk service.', 503, 'service_unavailable'))
      .mockResolvedValue({
        device: fixtureDevice,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T08:01:00+10:00',
        local_date: '2026-12-05',
      });

    render(<KioskScreen />);

    await waitFor(() => {
      expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
    });
    expect(screen.queryByLabelText('Pairing code')).toBeNull();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('kiosk_dev_fixture');

    expect(screen.getByText("This time clock can't reach the internet.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    await screen.findByRole('heading', { name: 'Enter your worker number' });
    expect(statusSpy).toHaveBeenCalledTimes(2);
  });

  it('keeps the chosen job through saving and the automatic retry: the same key and category, no new choice', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    const inFlight = deferred<KioskClockActionResponse>();
    const clockIn = vi.spyOn(kioskApi, 'clockIn').mockReturnValueOnce(inFlight.promise).mockResolvedValueOnce(fixtureClockIn);

    await signIn('101', 'Ana C.');
    await tapForward('Cleaning, Clock in');
    // Saving immediately at tap time: no tiles, no exits, nothing to change the choice with.
    expect(screen.getByRole('heading', { name: 'Saving your clock-in…' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Clock in/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Exit/ })).toBeNull();

    inFlight.reject(new TypeError('Network request failed'));
    await flush();
    expect(screen.getByRole('heading', { name: "We don't know if your clock-in was saved." })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Cleaning/ })).toBeNull();
    await flush(2_000);
    expect(clockIn).toHaveBeenCalledTimes(2);
    const [, , first] = clockIn.mock.calls[0];
    const [, , retry] = clockIn.mock.calls[1];
    expect(retry.actionKey).toBe(first.actionKey);
    expect(first).toMatchObject({ workCategoryId: '42', assignmentVersion: 3, queuedMs: 0 });
    expect(retry).toMatchObject({ workCategoryId: '42', assignmentVersion: 3 });
    expect(retry.queuedMs).toBeGreaterThan(0);
    expect(screen.getByRole('heading', { name: "You're clocked in" })).toBeTruthy();
  });

  it('clears an idle worker session at the server-issued expiry', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      server_now: '2026-12-05T08:01:00.000+10:00',
      expires_at: '2026-12-05T08:01:03.000+10:00',
    }));

    await signIn('101', 'Ana C.');
    await flush(3_000);
    expect(greeting('Ana C.')).toBeNull();
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
    expect(screen.getByText('The screen closed to keep your information private.')).toBeTruthy();
    expect(screen.getByText("Nothing was changed. You're still clocked out.")).toBeTruthy();
  });

  it('counts a delayed sign-in response against the session from request start', async () => {
    await renderPairedKiosk();
    const pending = deferred<KioskSessionResponse>();
    vi.spyOn(kioskApi, 'startSession').mockReturnValue(pending.promise);
    vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    await enterCodeAndPin('101', '2468');

    // 90 of the 120 server seconds spent in transit and processing.
    await flush(90_000);
    pending.resolve(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    await flush();
    expect(greeting('Ana C.')).toBeTruthy();
    // 30 s are left, so Still here opens 25 s before the end, not after 45 s, and the screen clears by 30 s.
    await flush(4_900);
    expect(screen.queryByRole('alertdialog')).toBeNull();
    await flush(200);
    expect(screen.getByRole('alertdialog')).toBeTruthy();
    await flush(20_000);
    expect(greeting('Ana C.')).toBeNull();
    expect(screen.getByText('The screen closed to keep your information private.')).toBeTruthy();
  });

  it('rejects a sign-in response that arrives after its session deadline without showing worker data', async () => {
    await renderPairedKiosk();
    const pending = deferred<KioskSessionResponse>();
    vi.spyOn(kioskApi, 'startSession').mockReturnValue(pending.promise);
    const endSpy = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    await enterCodeAndPin('101', '2468');

    await flush(120_001);
    pending.resolve(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    await flush();
    expect(screen.getByRole('alert').textContent).toContain('Please sign in again.');
    expect(greeting('Ana C.')).toBeNull();
    expect(screen.queryByText('Front desk')).toBeNull();
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
    expect(screen.getByText('0 digits entered')).toBeTruthy();
    expect(endSpy).toHaveBeenCalledWith('kiosk_dev_fixture', 'kiosk_ses_ana');
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('kiosk_dev_fixture');
    expect(JSON.stringify({ ...window.localStorage })).not.toContain('kiosk_ses_ana');
  });

  it.each([
    ['invalid timestamps', 'not-a-time', 'not-a-time'],
    ['an already expired session', '2026-12-05T08:03:00+10:00', '2026-12-05T08:02:59+10:00'],
  ])('rejects a sign-in response with %s even with a positive TTL', async (_reason, issuedAt, expiresAt) => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      server_now: issuedAt,
      expires_at: expiresAt,
      ttl_seconds: 120,
    }));
    const endSpy = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    await enterCodeAndPin('101', '2468');

    expect(screen.getByRole('alert')).toBeTruthy();
    expect(greeting('Ana C.')).toBeNull();
    expect(endSpy).toHaveBeenCalledWith('kiosk_dev_fixture', 'kiosk_ses_ana');
  });

  it('a late delivery result for a worker who left never changes the next worker\'s screen (P11)', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession')
      .mockResolvedValueOnce(fixtureSession('Ana C.', 'kiosk_ses_ana'))
      .mockResolvedValueOnce(fixtureSession('Ben S.', 'kiosk_ses_ben'));
    vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
    const anaSuccess = deferred<KioskClockActionResponse>();
    const clockIn = vi.spyOn(kioskApi, 'clockIn')
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockReturnValueOnce(anaSuccess.promise);

    await signIn('101', 'Ana C.');
    await tapForward('Front desk, Clock in');
    expect(screen.getByRole('heading', { name: "We don't know if your clock-in was saved." })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush();
    expect(screen.getByText('The time clock keeps trying. If it can\'t save, we\'ll tell you next time you sign in.')).toBeTruthy();

    await signIn('102', 'Ben S.');
    // Ana's retry goes out on its own while Ben is signed in, and lands.
    await flush(2_000);
    expect(clockIn).toHaveBeenCalledTimes(2);
    anaSuccess.resolve(fixtureClockIn);
    await flush();
    expect(greeting('Ben S.')).toBeTruthy();
    expect(screen.queryByRole('heading', { name: "You're clocked in" })).toBeNull();
    expect(screen.queryByText(/Ana C\./)).toBeNull();

    // Back on idle, the saved banner names no one.
    fireEvent.click(screen.getByRole('button', { name: "This isn't me. Clear the screen." }));
    await flush(15_000);
    expect(screen.getByText(/A clock-in from 8:0\d AM was saved\./)).toBeTruthy();
    expect(screen.queryByText(/Ana|Ben/)).toBeNull();
  });

  it('retries with the exact submitted key and choice in the same session, and starts fresh after the session clears', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession')
      .mockResolvedValueOnce(fixtureSession('Ana C.', 'kiosk_ses_ana'))
      .mockResolvedValueOnce(fixtureSession('Ana C.', 'kiosk_ses_ana_2'));
    vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
    const clockIn = vi.spyOn(kioskApi, 'clockIn')
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockResolvedValueOnce(fixtureClockIn);

    await signIn('101', 'Ana C.');
    await tapForward('Cleaning, Clock in');
    expect(screen.getByText('Trying again in 2 seconds')).toBeTruthy();

    // Try now resends the same key and body, at once.
    await tapForward('Try now');
    expect(clockIn).toHaveBeenCalledTimes(2);
    const [, firstSession, firstParams] = clockIn.mock.calls[0];
    const [, retrySession, retryParams] = clockIn.mock.calls[1];
    expect(firstSession).toBe('kiosk_ses_ana');
    expect(retrySession).toBe('kiosk_ses_ana');
    expect({ ...retryParams, queuedMs: 0 }).toEqual(firstParams);
    expect(firstParams).toMatchObject({ workCategoryId: '42', assignmentVersion: 3 });

    // The automatic retry uses the same key too.
    await flush(4_000);
    expect(clockIn).toHaveBeenCalledTimes(3);
    expect(clockIn.mock.calls[2][2].actionKey).toBe(firstParams.actionKey);

    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush();
    await signIn('101', 'Ana C.');
    await tapForward('Front desk, Clock in');
    const fresh = clockIn.mock.calls.find(([, session]) => session === 'kiosk_ses_ana_2');
    expect(fresh).toBeTruthy();
    expect(fresh?.[2].actionKey).not.toBe(firstParams.actionKey);
    expect(fresh?.[2].workCategoryId).toBe('41');
  });
});

// ---------------------------------------------------------------------------
// W1a: the new idle screen, waits, pauses, stop screens and exits (11.2).
// ---------------------------------------------------------------------------

function statusFixture(overrides: Partial<Awaited<ReturnType<typeof kioskApi.status>>> = {}): Awaited<ReturnType<typeof kioskApi.status>> {
  return {
    device: fixtureDevice,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-05T08:01:00+10:00',
    local_date: '2026-12-05',
    identification: { mode: 'pin_only', pin_length: 6 },
    lock: { state: 'open' },
    renew_by: fixtureDevice.expires_at,
    phone_clock_allowed: true,
    ...overrides,
  };
}

async function bootWithFakeTimers(status = statusFixture()) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_fixture');
  const statusSpy = vi.spyOn(kioskApi, 'status').mockResolvedValue(status);
  mockNotices();
  render(<KioskScreen />);
  await flush();
  return statusSpy;
}

describe('KioskScreen W1a', () => {
  beforeEach(() => {
    window.localStorage.clear();
    vi.restoreAllMocks();
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('PIN only: 6 dots, Continue at 6 digits, and the body is {pin} with no worker_code (11.2 #1)', async () => {
    await bootWithFakeTimers();
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
    expect(document.querySelectorAll('[data-dot]')).toHaveLength(6);
    const start = vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      server_now: '2026-12-05T08:01:00+10:00', expires_at: '2026-12-05T08:03:00+10:00',
    }));
    typeSpaced('24681');
    const cont = screen.getByRole('button', { name: 'Continue' }) as HTMLButtonElement;
    expect(cont.disabled).toBe(true);
    typeSpaced('3');
    expect(screen.getByText('6 of 6 digits entered. Tap Continue.')).toBeTruthy();
    expect(screen.getByText('Now tap Continue')).toBeTruthy();
    fireEvent.click(cont);
    await flush();
    expect(start).toHaveBeenCalledWith('kiosk_dev_fixture', null, '246813');
    expect(greeting('Ana C.')).toBeTruthy();

    // The request body itself: {pin} only.
    const send = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({}));
    start.mockRestore();
    await kioskApi.startSession('kiosk_dev_fixture', null, '246813', 'https://api.example.test/api/v1');
    expect(JSON.parse(String(send.mock.calls[0][1]?.body))).toEqual({ pin: '246813' });
  });

  it('number + PIN in two steps; Change goes back; a 24-digit number fits (11.2 #2)', async () => {
    await bootWithFakeTimers(statusFixture({
      identification: { mode: 'worker_code_and_pin', pin_min: 4, pin_max: 8, code_max: 24, code_digits_only: true },
    }));
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
    typeSpaced('1042');
    await tapForward('Continue');
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
    expect(screen.getByText('Worker number 1042')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Change' }));
    await flush();
    expect(screen.getByRole('heading', { name: 'Enter your worker number' })).toBeTruthy();
    expect(document.querySelector('[data-kiosk-code]')?.textContent).toBe('1042');

    fireEvent.click(screen.getByRole('button', { name: 'Erase all digits' }));
    const long = '123456789012345678901234';
    typeSpaced(`${long}5`);
    expect(document.querySelector('[data-kiosk-code]')?.textContent).toBe(long);
    expect(document.querySelector('[data-kiosk-code]')?.classList.contains('k-long')).toBe(true);
    const start = vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
    await flush();
    typeSpaced('2468');
    await tapForward('Continue');
    expect(start).toHaveBeenCalledWith('kiosk_dev_fixture', long, '2468');
  });

  it('pin_retry_delay counts down in words, disables the keys, and re-enables them at 0 (11.2 #3)', async () => {
    await bootWithFakeTimers();
    vi.spyOn(kioskApi, 'startSession').mockRejectedValue(new KioskApiError('raw', 429, 'pin_retry_delay', 10, { retry_after_seconds: 10 }));
    typeSpaced('135792');
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
    await flush();
    expect(screen.getByText('Please wait 10 seconds')).toBeTruthy();
    expect(screen.getByText(/The next person can try when the timer ends/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Wait 10 seconds' })).toBeTruthy();
    expect((screen.getByRole('button', { name: '5' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.queryByText('raw')).toBeNull();
    await flush(9_000);
    expect(screen.getByRole('button', { name: 'Wait 1 second' })).toBeTruthy();
    await flush(1_000);
    expect(screen.queryByText(/Please wait/)).toBeNull();
    expect((screen.getByRole('button', { name: '5' }) as HTMLButtonElement).disabled).toBe(false);
    typeSpaced('5');
    expect(screen.getByText('1 of 6 digits entered')).toBeTruthy();
  });

  it('kiosk_paused shows the paused stop screen with the clock; requires_manager shows the manager copy; an open lock returns to idle (11.2 #4)', async () => {
    const statusSpy = await bootWithFakeTimers();
    const start = vi.spyOn(kioskApi, 'startSession').mockRejectedValueOnce(new KioskApiError('raw', 429, 'kiosk_paused', 2_140, {
      paused_until: '2026-12-05T13:05:00+10:00', requires_manager: false, scope: 'device', trigger: 'hourly_device',
    }));
    typeSpaced('135792');
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
    await flush();
    expect(screen.getByRole('heading', { name: 'This time clock is paused' })).toBeTruthy();
    expect(screen.getByText("You can't clock in or out here right now.")).toBeTruthy();
    expect(screen.getByText('Too many wrong PINs were typed here. It opens again at 1:05 PM, or sooner if a manager unlocks it.')).toBeTruthy();
    expect(document.querySelector('[data-kiosk-clock]')?.textContent).toMatch(/^8:0\d AM$/);
    expect(screen.getByText(/You can use your phone instead/)).toBeTruthy();

    // The re-check every 10 s sees a manager-only hold, then the unlock.
    statusSpy.mockResolvedValueOnce(statusFixture({
      lock: { state: 'paused', scope: 'company', paused_until: null, retry_after_seconds: null, requires_manager: true },
    }));
    await flush(10_000);
    expect(screen.getByText('Too many wrong PINs were typed here today. It stays paused until a manager unlocks it.')).toBeTruthy();
    statusSpy.mockResolvedValueOnce(statusFixture());
    await flush(10_000);
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
    expect(start).toHaveBeenCalledTimes(1);
  });

  it('heartbeat: /status every 5 minutes; one failure retries at 10 s; two show the offline screen (11.2 #15)', async () => {
    const statusSpy = await bootWithFakeTimers();
    expect(statusSpy).toHaveBeenCalledTimes(1);
    await flush(299_000);
    expect(statusSpy).toHaveBeenCalledTimes(1);
    await flush(1_000);
    expect(statusSpy).toHaveBeenCalledTimes(2);
    await flush(300_000);
    expect(statusSpy).toHaveBeenCalledTimes(3);

    statusSpy.mockRejectedValueOnce(new TypeError('Network request failed'));
    await flush(300_000);
    expect(statusSpy).toHaveBeenCalledTimes(4);
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
    statusSpy.mockRejectedValueOnce(new TypeError('Network request failed'));
    await flush(10_000);
    expect(statusSpy).toHaveBeenCalledTimes(5);
    expect(screen.getByRole('heading', { name: "You can't clock in or out here right now" })).toBeTruthy();
    expect(screen.getByText("This time clock can't reach the internet.")).toBeTruthy();
    expect(screen.getByText('Trying again in 5 seconds')).toBeTruthy();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('kiosk_dev_fixture');

    // Offline retries on its own and comes back to idle.
    await flush(5_000);
    expect(statusSpy).toHaveBeenCalledTimes(6);
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
  });

  it('an exit shows its idle message for 15 s and the next digit clears it; Exit is neutral (11.2 #16)', async () => {
    await bootWithFakeTimers();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      server_now: '2026-12-05T08:01:00+10:00', expires_at: '2026-12-05T08:03:00+10:00',
    }));
    const end = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
    const signInAna = async () => {
      typeSpaced('246813');
      fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
      await flush();
      expect(greeting('Ana C.')).toBeTruthy();
    };

    await signInAna();
    fireEvent.click(screen.getByRole('button', { name: 'Exit Change nothing' }));
    await flush();
    expect(end).toHaveBeenCalledWith('kiosk_dev_fixture', 'kiosk_ses_ana');
    const panel = document.querySelector('.k-panel') as HTMLElement;
    expect(panel.textContent).toContain('Nothing was changed.');
    expect(panel.textContent).toContain("You're still clocked out.");
    expect(panel.classList.contains('k-p-neutral')).toBe(true);
    expect(panel.classList.contains('k-p-ok')).toBe(false);
    expect(panel.querySelector('svg[data-icon="check"]')).toBeNull();
    await flush(14_000);
    expect(screen.getByText('Nothing was changed.')).toBeTruthy();
    await flush(1_000);
    expect(screen.queryByText('Nothing was changed.')).toBeNull();

    await signInAna();
    fireEvent.click(screen.getByRole('button', { name: "This isn't me. Clear the screen." }));
    await flush();
    expect(screen.getByText('Screen cleared. Nothing was saved.')).toBeTruthy();
    typeSpaced('7');
    expect(screen.queryByText('Screen cleared. Nothing was saved.')).toBeNull();
  });

  it('clears a partial PIN 10 s after the last key (4.2, CU4-S2)', async () => {
    await bootWithFakeTimers();
    typeSpaced('24');
    expect(screen.getByText('2 of 6 digits entered')).toBeTruthy();
    await flush(9_000);
    expect(screen.getByText('2 of 6 digits entered')).toBeTruthy();
    await flush(1_000);
    expect(screen.getByText('0 of 6 digits entered')).toBeTruthy();
  });

  it('shows the 3rd-wrong-PIN warning and the same words for every cause (4.3)', async () => {
    await bootWithFakeTimers();
    vi.spyOn(kioskApi, 'startSession').mockRejectedValue(new KioskApiError('No such worker at this site', 401, 'invalid_credentials'));
    for (let attempt = 1; attempt <= 3; attempt += 1) {
      typeSpaced('135792');
      fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
      await flush();
      expect(screen.getByRole('alert').textContent).toContain("That PIN didn't work.");
      expect(screen.getByText('0 of 6 digits entered')).toBeTruthy();
    }
    expect(screen.getByRole('alert').textContent).toContain('One more wrong PIN and the keypad waits 5 seconds.');
    expect(screen.queryByText(/No such worker/)).toBeNull();
  });
});

// ---------------------------------------------------------------------------
// W1b: Setup and Time clock ready (4.17, 4.18, 11.2 #13).
// ---------------------------------------------------------------------------

function pairFixture(overrides: Partial<Awaited<ReturnType<typeof kioskApi.pair>>> = {}): Awaited<ReturnType<typeof kioskApi.pair>> {
  return {
    device_token: 'kiosk_dev_paired',
    device: { ...fixtureDevice, paired_at: '2026-12-07T05:46:00+10:00', expires_at: '2027-01-06T05:46:00+10:00' },
    identification: { mode: 'pin_only', pin_length: 6 },
    break_types: ['paid_rest', 'unpaid_meal'],
    lock: { state: 'open' },
    renew_by: '2027-01-06T05:46:00+10:00',
    phone_clock_allowed: true,
    ...overrides,
  };
}

function typePairing(keys: string) {
  const field = screen.getByLabelText('Pairing code') as HTMLInputElement;
  for (const key of keys) fireEvent.change(field, { target: { value: field.value + key } });
}

const pairingCells = () => [...document.querySelectorAll('[data-cell]')].map((cell) => cell.textContent).join('');

describe('KioskScreen W1b', () => {
  beforeEach(() => {
    window.localStorage.clear();
    vi.restoreAllMocks();
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('setup: the rule before typing, the boxes fill, O, 0, I and 1 are named, both banners, then ready and Start (11.2 #13)', async () => {
    vi.useFakeTimers(FAKE_TIMERS);
    const statusSpy = vi.spyOn(kioskApi, 'status');
    const pairSpy = vi.spyOn(kioskApi, 'pair')
      .mockRejectedValueOnce(new KioskApiError('RAW expired', 401, 'pairing_code_expired'))
      .mockRejectedValueOnce(new KioskApiError('RAW invalid', 401, 'invalid_pairing_code'))
      .mockResolvedValueOnce(pairFixture());
    render(<KioskScreen />);
    await flush();

    // First launch: no company yet, the rule before any typing, and the workers line.
    expect(document.querySelector('[data-kiosk-frame]')?.getAttribute('data-kiosk-frame')).toBe('generic');
    expect(document.querySelector('.k-hdr-name')?.textContent).toBe('Time clock');
    expect(screen.getByRole('heading', { name: 'Set up this time clock' })).toBeTruthy();
    expect(screen.getByText('10 letters and numbers. Codes never use O, 0, I or 1.')).toBeTruthy();
    expect(screen.getByText("Workers: this time clock isn't set up yet. Tell your manager.")).toBeTruthy();
    expect(pairingCells()).toBe('');
    const connect = screen.getByRole('button', { name: 'Connect this time clock' }) as HTMLButtonElement;
    expect(connect.disabled).toBe(true);
    // Connect is a forward button: locked for its first second (4.22 §3).
    await flush(INPUT_LOCK_MS);

    // Each look-alike is named at once, in the status line under the boxes.
    const badLine = document.querySelector('[data-kiosk-badchar]')!;
    for (const char of ['O', '0', 'I', '1']) {
      typePairing(char);
      expect(badLine.textContent).toBe(`${char} is never in codes. Codes never use O, 0, I or 1. Check that letter or number.`);
    }
    expect(pairingCells()).toBe('');
    typePairing('kx7m9 - p2q4w');
    expect(pairingCells()).toBe('KX7M9P2Q4W');
    expect(badLine.textContent).toBe('');
    expect(connect.disabled).toBe(false);

    // An expired code: its banner above the steps, and the code is cleared.
    fireEvent.click(connect);
    expect(connect.textContent).toContain('Connecting…');
    await flush();
    expect(pairSpy).toHaveBeenLastCalledWith('KX7M9P2Q4W');
    let alert = screen.getByRole('alert');
    expect(alert.textContent).toBe('That code expiredCodes last 15 minutes. Make a new one in Payroll and type it here.');
    expect(alert.compareDocumentPosition(screen.getByRole('heading', { name: 'Set up this time clock' })) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(pairingCells()).toBe('');
    expect(screen.queryByText(/RAW/)).toBeNull();

    // A code that didn't work: its banner, and Enter submits.
    typePairing('HX7M9P2Q4W');
    expect(screen.queryByRole('alert')).toBeNull();
    fireEvent.keyDown(screen.getByLabelText('Pairing code'), { key: 'Enter' });
    await flush();
    alert = screen.getByRole('alert');
    expect(alert.textContent).toBe("That code didn't workCheck each letter and number. Codes never use O, 0, I or 1.");
    expect(statusSpy).not.toHaveBeenCalled();

    // The right code: Time clock ready, with site, company and the expiry date.
    fireEvent.change(screen.getByLabelText('Pairing code'), { target: { value: 'KX7M9P2Q4W' } });
    fireEvent.click(screen.getByRole('button', { name: 'Connect this time clock' }));
    await flush();
    expect(screen.getByRole('heading', { name: 'This time clock is ready' })).toBe(document.activeElement);
    expect(screen.getByText('Tamuning Clinic · Harbor Demo Co')).toBeTruthy();
    expect(screen.getByText('Setup lasts until January 6, 2027. Payroll will remind you 7 days before. Renew it there.')).toBeTruthy();
    expect(document.querySelectorAll('details[data-ready-row]')).toHaveLength(5);
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('kiosk_dev_paired');

    // Start goes straight to idle on pair's own identification: PIN only, 6 dots, no /status call.
    await tapForward('Start the time clock');
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
    expect(document.querySelectorAll('[data-dot]')).toHaveLength(6);
    expect(document.querySelector('.k-clock')?.textContent).toBe('5:46 AM');
    expect(statusSpy).not.toHaveBeenCalled();
    expect(pairSpy).toHaveBeenCalledTimes(3);
  });

  it("Start uses pair's lock block: a paused tablet opens on the paused stop screen, still with no /status call", async () => {
    vi.useFakeTimers(FAKE_TIMERS);
    const statusSpy = vi.spyOn(kioskApi, 'status');
    vi.spyOn(kioskApi, 'pair').mockResolvedValue(pairFixture({
      lock: { state: 'paused', scope: 'device', paused_until: '2026-12-07T06:30:00+10:00', retry_after_seconds: 2_640, requires_manager: false },
    }));
    render(<KioskScreen />);
    await flush();
    typePairing('KX7M9P2Q4W');
    await tapForward('Connect this time clock');
    await tapForward('Start the time clock');
    expect(screen.getByRole('heading', { name: 'This time clock is paused' })).toBeTruthy();
    expect(screen.getByText(/It opens again at 6:30 AM/)).toBeTruthy();
    expect(statusSpy).not.toHaveBeenCalled();
  });

  it('a pairing that cannot reach the server says so and keeps the code for another try', async () => {
    vi.useFakeTimers(FAKE_TIMERS);
    vi.spyOn(kioskApi, 'pair').mockRejectedValueOnce(new KioskApiError('RAW', 503, 'service_unavailable'));
    render(<KioskScreen />);
    await flush();
    typePairing('KX7M9P2Q4W');
    await tapForward('Connect this time clock');
    expect(screen.getByRole('alert').textContent).toBe("This time clock can't reach the internetCheck the Wi-Fi, then tap Connect again.");
    expect(pairingCells()).toBe('KX7M9P2Q4W');
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBeNull();
  });

  it('expired: setup sits inside For managers, has no workers line, and Back returns to the stop screen (4.16)', async () => {
    vi.useFakeTimers(FAKE_TIMERS);
    window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_expired');
    vi.spyOn(kioskApi, 'status').mockRejectedValue(new KioskApiError('RAW', 401, 'kiosk_device_expired'));
    render(<KioskScreen />);
    await flush();
    expect(screen.getByText("This time clock's setup has ended.")).toBeTruthy();
    expect(screen.queryByLabelText('Pairing code')).toBeNull();

    fireEvent.click(screen.getByText('For managers'));
    fireEvent.click(screen.getByRole('button', { name: 'Set up this time clock' }));
    await flush();
    expect(screen.getByRole('heading', { name: 'Set up this time clock' })).toBe(document.activeElement);
    expect(screen.queryByText(/Workers: this time clock/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Back' }));
    await flush();
    expect(screen.getByText("This time clock's setup has ended.")).toBeTruthy();
    expect(screen.queryByLabelText('Pairing code')).toBeNull();
  });
});

describe('PR 2 Undo & hours summary edge cases', () => {
  beforeEach(() => {
    window.localStorage.clear();
    vi.restoreAllMocks();
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('workerHoursTotals only adds active shift seconds to Today/This week when work dates match', () => {
    const serverNow = Date.parse('2026-12-07T09:00:00+10:00');
    const overnight = workerHoursTotals({
      display_name: 'Ana C.',
      status: 'working',
      active_shift: {
        id: '201',
        status: 'working',
        timezone: 'Pacific/Guam',
        clocked_in_at: '2026-12-06T22:00:00+10:00',
        clocked_out_at: null,
        clock_in_work_date: '2026-12-06',
        clock_out_work_date: null,
        workweek_started_on: '2026-12-06',
        crosses_midnight: true,
        worked_seconds: null,
      },
      allowed_work_categories: [],
      assignment_version: 1,
      hours_summary: {
        today_date: '2026-12-07',
        week_start_date: '2026-12-06',
        today_completed_seconds: 0,
        week_completed_seconds: 3_600,
      },
    }, serverNow);
    expect(overnight).toEqual({ today: '0 min', week: '12 h 0 min' });

    const priorWeek = workerHoursTotals({
      display_name: 'Ana C.',
      status: 'working',
      active_shift: {
        id: '202',
        status: 'working',
        timezone: 'Pacific/Guam',
        clocked_in_at: '2026-12-05T22:00:00+10:00',
        clocked_out_at: null,
        clock_in_work_date: '2026-12-05',
        clock_out_work_date: null,
        workweek_started_on: '2026-11-29',
        crosses_midnight: true,
        worked_seconds: null,
      },
      allowed_work_categories: [],
      assignment_version: 1,
      hours_summary: {
        today_date: '2026-12-07',
        week_start_date: '2026-12-06',
        today_completed_seconds: 1_800,
        week_completed_seconds: 7_200,
      },
    }, serverNow);
    expect(priorWeek).toEqual({ today: '30 min', week: '2 h 0 min' });
  });

  it('workerHoursTotals leaves an unpaid meal in progress out of the live portion, but not a paid rest break', () => {
    const serverNow = Date.parse('2026-12-07T09:00:00+10:00');
    const onBreak = (breakType: 'unpaid_meal' | 'paid_rest') => workerHoursTotals({
      display_name: 'Ana C.',
      status: 'on_break',
      active_shift: {
        id: '203',
        status: 'on_break',
        timezone: 'Pacific/Guam',
        clocked_in_at: '2026-12-07T05:00:00+10:00',
        clocked_out_at: null,
        clock_in_work_date: '2026-12-07',
        clock_out_work_date: null,
        workweek_started_on: '2026-12-06',
        crosses_midnight: false,
        worked_seconds: null,
      },
      active_break: { id: '91', break_type: breakType, started_at: '2026-12-07T08:15:00+10:00' },
      allowed_work_categories: [],
      assignment_version: 1,
      hours_summary: {
        today_date: '2026-12-07',
        week_start_date: '2026-12-06',
        today_completed_seconds: 0,
        week_completed_seconds: 3_600,
      },
    }, serverNow);
    // 4 h on the clock, 45 min of it on the meal so far.
    expect(onBreak('unpaid_meal')).toEqual({ today: '3 h 15 min', week: '4 h 15 min' });
    expect(onBreak('paid_rest')).toEqual({ today: '4 h 0 min', week: '5 h 0 min' });
  });

  it('hides Undo when a saved punch carries review_exceptions', async () => {
    await bootWithFakeTimers();
    const startSession = vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      worker: {
        display_name: 'Ana C.',
        status: 'working',
        active_shift: {
          id: '201',
          status: 'working',
          timezone: 'Pacific/Guam',
          clocked_in_at: '2026-12-05T05:00:00+10:00',
          clocked_out_at: null,
          clock_in_work_date: '2026-12-05',
          clock_out_work_date: null,
          workweek_started_on: '2026-11-29',
          crosses_midnight: false,
          worked_seconds: null,
          open_check: { state: 'ok' },
        },
        active_break: null,
        assignment_version: 1,
        allowed_work_categories: [],
        break_types: ['paid_rest'],
      },
    }));
    vi.spyOn(kioskApi, 'clockOut').mockResolvedValue({
      action: 'clock_out',
      action_key: 'k_exc',
      saved: true,
      status: 'completed',
      timezone: 'Pacific/Guam',
      site: { id: '5', name: 'Kitchen Main' },
      punch: { id: '1', punch_type: 'clock_out', capture_channel: 'kiosk', occurred_at: '2026-12-05T08:01:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam' },
      shift: {
        id: '201', status: 'completed', timezone: 'Pacific/Guam', clocked_in_at: '2026-12-05T05:00:00+10:00', clocked_out_at: '2026-12-05T08:01:00+10:00',
        clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', workweek_started_on: '2026-11-29', crosses_midnight: false, worked_seconds: 10_860,
      },
      review_exceptions: [{ id: '99', exception_type: 'stale_shift_review' }],
    });
    typeSpaced('246813');
    await tapForward('Continue');
    expect(startSession).toHaveBeenCalledTimes(1);
    await tapForward('Clock out');
    expect(document.querySelector('main')?.getAttribute('data-kiosk-screen')).toBe('success');
    expect(document.querySelector('[data-kiosk-undo]')).toBeNull();
  });

  it('guards double-tap Undo, handles undo_window_expired, and preserves shiftCheck after Undo', async () => {
    await bootWithFakeTimers();
    const staleShift = {
      id: '201',
      status: 'working' as const,
      timezone: 'Pacific/Guam',
      clocked_in_at: '2026-12-04T05:00:00+10:00',
      clocked_out_at: null,
      clock_in_work_date: '2026-12-04',
      clock_out_work_date: null,
      workweek_started_on: '2026-11-29',
      crosses_midnight: false,
      worked_seconds: null,
      open_check: { state: 'stale' as const, reason: 'elapsed' as const, open_seconds: 97_260, occurrence: null },
    };
    const staleWorker = {
      display_name: 'Ana C.',
      status: 'working' as const,
      active_shift: staleShift,
      active_break: null,
      assignment_version: 1,
      allowed_work_categories: [],
      break_types: ['paid_rest' as const],
    };
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', { worker: staleWorker }));
    const startBreak = vi.spyOn(kioskApi, 'startBreak').mockResolvedValue({
      action: 'break_start',
      action_key: 'k_brk_1',
      saved: true,
      status: 'on_break',
      timezone: 'Pacific/Guam',
      site: { id: '5', name: 'Kitchen Main' },
      break: { id: '90', break_type: 'paid_rest', started_at: '2026-12-05T08:01:00+10:00' },
      shift: staleShift,
    });
    let resolveUndo!: (v: Awaited<ReturnType<typeof kioskApi.undoAction>>) => void;
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockImplementationOnce(() => new Promise((r) => { resolveUndo = r; }));

    typeSpaced('246813');
    await tapForward('Continue');
    await tapForward('Yes, still working');
    await tapForward(/^Short break/);
    expect(startBreak.mock.calls[0][2].shiftCheck).toBe('still_working');

    const undoBtn = document.querySelector('[data-kiosk-undo]') as HTMLButtonElement;
    fireEvent.click(undoBtn);
    fireEvent.click(undoBtn);
    expect(undoSpy).toHaveBeenCalledTimes(1);

    resolveUndo({
      undone: true,
      undone_action: 'break_start',
      original_action_key: 'k_brk_1',
      server_now: '2026-12-05T08:01:02+10:00',
      worker: staleWorker,
    });
    await flush();
    expect(document.querySelector('main')?.getAttribute('data-kiosk-screen')).toBe('worker');

    // Re-tapping Short break after Undo still sends shiftCheck: 'still_working'.
    await tapForward(/^Short break/);
    expect(startBreak).toHaveBeenCalledTimes(2);
    expect(startBreak.mock.calls[1][2].shiftCheck).toBe('still_working');

    // Permanent undo_window_expired removes the Undo button and displays the error alert.
    undoSpy.mockRejectedValueOnce(new KioskApiError('expired', 409, 'undo_window_expired'));
    fireEvent.click(document.querySelector('[data-kiosk-undo]') as HTMLButtonElement);
    await flush();
    expect(document.querySelector('[data-kiosk-undo-error]')?.textContent).toContain('Too late to undo');
    expect(document.querySelector('[data-kiosk-undo]')).toBeNull();
  });
});
