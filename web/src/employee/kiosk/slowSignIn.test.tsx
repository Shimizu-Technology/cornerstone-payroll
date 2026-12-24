// @vitest-environment jsdom
// A slow network at the shared time clock: a PIN check that takes longer than
// 10 s keeps the PIN and says "Still checking" instead of clearing the keypad.
// Fictional people only.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, KIOSK_SIGN_IN_TIMEOUT_MS, kioskApi, KioskNetworkError, type KioskSessionResponse, type KioskStatusResponse } from '../kiosk-api';
import { HEARTBEAT_MS, HEARTBEAT_RETRY_MS } from './useKioskController';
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

const STATUS = {
  device, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
  identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest'], lock: { state: 'open' },
  renew_by: device.expires_at, phone_clock_allowed: true,
} as unknown as KioskStatusResponse;

async function bootKiosk() {
  if (!vi.isMockFunction(kioskApi.status)) vi.spyOn(kioskApi, 'status').mockResolvedValue(STATUS);
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  render(<KioskScreen />);
  await flush();
}

async function typePinAndContinue(boot = true) {
  if (boot) await bootKiosk();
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

    await flush(KIOSK_SIGN_IN_TIMEOUT_MS - 2_000);
    expect(document.querySelectorAll('[data-dot="on"]')).toHaveLength(6);
    await flush(2_500);
    expect(screen.getByText("Can't connect right now.")).toBeTruthy();
    expect(screenKind()).not.toBe('worker');
    // The PIN wasn't checked, so the keypad starts fresh.
    expect(document.querySelectorAll('[data-dot="on"]')).toHaveLength(0);
  });

  it('keeps the sign-in when a heartbeat retry already on its way fails during it', async () => {
    let failRetry: (error: unknown) => void = () => undefined;
    let calls = 0;
    vi.spyOn(kioskApi, 'status').mockImplementation(() => {
      calls += 1;
      if (calls === 1) return Promise.resolve(STATUS);
      if (calls === 2) return Promise.reject(new KioskNetworkError('Network request failed', false));
      return new Promise((_resolve, reject) => { failRetry = reject; });
    });
    vi.stubGlobal('fetch', slowSessions(15_000));
    await bootKiosk();
    await flush(HEARTBEAT_MS + 100); // first heartbeat fails
    await flush(HEARTBEAT_RETRY_MS + 100); // the retry leaves and hangs
    expect(calls).toBe(3);

    await typePinAndContinue(false);
    await flush(1_000);
    await act(async () => { failRetry(new KioskNetworkError('The operation was aborted.', true)); });
    await flush(1_000);
    expect(screenKind()).not.toBe('stop');
    expect(screen.getByRole('button', { name: /Checking/ })).toBeTruthy();

    await flush(14_000);
    expect(screenKind()).toBe('worker');
  });
});
