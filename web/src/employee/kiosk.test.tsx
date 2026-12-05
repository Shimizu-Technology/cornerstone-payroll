// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from './kiosk';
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

async function renderPairedKiosk() {
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_fixture');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device: fixtureDevice,
    timezone: 'Pacific/Guam',
    server_now: '2026-12-05T08:01:00+10:00',
    local_date: '2026-12-05',
  });
  render(<KioskScreen />);
  await waitFor(() => {
    expect(screen.getByLabelText('Worker code')).toBeTruthy();
  });
}

async function signIn(code: string, displayName: string) {
  fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: code } });
  fireEvent.change(screen.getByLabelText('PIN'), { target: { value: '2468' } });
  fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
  await waitFor(() => {
    expect(screen.getByText(displayName)).toBeTruthy();
  });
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

  it('pairs a kiosk, lets two workers clock in in turn, and clears worker display between sessions', async () => {
    vi.spyOn(kioskApi, 'pair').mockResolvedValue({
      device_token: 'kiosk_dev_test_token',
      device: {
        id: '10',
        name: 'Lobby Tablet',
        company_name: 'Harbor Demo Co',
        site_id: '5',
        site_name: 'Tamuning Clinic',
        timezone: 'Pacific/Guam',
        paired_at: '2026-12-05T08:00:00+10:00',
        expires_at: '2027-01-04T08:00:00+10:00',
      },
    });
    vi.spyOn(kioskApi, 'status').mockResolvedValue({
      device: {
        id: '10',
        name: 'Lobby Tablet',
        company_name: 'Harbor Demo Co',
        site_id: '5',
        site_name: 'Tamuning Clinic',
        timezone: 'Pacific/Guam',
        paired_at: '2026-12-05T08:00:00+10:00',
        expires_at: '2027-01-04T08:00:00+10:00',
      },
      timezone: 'Pacific/Guam',
      server_now: '2026-12-05T08:01:00+10:00',
      local_date: '2026-12-05',
    });

    const startSpy = vi.spyOn(kioskApi, 'startSession')
      .mockResolvedValueOnce({
        session_token: 'kiosk_ses_ana',
        expires_at: '2026-12-05T08:03:00+10:00',
        ttl_seconds: 120,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T08:01:00+10:00',
        local_date: '2026-12-05',
        site: { id: '5', name: 'Tamuning Clinic', timezone: 'Pacific/Guam' },
        worker: {
          display_name: 'Ana C.',
          status: 'clocked_out',
          active_shift: null,
          assignment_version: 1,
          allowed_work_categories: [],
        },
      })
      .mockResolvedValueOnce({
        session_token: 'kiosk_ses_ben',
        expires_at: '2026-12-05T08:04:00+10:00',
        ttl_seconds: 120,
        timezone: 'Pacific/Guam',
        server_now: '2026-12-05T08:02:00+10:00',
        local_date: '2026-12-05',
        site: { id: '5', name: 'Tamuning Clinic', timezone: 'Pacific/Guam' },
        worker: {
          display_name: 'Ben S.',
          status: 'clocked_out',
          active_shift: null,
          assignment_version: 1,
          allowed_work_categories: [],
        },
      });

    vi.spyOn(kioskApi, 'clockIn').mockResolvedValue({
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
    });
    const endSpy = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    render(<KioskScreen />);

    // Pair the tablet
    fireEvent.change(screen.getByLabelText('Pairing code'), { target: { value: 'K7M9P-2Q4WX' } });
    fireEvent.click(screen.getByRole('button', { name: 'Pair kiosk' }));

    await waitFor(() => {
      expect(screen.getByText('Lobby Tablet')).toBeTruthy();
    });
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('kiosk_dev_test_token');

    // Worker 1 signs in, clocks in, and clears screen
    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await waitFor(() => {
      expect(screen.getByText('Ana C.')).toBeTruthy();
    });

    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => {
      expect(screen.getByRole('button', { name: 'Done — Clear screen' })).toBeTruthy();
    });

    fireEvent.click(screen.getByRole('button', { name: 'Done — Clear screen' }));
    await waitFor(() => {
      expect(screen.queryByText('Ana C.')).toBeNull();
      expect(screen.getByLabelText('Worker code')).toBeTruthy();
    });
    expect(endSpy).toHaveBeenCalledWith('kiosk_dev_test_token', 'kiosk_ses_ana');

    // Worker 2 signs in and sees only Ben S. (zero trace of Ana C.)
    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W102' } });
    fireEvent.change(screen.getByLabelText('PIN'), { target: { value: '1357' } });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await waitFor(() => {
      expect(screen.getByText('Ben S.')).toBeTruthy();
    });
    expect(screen.queryByText('Ana C.')).toBeNull();
    expect(startSpy).toHaveBeenCalledTimes(2);
  });

  it('clears stored device token and returns to pairing screen when revoked', async () => {
    window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'kiosk_dev_revoked');
    vi.spyOn(kioskApi, 'status').mockRejectedValue(
      new KioskApiError('This kiosk is not paired or has been revoked.', 401, 'kiosk_device_unauthorized'),
    );

    render(<KioskScreen />);

    await waitFor(() => {
      expect(screen.getByText('Pair this kiosk')).toBeTruthy();
    });
    expect(screen.getByRole('alert').textContent).toContain('revoked');
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBeNull();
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

    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => {
      expect(screen.getByLabelText('Worker code')).toBeTruthy();
    });
    expect(statusSpy).toHaveBeenCalledTimes(2);
  });

  it('locks the work category while a clock-in is saving and while its retry is pending', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    const inFlight = deferred<KioskClockActionResponse>();
    vi.spyOn(kioskApi, 'clockIn').mockReturnValueOnce(inFlight.promise);

    await signIn('W101', 'Ana C.');
    const select = screen.getByLabelText('Work category') as HTMLSelectElement;
    expect(select.disabled).toBe(false);
    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => {
      expect((screen.getByLabelText('Work category') as HTMLSelectElement).disabled).toBe(true);
    });

    inFlight.reject(new TypeError('Network request failed'));
    await waitFor(() => {
      expect(screen.getByText(/Trying again sends the same clock-in/)).toBeTruthy();
    });
    expect((screen.getByLabelText('Work category') as HTMLSelectElement).disabled).toBe(true);
    expect((screen.getByLabelText('Work category') as HTMLSelectElement).value).toBe('41');
  });

  it('clears an idle worker session at the server-issued expiry', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession').mockResolvedValue(fixtureSession('Ana C.', 'kiosk_ses_ana', {
      server_now: '2026-12-05T08:01:00.000+10:00',
      expires_at: '2026-12-05T08:01:00.050+10:00',
    }));

    await signIn('W101', 'Ana C.');

    await waitFor(() => {
      expect(screen.queryByText('Ana C.')).toBeNull();
    });
    expect(screen.getByLabelText('Worker code')).toBeTruthy();
    expect(screen.getByRole('alert').textContent).toContain('expired');
  });

  it('counts a delayed sign-in response against the session from request start', async () => {
    await renderPairedKiosk();
    let monotonic = 1_000;
    vi.spyOn(performance, 'now').mockImplementation(() => monotonic);
    const pending = deferred<KioskSessionResponse>();
    vi.spyOn(kioskApi, 'startSession').mockReturnValue(pending.promise);
    vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
    const setTimeoutSpy = vi.spyOn(window, 'setTimeout');

    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    // 90 of the 120 server seconds spent in transit and processing.
    monotonic += 90_000;
    pending.resolve(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    await waitFor(() => {
      expect(screen.getByText('Ana C.')).toBeTruthy();
    });
    const expiryDelays = setTimeoutSpy.mock.calls.map(([, delay]) => delay);
    expect(expiryDelays).toContain(30_000);
    expect(expiryDelays).not.toContain(120_000);
    expect(kioskApi.endSession).not.toHaveBeenCalled();
  });

  it('rejects a sign-in response that arrives after its session deadline without showing worker data', async () => {
    await renderPairedKiosk();
    let monotonic = 1_000;
    vi.spyOn(performance, 'now').mockImplementation(() => monotonic);
    const pending = deferred<KioskSessionResponse>();
    vi.spyOn(kioskApi, 'startSession').mockReturnValue(pending.promise);
    const endSpy = vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });

    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    monotonic += 120_001;
    pending.resolve(fixtureSession('Ana C.', 'kiosk_ses_ana'));
    await waitFor(() => {
      expect(screen.getByRole('alert').textContent).toContain('expired');
    });
    expect(screen.queryByText('Ana C.')).toBeNull();
    expect(screen.queryByText('Front desk')).toBeNull();
    expect(screen.getByLabelText('Worker code')).toBeTruthy();
    expect((screen.getByLabelText('PIN') as HTMLInputElement).value).toBe('');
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

    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await waitFor(() => {
      expect(screen.getByRole('alert')).toBeTruthy();
    });
    expect(screen.queryByText('Ana C.')).toBeNull();
    expect(endSpy).toHaveBeenCalledWith('kiosk_dev_fixture', 'kiosk_ses_ana');
  });

  it('ignores a late punch failure or success from a cleared session after the next worker signs in', async () => {
    await renderPairedKiosk();
    vi.spyOn(kioskApi, 'startSession')
      .mockResolvedValueOnce(fixtureSession('Ana C.', 'kiosk_ses_ana'))
      .mockResolvedValueOnce(fixtureSession('Ben S.', 'kiosk_ses_ben'));
    vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
    const anaFailure = deferred<KioskClockActionResponse>();
    const anaSuccess = deferred<KioskClockActionResponse>();
    vi.spyOn(kioskApi, 'clockIn')
      .mockReturnValueOnce(anaFailure.promise)
      .mockReturnValueOnce(anaSuccess.promise);

    await signIn('W101', 'Ana C.');
    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await signIn('W102', 'Ben S.');

    anaFailure.reject(new KioskApiError('Your kiosk session is no longer active. Sign in again.', 401, 'kiosk_session_unauthorized'));
    await Promise.resolve();
    await waitFor(() => {
      expect(screen.getByText('Ben S.')).toBeTruthy();
    });
    expect(screen.queryByRole('alert')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    fireEvent.click(screen.getByRole('button', { name: 'Clear screen' }));
    await waitFor(() => {
      expect(screen.queryByText('Ben S.')).toBeNull();
    });
    anaSuccess.resolve(fixtureClockIn);
    await Promise.resolve();
    await waitFor(() => {
      expect(screen.getByLabelText('Worker code')).toBeTruthy();
    });
    expect(screen.queryByText(/Clocked in at/)).toBeNull();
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
      .mockResolvedValueOnce(fixtureClockIn);

    await signIn('W101', 'Ana C.');
    fireEvent.change(screen.getByLabelText('Work category'), { target: { value: '42' } });
    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => {
      expect(screen.getByRole('alert').textContent).toContain('Network request failed');
    });
    expect((screen.getByLabelText('Work category') as HTMLSelectElement).disabled).toBe(true);

    fireEvent.change(screen.getByLabelText('Work category'), { target: { value: '41' } });
    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => {
      expect(clockIn).toHaveBeenCalledTimes(2);
    });
    const [, firstSession, firstParams] = clockIn.mock.calls[0];
    const [, retrySession, retryParams] = clockIn.mock.calls[1];
    expect(firstSession).toBe('kiosk_ses_ana');
    expect(retrySession).toBe('kiosk_ses_ana');
    expect(retryParams).toEqual(firstParams);
    expect(firstParams).toMatchObject({ workCategoryId: '42', assignmentVersion: 3 });

    await waitFor(() => {
      expect(screen.getByRole('button', { name: 'Clock in' })).toBeTruthy();
    });
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await signIn('W101', 'Ana C.');
    expect((screen.getByLabelText('Work category') as HTMLSelectElement).disabled).toBe(false);
    fireEvent.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => {
      expect(clockIn).toHaveBeenCalledTimes(3);
    });
    const [, freshSession, freshParams] = clockIn.mock.calls[2];
    expect(freshSession).toBe('kiosk_ses_ana_2');
    expect(freshParams.actionKey).not.toBe(firstParams.actionKey);
    expect(freshParams.workCategoryId).toBe('41');
  });
});
