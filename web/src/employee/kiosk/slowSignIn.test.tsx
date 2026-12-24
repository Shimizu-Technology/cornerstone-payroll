// @vitest-environment jsdom
// A slow network at the shared time clock: a PIN check that takes longer than
// 10 s keeps the PIN and says "Still checking" instead of clearing the keypad.
// Fictional people only.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, KIOSK_SIGN_IN_TIMEOUT_MS, kioskApi, type KioskSessionResponse } from '../kiosk-api';
import { INPUT_LOCK_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T09:00:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};

const SESSION: KioskSessionResponse = {
  session_token: 'ses-kai',
  expires_at: '2026-12-07T09:02:00+10:00',
  ttl_seconds: 120,
  timezone: TZ,
  server_now: NOW,
  local_date: '2026-12-07',
  site: { id: '5', name: 'Kitchen Main', timezone: TZ },
  worker: {
    display_name: 'Kai R.', status: 'clocked_out', active_shift: null, active_break: null, last_action_problem: null,
    assignment_version: 3, allowed_work_categories: [], break_types: ['paid_rest'],
  },
  session_max_expires_at: '2026-12-07T09:15:00+10:00',
  commit_grant: { token: 'grant-kai', expires_at: '2026-12-07T09:20:00+10:00' },
};

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

/** /kiosk/sessions answers after `delayMs`, through the real request code and its timeout. */
function slowSessions(delayMs: number): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>((_input, init) => new Promise<Response>((resolve, reject) => {
    const timer = setTimeout(() => resolve(Response.json(SESSION)), delayMs);
    init?.signal?.addEventListener('abort', () => {
      clearTimeout(timer);
      reject(new DOMException('The operation was aborted.', 'AbortError'));
    });
  }));
}

async function typePinAndContinue() {
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
    identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest'], lock: { state: 'open' },
    renew_by: device.expires_at, phone_clock_allowed: true,
  });
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  render(<KioskScreen />);
  await flush();
  for (const digit of '246813') {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
}

const screenKind = () => document.querySelector('main')?.getAttribute('data-kiosk-screen');

beforeEach(() => {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.clear();
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  window.localStorage.clear();
});

describe('a slow PIN sign-in', () => {
  it('keeps checking past 10 s, says so, and signs the worker in when the answer comes', async () => {
    vi.stubGlobal('fetch', slowSessions(18_000));
    await typePinAndContinue();

    await flush(12_000);
    expect(screen.getByText('Still checking. This is taking longer than usual.')).toBeTruthy();
    expect(screen.queryByText("Can't connect right now.")).toBeNull();
    expect(screen.getByRole('button', { name: /Checking/ })).toBeTruthy();

    await flush(7_000);
    expect(screenKind()).toBe('worker');
    expect(screen.getByText(/Kai R\./)).toBeTruthy();
  });

  it('still gives up when there is no answer at all', async () => {
    vi.stubGlobal('fetch', slowSessions(KIOSK_SIGN_IN_TIMEOUT_MS * 2));
    await typePinAndContinue();

    await flush(KIOSK_SIGN_IN_TIMEOUT_MS + 500);
    expect(screen.getByText("Can't connect right now.")).toBeTruthy();
    expect(screenKind()).not.toBe('worker');
  });
});
