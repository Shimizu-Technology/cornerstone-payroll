// @vitest-environment jsdom
// #879: the cutoff notice on the kiosk worker screen. It shows with the session, never stands
// between the worker and a punch, and acknowledging keeps the row's place.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, kioskApi, type KioskCutoffNotice, type KioskSessionResponse } from '../kiosk-api';
import { INPUT_LOCK_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-17T09:00:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};
const NOTICE: KioskCutoffNotice = {
  notice_id: '143.0.1797490800', stage: '24h', cutoff_at: '2026-12-17T17:00:00+10:00', time_zone: TZ,
  period: { start_date: '2026-12-01', end_date: '2026-12-15' }, acknowledged: false,
};

function session(notice: KioskCutoffNotice | null = NOTICE): KioskSessionResponse {
  return {
    session_token: 'ses-luis', expires_at: '2026-12-17T09:02:00+10:00', ttl_seconds: 120, timezone: TZ, server_now: NOW,
    local_date: '2026-12-17', site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      id: 'w-luis', display_name: 'Luis R.', status: 'clocked_out', active_shift: null, active_break: null, last_action_problem: null,
      assignment_version: 3, allowed_work_categories: [{ id: '41', name: 'Line cook', code: 'LC' }], break_types: ['paid_rest'],
    },
    session_max_expires_at: '2026-12-17T09:15:00+10:00',
    commit_grant: { token: 'grant-luis', expires_at: '2026-12-17T09:20:00+10:00' },
    ...(notice ? { cutoff_notice: notice } : {}),
  };
}

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

async function tap(name: string | RegExp) {
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name }));
  await flush();
}

async function bootAndSignIn(res: KioskSessionResponse) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device, timezone: TZ, server_now: NOW, local_date: '2026-12-17',
    identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest'], lock: { state: 'open' },
    renew_by: device.expires_at, phone_clock_allowed: true,
  });
  vi.spyOn(kioskApi, 'startSession').mockResolvedValueOnce(res);
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  vi.spyOn(kioskApi, 'sendIntent').mockResolvedValue({});
  render(<KioskScreen />);
  await flush();
  for (const digit of '246813') {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
  await tap('Continue');
}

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

describe('kiosk cutoff notice (#879)', () => {
  it('shows the notice beside the actions and keeps Clock in usable before it is acknowledged', async () => {
    const ack = vi.spyOn(kioskApi, 'acknowledgeCutoffNotice');
    await bootAndSignIn(session());
    expect(screen.getByText('Time for Dec 1–15 locks Thu, Dec 17, 5:00 PM.')).toBeTruthy();
    expect(document.querySelector('[data-kiosk-zone="info"] [data-kiosk-cutoff="24h"]')).toBeTruthy();
    const clockIn = screen.getByRole('button', { name: 'Clock in, Working as Line cook' }) as HTMLButtonElement;
    expect(clockIn.disabled).toBe(false);
    expect(ack).not.toHaveBeenCalled();
  });

  it('acknowledges with the session and swaps the button for a same-row confirmation', async () => {
    const ack = vi.spyOn(kioskApi, 'acknowledgeCutoffNotice').mockResolvedValue({ cutoff_notice: { ...NOTICE, acknowledged: true } });
    await bootAndSignIn(session());
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await flush();
    expect(ack).toHaveBeenCalledWith('dev-1', 'ses-luis', NOTICE);
    expect(screen.getByText('Thanks. You saw this.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Got it' })).toBeNull();
  });

  it('keeps the button after a failed acknowledgment and shows nothing for an already acknowledged or absent notice', async () => {
    vi.spyOn(kioskApi, 'acknowledgeCutoffNotice').mockRejectedValue(new Error('offline'));
    await bootAndSignIn(session());
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await flush();
    expect(screen.getByRole('button', { name: 'Got it' })).toBeTruthy();
    cleanup();
    vi.useRealTimers();

    await bootAndSignIn(session({ ...NOTICE, stage: '4h', acknowledged: true }));
    expect(screen.getByText('Time for Dec 1–15 locks soon, Thu, Dec 17, 5:00 PM.')).toBeTruthy();
    expect(screen.getByText('Thanks. You saw this.')).toBeTruthy();
    cleanup();
    vi.useRealTimers();

    await bootAndSignIn(session(null));
    expect(document.querySelector('[data-kiosk-cutoff]')).toBeNull();
  });
});
