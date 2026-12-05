// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from './kiosk';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, kioskApi, KioskApiError } from './kiosk-api';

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
});
