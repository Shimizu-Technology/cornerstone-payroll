// @vitest-environment jsdom
// "Send me my pay stub" at the shared time clock (#880): a quiet button in band B's empty left
// half, a request for the office, and an answer in the notice slot that names no date or amount.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, kioskApi, KioskApiError, KioskNetworkError, type KioskSessionResponse, type KioskWorker } from '../kiosk-api';
import { INPUT_LOCK_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T09:00:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};

function session(worker: Partial<KioskWorker> = {}): KioskSessionResponse {
  return {
    session_token: 'ses-kai',
    expires_at: '2026-12-07T09:02:00+10:00',
    ttl_seconds: 120,
    timezone: TZ,
    server_now: NOW,
    local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      display_name: 'Kai R.', status: 'clocked_out', active_shift: null, active_break: null, last_action_problem: null,
      assignment_version: 3, allowed_work_categories: [], break_types: ['paid_rest'], pay_stub_requests: true, ...worker,
    },
    session_max_expires_at: '2026-12-07T09:15:00+10:00',
    commit_grant: { token: 'grant-kai', expires_at: '2026-12-07T09:20:00+10:00' },
  };
}

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

async function boot(res: KioskSessionResponse) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
    identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest'], lock: { state: 'open' },
    renew_by: device.expires_at, phone_clock_allowed: true,
  });
  vi.spyOn(kioskApi, 'startSession').mockResolvedValueOnce(res);
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  render(<KioskScreen />);
  await flush();
  for (const digit of '246813') {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
  await flush(INPUT_LOCK_MS);
}

const payStubButton = () => screen.queryByRole('button', { name: /Pay stub/ });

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

describe('pay stub request (#880)', () => {
  it('sits in band B beside Exit and answers in the notice slot without moving or naming pay', async () => {
    await boot(session());
    const request = vi.spyOn(kioskApi, 'requestStatement').mockResolvedValue({ status: 'requested', message: 'Your request was sent to the office.' });
    const button = payStubButton();
    expect(button).toBeTruthy();
    expect(button?.closest('[data-band]')?.getAttribute('data-band')).toBe('B');
    const before = button?.parentElement;

    fireEvent.click(button!);
    await flush();
    expect(request).toHaveBeenCalledWith('dev-1', 'ses-kai');
    const notice = document.querySelector('[data-kiosk-notice]');
    expect(notice?.textContent).toContain('Your request was sent to the office.');
    expect(notice?.textContent).not.toMatch(/\$|\d{4}-\d{2}|@/);
    // What is sent, where it goes and when, without the address itself (round 1, N1 and N2).
    expect(notice?.textContent).toContain('a link to your latest pay stub');
    expect(notice?.textContent).toContain('the email they have for you');
    expect(notice?.textContent).toContain('not right away');
    expect(notice?.textContent).toContain('No email? Ask the office.');
    // The same button in the same slot: a second tap lands on it, and the screen is still the worker's.
    expect(payStubButton()?.parentElement).toBe(before);
    expect(document.querySelector('main')?.getAttribute('data-kiosk-screen')).toBe('worker');

    request.mockResolvedValueOnce({ status: 'already_requested', message: 'You already asked.' });
    fireEvent.click(payStubButton()!);
    await flush();
    expect(document.querySelector('[data-kiosk-notice]')?.textContent).toContain('You already asked.');
  });

  it('does not claim the request failed when the connection dropped before an answer', async () => {
    await boot(session());
    vi.spyOn(kioskApi, 'requestStatement').mockRejectedValue(new KioskNetworkError('Network request failed', false));
    fireEvent.click(payStubButton()!);
    await flush();
    const notice = document.querySelector('[data-kiosk-notice]')?.textContent ?? '';
    expect(notice).toContain("We aren't sure your request went through.");
    expect(notice).toContain('Try again, or ask the office.');
    expect(notice).not.toContain('did not go through');
    // Retry stays available.
    expect(payStubButton()?.hasAttribute('disabled')).toBe(false);
  });

  it('says so when the daily limit is reached, and is absent where the company has it off', async () => {
    await boot(session());
    vi.spyOn(kioskApi, 'requestStatement').mockRejectedValue(new KioskApiError('Limited', 429, 'statement_send_limited'));
    fireEvent.click(payStubButton()!);
    await flush();
    const limited = document.querySelector('[data-kiosk-notice]')?.textContent ?? '';
    expect(limited).toContain('You asked a lot today.');
    // A refused request is not followed up by the office.
    expect(limited).not.toMatch(/follow up/i);
    expect(limited).toContain('Ask the office');
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();

    await boot(session({ pay_stub_requests: false }));
    expect(payStubButton()).toBeNull();
  });
});
