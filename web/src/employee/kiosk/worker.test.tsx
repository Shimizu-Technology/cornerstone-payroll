// @vitest-environment jsdom
// W2 component tests (kiosk spec 11.2): the worker screen, the countdown, Still here,
// delivery, the checks and the tap-safety matrix, through the real KioskScreen.
import { act, cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { KioskScreen } from '../kiosk';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  type KioskBreakEndResponse,
  type KioskClockActionResponse,
  type KioskSessionResponse,
  type KioskShiftSummary,
  type KioskWorker,
} from '../kiosk-api';
import { buildNextSession, buildSession, commitIsLate, lastActionNotice, NEXT_SESSION_MAX_MS } from './useKioskController';
import { INPUT_LOCK_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T09:00:00+10:00';

const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};

const CATS = [
  { id: '41', name: 'Line cook', code: 'LC' },
  { id: '42', name: 'Prep', code: 'PR' },
  { id: '43', name: 'Dish', code: 'DS' },
];

function shift(clockedInAt: string, over: Partial<KioskShiftSummary> = {}): KioskShiftSummary {
  return {
    id: '201', status: 'working', timezone: TZ, clocked_in_at: clockedInAt, clocked_out_at: null,
    clock_in_work_date: clockedInAt.slice(0, 10), clock_out_work_date: null, workweek_started_on: '2026-12-06',
    crosses_midnight: false, worked_seconds: null, open_check: { state: 'ok' }, ...over,
  };
}

function session(worker: Partial<KioskWorker> = {}, extra: Partial<KioskSessionResponse> = {}): KioskSessionResponse {
  return {
    session_token: 'ses-luis',
    expires_at: '2026-12-07T09:02:00+10:00',
    ttl_seconds: 120,
    timezone: TZ,
    server_now: NOW,
    local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      id: 'w-luis',
      display_name: 'Luis R.',
      status: 'clocked_out',
      active_shift: null,
      active_break: null,
      last_action_problem: null,
      assignment_version: 3,
      allowed_work_categories: CATS,
      break_types: ['paid_rest', 'unpaid_meal'],
      // These journeys were written with the after-lunch question on (W-B1 makes it opt-in).
      meal_relief_question: true,
      ...worker,
    },
    session_max_expires_at: '2026-12-07T09:15:00+10:00',
    commit_grant: { token: 'grant-luis', expires_at: '2026-12-07T09:20:00+10:00' },
    ...extra,
  };
}

const working = (clockedInAt = '2026-12-07T05:00:00+10:00', over: Partial<KioskShiftSummary> = {}): Partial<KioskWorker> => ({
  status: 'working', active_shift: shift(clockedInAt, over),
});

function clockInResult(over: Partial<KioskClockActionResponse> = {}): KioskClockActionResponse {
  return {
    action: 'clock_in', action_key: 'k', saved: true, status: 'working', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
    punch: { id: '101', punch_type: 'clock_in', capture_channel: 'kiosk', occurred_at: '2026-12-07T09:00:07+10:00', work_date: '2026-12-07', timezone: TZ },
    shift: shift('2026-12-07T09:00:07+10:00'),
    ...over,
  };
}

function clockOutResult(over: Partial<KioskClockActionResponse> = {}): KioskClockActionResponse {
  return {
    action: 'clock_out', action_key: 'k', saved: true, status: 'completed', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
    punch: { id: '102', punch_type: 'clock_out', capture_channel: 'kiosk', occurred_at: '2026-12-07T09:00:07+10:00', work_date: '2026-12-07', timezone: TZ },
    shift: shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: '2026-12-07T09:00:07+10:00', worked_seconds: 14_400 }),
    ...over,
  };
}

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

function typeSpaced(digits: string) {
  for (const digit of digits) {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
}

/** Waits out the forward lock, then clicks (the keyboard and assistive-technology path). */
async function tap(name: string | RegExp) {
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name }));
  await flush();
}

const heading = (name: string | RegExp) => screen.queryByRole('heading', { name });
const greeting = () => heading('Hi, Luis R.');

type Api = typeof kioskApi;
let api: { [K in 'status' | 'startSession' | 'endSession' | 'extendSession' | 'sendIntent' | 'cancelIntent' | 'reportFailed' | 'clockIn' | 'clockOut' | 'startBreak' | 'endBreak' | 'reportLeaving' as Short<K>]: MockInstance<Api[K]> };
type Short<K extends string> = K extends 'startSession' ? 'start' : K extends 'endSession' ? 'end' : K extends 'extendSession' ? 'extend'
  : K extends 'sendIntent' ? 'intent' : K extends 'cancelIntent' ? 'cancel' : K extends 'reportFailed' ? 'failed' : K extends 'reportLeaving' ? 'leaving' : K;

const punches = () => api.clockIn.mock.calls.length + api.clockOut.mock.calls.length + api.startBreak.mock.calls.length
  + api.endBreak.mock.calls.length + api.leaving.mock.calls.length;

async function boot() {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  api = {
    status: vi.spyOn(kioskApi, 'status').mockResolvedValue({
      device, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
      identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest', 'unpaid_meal'], lock: { state: 'open' },
      renew_by: device.expires_at, phone_clock_allowed: true,
    }),
    start: vi.spyOn(kioskApi, 'startSession'),
    end: vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true }),
    extend: vi.spyOn(kioskApi, 'extendSession'),
    intent: vi.spyOn(kioskApi, 'sendIntent').mockResolvedValue({}),
    cancel: vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({}),
    failed: vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({}),
    clockIn: vi.spyOn(kioskApi, 'clockIn').mockResolvedValue(clockInResult()),
    clockOut: vi.spyOn(kioskApi, 'clockOut').mockResolvedValue(clockOutResult()),
    startBreak: vi.spyOn(kioskApi, 'startBreak'),
    endBreak: vi.spyOn(kioskApi, 'endBreak'),
    leaving: vi.spyOn(kioskApi, 'reportLeaving'),
  };
  render(<KioskScreen />);
  await flush();
}

async function signIn(res: KioskSessionResponse = session()) {
  api.start.mockResolvedValueOnce(res);
  typeSpaced('246813');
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

describe('worker screen (4.5 to 4.7)', () => {
  it('greets the worker, shows the status chip and the job tiles, paged 6 per page with a stable height', async () => {
    await boot();
    const many = Array.from({ length: 8 }, (_, i) => ({ id: String(50 + i), name: `Job ${i + 1}`, code: null }));
    await signIn(session({ allowed_work_categories: many }));
    expect(greeting()).toBeTruthy();
    expect(screen.getByText("You're clocked out")).toBeTruthy();
    expect(screen.getByText('Tap your job to clock in')).toBeTruthy();
    expect(document.querySelectorAll('[data-kiosk-tile]')).toHaveLength(6);
    expect(screen.getByText('Page 1 of 2')).toBeTruthy();
    await tap('More jobs');
    expect(document.querySelectorAll('[data-kiosk-tile]')).toHaveLength(2);
    // The short last page keeps the full page's height, so the pager and Exit stay put.
    expect(document.querySelectorAll('.k-tile-fill')).toHaveLength(4);
    // Previous jobs sits where More jobs was, in the right half (the pager alternates, 4.22).
    expect(document.querySelector('.k-pager')?.children[1]?.getAttribute('data-kiosk-page')).toBe('prev');
    await tap('Previous jobs');
    expect(screen.getByText('Page 1 of 2')).toBeTruthy();
  });

  it('auto-selects one category and shows it; working shows Clock out and Start break with the start day for an overnight shift', async () => {
    await boot();
    await signIn(session({ allowed_work_categories: [CATS[0]] }));
    expect(screen.getByRole('button', { name: 'Clock in, Working as Line cook' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: "This isn't me. Clear the screen." }));
    await flush();
    // A normal overnight shift names the day it started, with no "yesterday" and no warning (4.5).
    await signIn(session(working('2026-12-06T22:00:00+10:00')));
    expect(screen.getByText("You're clocked in")).toBeTruthy();
    expect(screen.getByText('since Sunday 10:00 PM · 11:00:00')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Short break, 15 min · Paid' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Lunch, Unpaid if off duty the whole time' })).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/yesterday/i);
  });

  it('a phone-started break offers Back to work and Go home, never plain Clock out (11.2 #8)', async () => {
    await boot();
    await signIn(session({
      ...working(),
      status: 'on_break',
      active_break: { id: '88', break_type: 'on_duty_meal', started_at: '2026-12-07T08:40:00+10:00', open_check: { state: 'ok' } },
    }));
    expect(screen.getByText("You're on an on-duty meal")).toBeTruthy();
    expect(screen.getByText('since 8:40 AM · 0:20:00')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Back to work, End my break' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Go home, End my break and clock out' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Clock out' })).toBeNull();
  });

  it('Go home sends one request with clock_out: true and success shows both lines (11.2 #9)', async () => {
    await boot();
    const result: KioskBreakEndResponse = {
      action: 'break_end_clock_out', action_key: 'k', saved: true, status: 'completed', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
      break: { id: '88', break_type: 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', ended_at: '2026-12-07T09:00:07+10:00', duration_seconds: 607, paid: true },
      shift: shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: '2026-12-07T09:00:07+10:00', worked_seconds: 14_407 }),
    };
    api.endBreak.mockResolvedValue(result);
    await signIn(session({
      ...working(), status: 'on_break',
      active_break: { id: '88', break_type: 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', open_check: { state: 'ok' } },
    }));
    await tap('Go home, End my break and clock out');
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ clockOut: true, breakId: '88', shiftId: '201' });
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.getByText('Luis R. · Paid time this shift: 4 h 0 min')).toBeTruthy();
    expect(screen.getByText('Short break: 10 min · paid')).toBeTruthy();
  });

  it('one allowed break type renders that break button and saves immediately on tap (11.2 #6)', async () => {
    await boot();
    api.startBreak.mockResolvedValue({
      action: 'break_start', action_key: 'k', saved: true, status: 'on_break', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
      break: { id: '90', break_type: 'paid_rest', started_at: '2026-12-07T09:00:07+10:00' }, shift: shift('2026-12-07T05:00:00+10:00'),
    });
    await signIn(session({ ...working(), break_types: ['paid_rest'] }));
    await tap('Short break, 15 min · Paid');
    expect(api.startBreak.mock.calls[0][2]).toMatchObject({ breakType: 'paid_rest', shiftId: '201' });
    expect(heading('Your break started')).toBeTruthy();
  });
});

describe('immediate tap-time save and audited Undo (Item 5)', () => {
  it('saves immediately at tap time without pre-save delay, keeps session open for the 12 s Undo, and closes on timeout', async () => {
    await boot();
    await signIn(session({ allowed_work_categories: [] }));
    await tap('Clock in');
    expect(api.clockIn).toHaveBeenCalledTimes(1);
    expect(heading("You're clocked in")).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    // Open as long as Undo is offered: 12 s from the saved punch (round 1, N2).
    expect(screen.getByText('This screen closes in 12 seconds')).toBeTruthy();
    expect(api.end).not.toHaveBeenCalled();
    await flush(11_900);
    expect(heading("You're clocked in")).toBeTruthy();
    await flush(100);
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
  });

  it('ends the server session when Undo closes, even while taps keep the success screen up (review 1, 4)', async () => {
    await boot();
    await signIn(session({ allowed_work_categories: [] }));
    await tap('Clock in');
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    // A tap on the screen restarts its window, so it outlasts the Undo offer.
    await flush(11_000);
    fireEvent.pointerDown(screen.getByText("You're clocked in"));
    await flush(999);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    expect(api.end).not.toHaveBeenCalled();
    await flush(1);
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    expect(heading("You're clocked in")).toBeTruthy();
    expect(api.end).toHaveBeenCalledTimes(1);
    expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
    // Done (or the auto-return) has nothing left to end.
    fireEvent.click(screen.getByRole('button', { name: 'Done' }));
    await flush();
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(api.end).toHaveBeenCalledTimes(1);
  });

  it('tapping Undo reverses the just-saved punch via undoAction and restores the worker screen', async () => {
    await boot();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockResolvedValue({
      undone: true,
      undone_action: 'clock_out',
      original_action_key: 'k',
      server_now: NOW,
      worker: {
        status: 'working',
        active_shift: shift('2026-12-07T05:00:00+10:00'),
        active_break: null,
        assignment_version: 3,
        allowed_work_categories: CATS,
        break_types: ['paid_rest', 'unpaid_meal'],
      },
    });
    await signIn(session(working()));
    await tap('Clock out');
    expect(api.clockOut).toHaveBeenCalledTimes(1);
    const key = api.clockOut.mock.calls[0][2].actionKey;
    expect(heading("You're clocked out")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(undoSpy).toHaveBeenCalledWith('dev-1', 'ses-luis', { actionKey: key });
    expect(greeting()).toBeTruthy();
    expect(screen.getByText('Undone. Your clock-out was taken back.')).toBeTruthy();
    expect(screen.getByText("You're still clocked in.")).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeTruthy();
  });

  it('offers no Undo after an automatic approval ended the undo window', async () => {
    await boot();
    api.clockOut.mockResolvedValue(clockOutResult({ undo_available: false }));
    await signIn(session(working()));
    await tap('Clock out');
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });

  it('shows a clear alert if Undo expires on the server', async () => {
    await boot();
    vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('expired', 409, 'undo_window_expired'));
    await signIn(session(working()));
    await tap('Clock out');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(screen.getByRole('alert').textContent).toContain('Too late to undo here');
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });

  it('a tap with under 60 s left extends in the background, and the save goes at once without waiting for it (4.10, 7.1)', async () => {
    await boot();
    let finishExtend!: () => void;
    api.extend.mockImplementation(() => new Promise((resolve) => {
      finishExtend = () => resolve({ expires_at: '2026-12-07T09:02:10+10:00', server_now: '2026-12-07T09:00:10+10:00', ttl_seconds: 120, session_max_expires_at: '2026-12-07T09:15:00+10:00' });
    }));
    await signIn(session(working(), { expires_at: '2026-12-07T09:00:55+10:00' }));
    await flush(INPUT_LOCK_MS);
    fireEvent.pointerDown(screen.getByRole('button', { name: 'Clock out' }));
    expect(api.extend).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Clock out' }));
    expect(api.clockOut).toHaveBeenCalledTimes(1);
    await flush();
    expect(heading("You're clocked out")).toBeTruthy();
    finishExtend();
    await flush();
    expect(api.clockOut).toHaveBeenCalledTimes(1);
  });

  // Each tap's own setup: the session it signs in with, the button, and the punch it sends.
  const intentTaps: { name: string; kind: string; worker: Partial<KioskWorker>; prep?: () => void; taps: (string | RegExp)[]; sent: () => MockInstance }[] = [
    { name: 'clock in', kind: 'clock_in', worker: {}, taps: ['Line cook, Clock in'], sent: () => api.clockIn },
    { name: 'clock out', kind: 'clock_out', worker: working(), taps: ['Clock out'], sent: () => api.clockOut },
    { name: 'start a rest break', kind: 'break_start', worker: working(), taps: [/^Short break/], sent: () => api.startBreak },
    {
      name: 'back to work', kind: 'break_end',
      worker: { ...working(), status: 'on_break', active_break: { id: '88', break_type: 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', open_check: { state: 'ok' } } },
      taps: [/^Back to work/], sent: () => api.endBreak,
    },
    {
      name: 'go home from a break', kind: 'break_end_clock_out',
      worker: { ...working(), status: 'on_break', active_break: { id: '88', break_type: 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', open_check: { state: 'ok' } } },
      taps: [/^Go home/], sent: () => api.endBreak,
    },
    {
      name: 'forgot to clock out', kind: 'clock_out',
      worker: working('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_480, occurrence: null } }),
      taps: ['No, I forgot to clock out'], sent: () => api.clockOut,
    },
  ];
  for (const c of intentTaps) {
    it(`${c.name}: the tap sends its intent notice with the punch's own key, before the punch`, async () => {
      await boot();
      api.startBreak.mockResolvedValue({
        action: 'break_start', action_key: 'k', saved: true, status: 'on_break', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
        break: { id: '90', break_type: 'paid_rest', started_at: '2026-12-07T09:00:07+10:00' }, shift: shift('2026-12-07T05:00:00+10:00'),
      });
      api.endBreak.mockResolvedValue({
        action: c.kind === 'break_end' ? 'break_end' : 'break_end_clock_out', action_key: 'k', saved: true,
        status: c.kind === 'break_end' ? 'working' : 'completed', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
        break: { id: '88', break_type: 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', ended_at: '2026-12-07T09:00:07+10:00', duration_seconds: 607, paid: true },
        shift: shift('2026-12-07T05:00:00+10:00'),
      });
      await signIn(session(c.worker));
      for (const name of c.taps) await tap(name);
      const sent = c.sent();
      expect(sent).toHaveBeenCalledTimes(1);
      const actionKey = (sent.mock.calls[0][2] as { actionKey: string }).actionKey;
      expect(api.intent).toHaveBeenCalledTimes(1);
      expect(api.intent).toHaveBeenCalledWith('dev-1', 'ses-luis', { actionKey, kind: c.kind, elapsedMs: 0 });
      expect(api.intent.mock.invocationCallOrder[0]).toBeLessThan(sent.mock.invocationCallOrder[0]);
    });
  }

  it('an Undo with no answer is sent again with the same key, and an answer on a resend lands', async () => {
    await boot();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction')
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockResolvedValueOnce({
        undone: true, undone_action: 'clock_out', original_action_key: 'k', server_now: NOW,
        worker: { status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: null, assignment_version: 3, allowed_work_categories: CATS },
      });
    await signIn(session(working()));
    await tap('Clock out');
    const key = api.clockOut.mock.calls[0][2].actionKey;
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(undoSpy).toHaveBeenCalledTimes(2);
    expect(undoSpy.mock.calls[1]).toEqual(['dev-1', 'ses-luis', { actionKey: key }]);
    expect(screen.getByText('Undone. Your clock-out was taken back.')).toBeTruthy();
  });

  it('an Undo still unanswered after two resends says it couldn\'t be confirmed and stops offering Undo', async () => {
    await boot();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('x', 503, 'service_unavailable'));
    await signIn(session(working()));
    await tap('Clock out');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(undoSpy).toHaveBeenCalledTimes(3);
    expect(screen.getByRole('alert').textContent).toBe("We don't know if the undo went through. Sign in again to check your status.");
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    await flush(10_000);
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(undoSpy).toHaveBeenCalledTimes(3);
  });

  it('Undo hides 12 s after the tap even while taps keep the success screen up', async () => {
    await boot();
    await signIn(session(working()));
    await tap('Clock out');
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    // Touch the screen every 4 s: each touch restarts the 5 s, so the screen outlives the Undo offer.
    for (let i = 0; i < 2; i += 1) {
      await flush(4_000);
      fireEvent.pointerDown(document.querySelector('main') as Element);
      await flush();
    }
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(3_999);
    fireEvent.pointerDown(document.querySelector('main') as Element);
    await flush();
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(1);
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Done' })).toBeTruthy();
  });
});

describe('Undo counted from the saved punch (round 1, N2)', () => {
  const undone = () => vi.spyOn(kioskApi, 'undoAction').mockResolvedValue({
    undone: true, undone_action: 'clock_out', original_action_key: 'k', server_now: NOW,
    worker: { status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: null, assignment_version: 3, allowed_work_categories: CATS },
  });
  const recordedAt = (iso: string) => clockOutResult({
    punch: { id: '102', punch_type: 'clock_out', capture_channel: 'kiosk', occurred_at: iso, work_date: '2026-12-07', timezone: TZ },
    shift: shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: iso, worked_seconds: 14_400 }),
  });

  it('keeps the success screen up while Undo shows, and an Undo tapped at the last visible moment is sent', async () => {
    await boot();
    const undoSpy = undone();
    // Recorded the moment it arrived, as the server does for a normal save: 1 s after sign-in, when Clock out is tapped.
    api.clockOut.mockResolvedValue(recordedAt('2026-12-07T09:00:01+10:00'));
    await signIn(session(working()));
    await tap('Clock out');
    // No taps: the screen outlasts its usual 10 s because Undo is still offered.
    await flush(11_999);
    expect(heading("You're clocked out")).toBeTruthy();
    const undo = screen.getByRole('button', { name: 'Undo' });
    fireEvent.click(undo);
    await flush();
    expect(undoSpy).toHaveBeenCalledTimes(1);
    expect(screen.getByText('Undone. Your clock-out was taken back.')).toBeTruthy();
  });

  it('ends Undo 12 s after the server recorded the punch, not 12 s after the answer came back', async () => {
    await boot();
    // A punch the server dated 4 s before its answer (a delivery that waited): 8 s of Undo are left.
    api.clockOut.mockResolvedValue(recordedAt('2026-12-07T08:59:57+10:00'));
    await signIn(session(working()));
    await tap('Clock out');
    await flush(7_999);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(1);
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    expect(heading("You're clocked out")).toBeTruthy();
  });

  // Review 1, point 3: on a slow network the tablet's idea of the server's time is anchored where each
  // request left, so it is never behind the server and Undo never outlasts the server's 15 s.
  const at = (msAfterNow: number) => new Date(Date.parse(NOW) + msAfterNow).toISOString();
  const slow = <T,>(value: T, ms: number) => () => new Promise<T>((resolve) => { setTimeout(() => resolve(value), ms); });

  it('closes Undo inside the server limit after a slow sign-in and a slow punch', async () => {
    await boot();
    // The server read server_now (09:00:00) when the sign-in arrived; the answer took 5 s to come back.
    api.start.mockImplementationOnce(slow(session(working()), 5_000));
    typeSpaced('246813');
    await tap('Continue');
    await flush(5_000);
    expect(greeting()).toBeTruthy();
    // Clock out reaches the server at once and is recorded then; its answer takes 4 s.
    const recorded = 5_000 + INPUT_LOCK_MS;
    api.clockOut.mockImplementationOnce(slow(recordedAt(at(recorded)), 4_000));
    await tap('Clock out');
    await flush(4_000);
    expect(heading("You're clocked out")).toBeTruthy();
    // The server takes Undo until 15 s after it recorded the punch: 11 s from this answer.
    // The tablet stops at 12 s from the record, 8 s from now, not 13 s as a reply-time anchor would give.
    await flush(7_999);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(1);
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });

  it.each([
    ['two hours behind', -2 * 3_600_000],
    ['a day ahead', 24 * 3_600_000],
  ])('ignores a tablet clock %s', async (_label, skew) => {
    // Only the wall clock is wrong; the server's time and the monotonic clock are what count.
    const realNow = Date.now.bind(Date);
    vi.spyOn(Date, 'now').mockImplementation(() => realNow() + skew);
    await boot();
    const undoSpy = undone();
    api.clockOut.mockResolvedValue(recordedAt(at(INPUT_LOCK_MS)));
    await signIn(session(working()));
    await tap('Clock out');
    await flush(11_999);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(1);
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    expect(undoSpy).not.toHaveBeenCalled();
  });

  it('counts from the recorded time when the punch was dated at the tap but answered late', async () => {
    await boot();
    await signIn(session(working()));
    // The server dates the punch at the tap, and the answer comes 6 s later: 6 s of Undo are left.
    api.clockOut.mockImplementationOnce(slow(recordedAt(at(INPUT_LOCK_MS)), 6_000));
    await tap('Clock out');
    await flush(6_000);
    expect(heading("You're clocked out")).toBeTruthy();
    await flush(5_999);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(1);
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });

  it('never offers Undo past the end of the session that has to take it', async () => {
    await boot();
    // The session ends 30 s after sign-in and can't be extended; the punch is recorded and answered 20 s after the tap.
    const ends = { expires_at: at(30_000), session_max_expires_at: at(30_000) };
    await signIn(session(working(), ends));
    const answered = INPUT_LOCK_MS + 20_000;
    api.clockOut.mockImplementationOnce(slow(recordedAt(at(answered)), 20_000));
    await tap('Clock out');
    await flush(20_000);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(30_000 - answered - INPUT_LOCK_MS - 1);
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    await flush(INPUT_LOCK_MS + 1);
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    expect(heading("You're clocked out")).toBeTruthy();
  });
});

// Review 2, point 3: a failed Undo that leaves nothing to undo ends the tablet's server session once,
// unless the server already ended it. Point 4: a success screen that slept offers no Undo after.
describe('the session after a failed Undo, and a sleep on the success screen (review 2, final review)', () => {
  it('ends the session once when Undo is refused as too late', async () => {
    await boot();
    vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('expired', 409, 'undo_window_expired'));
    await signIn(session(working()));
    await tap('Clock out');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(screen.getByRole('alert').textContent).toContain('Too late to undo here');
    expect(api.end).toHaveBeenCalledTimes(1);
    expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
    await tap('Done');
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(api.end).toHaveBeenCalledTimes(1);
  });

  it('ends the session once when Undo gets no answer', async () => {
    await boot();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new TypeError('Network request failed'));
    await signIn(session(working()));
    await tap('Clock out');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(undoSpy).toHaveBeenCalledTimes(3);
    expect(screen.getByRole('alert').textContent).toBe("We don't know if the undo went through. Sign in again to check your status.");
    expect(api.end).toHaveBeenCalledTimes(1);
    await flush(10_000);
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(api.end).toHaveBeenCalledTimes(1);
  });

  it('does not call again when the server already ended the session', async () => {
    await boot();
    vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('gone', 401, 'kiosk_session_expired'));
    await signIn(session(working()));
    await tap('Clock out');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(screen.getByRole('alert').textContent).toContain('Too late to undo here');
    await tap('Done');
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(api.end).not.toHaveBeenCalled();
  });

  it('keeps Undo after a failure it can still retry, and ends the session when Undo closes', async () => {
    await boot();
    vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('nope', 422, 'something_else'));
    await signIn(session(working()));
    await tap('Clock out');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    expect(api.end).not.toHaveBeenCalled();
    await flush(12_000);
    expect(api.end).toHaveBeenCalledTimes(1);
  });

  const setVisibility = (state: 'hidden' | 'visible') => {
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => state });
    document.dispatchEvent(new Event('visibilitychange'));
  };

  // Final review, item 1: a success screen that slept closes when the tablet wakes, so the next person
  // never sees the last worker or acts as them. The punch was saved; queued deliveries carry on.
  const sleepAndWake = () => { setVisibility('hidden'); setVisibility('visible'); };
  const statusText = () => screen.getAllByRole('status').map((el) => el.textContent).join(' | ');
  const deferred = <T,>() => {
    let resolve!: (value: T) => void;
    let reject!: (error: unknown) => void;
    const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
    return { promise, resolve, reject };
  };
  const undoneAnswer = {
    undone: true as const, undone_action: 'clock_out' as const, original_action_key: 'k', server_now: NOW,
    worker: { status: 'working' as const, active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: null, assignment_version: 3, allowed_work_categories: CATS },
  };

  it('a worker screen that slept 15 s signs out, even on a tablet whose own clock stopped; a short cover does not', async () => {
    await boot();
    const wall = vi.spyOn(Date, 'now');
    try {
      await signIn(session(working()));
      const start = 1_800_000_000_000;
      wall.mockReturnValue(start);
      setVisibility('hidden');
      wall.mockReturnValue(start + 14_000);
      setVisibility('visible');
      await flush();
      expect(screen.getByRole('button', { name: 'Clock out' })).toBeTruthy();
      expect(api.end).not.toHaveBeenCalled();

      setVisibility('hidden');
      wall.mockReturnValue(start + 14_000 + 15_000);
      setVisibility('visible');
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('Luis');
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
      expect(api.clockOut).not.toHaveBeenCalled();
    } finally {
      wall.mockRestore();
      setVisibility('visible');
    }
  });

  // The tablet sleeps for `ms` with its own clock stopped; `during` is what lands while it's hidden.
  const sleepFor = async (ms: number, during: () => void = () => undefined) => {
    const start = 1_800_000_000_000;
    const wall = vi.spyOn(Date, 'now').mockReturnValue(start);
    try {
      setVisibility('hidden');
      await act(async () => { during(); });
      wall.mockReturnValue(start + ms - 1);
      // Some browsers report hidden twice; the sleep still counts from the first.
      setVisibility('hidden');
      wall.mockReturnValue(start + ms);
      setVisibility('visible');
      await flush();
    } finally {
      wall.mockRestore();
    }
  };

  it('a punch saved while the tablet slept never shows its result to the next person', async () => {
    await boot();
    const answer = deferred<KioskClockActionResponse>();
    api.clockOut.mockReturnValue(answer.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      await sleepFor(15_000, () => answer.resolve(clockOutResult()));
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('Luis');
      expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(api.clockOut).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a punch saved during a short cover still tells its own worker', async () => {
    await boot();
    const answer = deferred<KioskClockActionResponse>();
    api.clockOut.mockReturnValue(answer.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      await sleepFor(3_000, () => answer.resolve(clockOutResult()));
      expect(heading("You're clocked out")).toBeTruthy();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a retry saved while the tablet slept on "we don\'t know" closes too', async () => {
    await boot();
    const retry = deferred<KioskClockActionResponse>();
    api.clockOut.mockRejectedValueOnce(new TypeError('Network request failed')).mockReturnValue(retry.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      await flush(5_000);
      expect(api.clockOut).toHaveBeenCalledTimes(2);
      await sleepFor(15_000, () => retry.resolve(clockOutResult()));
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('Luis');
      expect(api.end).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a punch still sending after a sleep is left to finish by itself, on the same key', async () => {
    await boot();
    const answer = deferred<KioskClockActionResponse>();
    api.clockOut.mockReturnValueOnce(answer.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      await sleepFor(15_000);
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(statusText()).toContain('The time clock keeps trying.');
      expect(api.end).toHaveBeenCalledTimes(1);
      answer.reject(new TypeError('Network request failed'));
      await flush(5_000);
      expect(api.clockOut).toHaveBeenCalledTimes(2);
      const [first, second] = api.clockOut.mock.calls;
      expect(second[2]).toMatchObject({ actionKey: first[2].actionKey, commitGrant: 'grant-luis', attended: false });
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('Luis');
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it.each([['while it slept', true], ['just after it woke', false]])('a sign-in answered %s never opens for the next person', async (_when, during) => {
    await boot();
    const answer = deferred<KioskSessionResponse>();
    api.start.mockReturnValueOnce(answer.promise);
    try {
      typeSpaced('123456');
      fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
      await flush();
      await sleepFor(15_000, () => { if (during) answer.resolve(session()); });
      if (!during) {
        expect(document.body.textContent).toContain('Please sign in again.');
        answer.resolve(session());
        await flush();
      }
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(greeting()).toBeNull();
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a punch refused after a long sleep stops saying the time clock keeps trying', async () => {
    await boot();
    const answer = deferred<KioskClockActionResponse>();
    api.clockOut.mockReturnValueOnce(answer.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      await sleepFor(15_000);
      expect(statusText()).toContain('The time clock keeps trying.');
      answer.reject(new KioskApiError('no', 409, 'not_clocked_in'));
      await flush();
      expect(statusText()).not.toContain('keeps trying');
      expect(statusText()).toContain('Sign in again to check.');
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a punch whose time ran out during the sleep never says the time clock keeps trying', async () => {
    await boot();
    api.clockOut.mockRejectedValue(new TypeError('Network request failed'));
    try {
      await signIn(session(working()));
      await tap('Clock out');
      // Hidden past the grant's 20 minutes with every timer held back, then awake.
      const fakeNow = performance.now.bind(performance);
      const mono = vi.spyOn(performance, 'now').mockImplementation(() => fakeNow() + 25 * 60_000);
      await sleepFor(25 * 60_000);
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('keeps trying');
      mono.mockRestore();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('an Undo with no answer closes after a long sleep, is not sent again, and a late answer changes nothing', async () => {
    await boot();
    const answer = deferred<typeof undoneAnswer>();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockReturnValue(answer.promise as ReturnType<typeof kioskApi.undoAction>);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
      await flush();
      await sleepFor(15_000);
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('Luis');
      expect(statusText()).toContain("We don't know if the undo went through. Sign in again to check your status.");
      answer.reject(new TypeError('Network request failed'));
      await flush();
      expect(undoSpy).toHaveBeenCalledTimes(1);
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(greeting()).toBeNull();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a sign-in that never answered before a sleep does not hold up the next person', async () => {
    await boot();
    api.start.mockReturnValueOnce(new Promise<KioskSessionResponse>(() => undefined));
    try {
      typeSpaced('123456');
      fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
      await flush();
      await sleepFor(15_000);
      await signIn(session({ display_name: 'Mia T.' }));
      expect(heading('Hi, Mia T.')).toBeTruthy();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('(c) a success screen that slept goes to idle: no name, no Undo, the session ended once', async () => {
    await boot();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction');
    try {
      await signIn();
      await tap('Line cook, Clock in');
      expect(screen.getByText('Luis R. · Line cook · Kitchen Main')).toBeTruthy();
      // The tablet sleeps with its clock stopped: on waking it still reads 2 s after the punch.
      await flush(2_000);
      sleepAndWake();
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(document.body.textContent).not.toContain('Luis');
      expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
      await flush(60_000);
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(undoSpy).not.toHaveBeenCalled();
      expect(api.clockIn).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('(a) a forgotten clock-out\'s "Clock in for a new shift" is gone after a sleep, and its fresh session is ended', async () => {
    await boot();
    api.clockOut.mockResolvedValue(clockOutResult({
      next_session: {
        token: 'ses-new', expires_at: '2026-12-07T09:02:07+10:00', session_max_expires_at: '2026-12-07T09:15:07+10:00',
        commit_grant: { token: 'grant-new', expires_at: '2026-12-07T09:20:07+10:00' },
      },
    }));
    try {
      await signIn(session(working('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_480, occurrence: null } })));
      await tap('No, I forgot to clock out');
      expect(screen.getByRole('button', { name: 'Clock in for a new shift' })).toBeTruthy();
      sleepAndWake();
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Clock in for a new shift' })).toBeNull();
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-new');
      expect(api.clockIn).not.toHaveBeenCalled();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('an Undo refusal on screen is said again on idle after a short flip, and the session isn\'t ended twice', async () => {
    await boot();
    vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('expired', 409, 'undo_window_expired'));
    try {
      await signIn(session(working()));
      await tap('Clock out');
      fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
      await flush();
      expect(screen.getByRole('alert').textContent).toContain('Too late to undo here');
      expect(api.end).toHaveBeenCalledTimes(1);
      sleepAndWake();
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(statusText()).toContain('Too late to undo here. Tell your manager so they can fix it in Payroll.');
      expect(api.end).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('an Undo sent before a sleep settles, then idle says it was undone', async () => {
    await boot();
    const answer = deferred<typeof undoneAnswer>();
    vi.spyOn(kioskApi, 'undoAction').mockReturnValue(answer.promise as ReturnType<typeof kioskApi.undoAction>);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
      await flush();
      sleepAndWake();
      await flush();
      answer.resolve(undoneAnswer);
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(greeting()).toBeNull();
      expect(statusText()).toContain('Undone. Your clock-out was taken back.');
      expect(api.end).toHaveBeenCalledTimes(1);
      expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('an Undo refused after a sleep never comes back: idle says it is too late', async () => {
    await boot();
    const answer = deferred<never>();
    // A refusal that would normally keep Undo up for another try.
    vi.spyOn(kioskApi, 'undoAction').mockReturnValue(answer.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
      await flush();
      sleepAndWake();
      answer.reject(new KioskApiError('nope', 422, 'something_else'));
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
      expect(statusText()).toContain('Too late to undo here.');
      expect(api.end).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('an Undo with no answer after a sleep says so on idle', async () => {
    await boot();
    const first = deferred<never>();
    const undoSpy = vi.spyOn(kioskApi, 'undoAction')
      .mockReturnValueOnce(first.promise)
      .mockRejectedValue(new TypeError('Network request failed'));
    try {
      await signIn(session(working()));
      await tap('Clock out');
      fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
      await flush();
      sleepAndWake();
      first.reject(new TypeError('Network request failed'));
      await flush();
      expect(undoSpy).toHaveBeenCalledTimes(3);
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(statusText()).toContain("We don't know if the undo went through. Sign in again to check your status.");
      expect(api.end).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('an Undo the server refused because it had ended the session goes to idle without ending it again', async () => {
    await boot();
    const answer = deferred<never>();
    vi.spyOn(kioskApi, 'undoAction').mockReturnValue(answer.promise);
    try {
      await signIn(session(working()));
      await tap('Clock out');
      fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
      await flush();
      sleepAndWake();
      answer.reject(new KioskApiError('gone', 401, 'kiosk_session_expired'));
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(api.end).not.toHaveBeenCalled();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a punch still waiting to send goes out when the tablet wakes on the next worker\'s success screen', async () => {
    await boot();
    api.clockIn.mockRejectedValueOnce(new TypeError('Network request failed'));
    try {
      await signIn();
      await tap('Line cook, Clock in');
      fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
      await flush();
      expect(api.clockIn).toHaveBeenCalledTimes(1);
      await signIn(session(working()));
      await tap('Clock out');
      expect(heading("You're clocked out")).toBeTruthy();
      // The tablet sleeps for 10 s with every timer frozen, then wakes.
      const fakeNow = performance.now.bind(performance);
      vi.spyOn(performance, 'now').mockImplementation(() => fakeNow() + 10_000);
      sleepAndWake();
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(api.clockIn).toHaveBeenCalledTimes(2);
      expect(api.clockIn.mock.calls[1][2]).toMatchObject({ commitGrant: 'grant-luis', attended: false });
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a wake on another screen leaves the next success screen\'s Undo alone', async () => {
    await boot();
    try {
      await signIn(session(working()));
      setVisibility('hidden');
      setVisibility('visible');
      await tap('Clock out');
      expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });
});

describe('stale shift and short shift (4.20, 4.21, 11.2 #19)', () => {
  const stale = (over: Partial<KioskWorker> = {}) => session({
    ...working('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_480, occurrence: null } }),
    ...over,
  });

  it('asks "Are you still working?" with the day; "No, I forgot to clock out" saves at once with a fresh session for a new shift', async () => {
    await boot();
    api.clockOut.mockResolvedValue(clockOutResult({
      next_session: {
        token: 'ses-new', expires_at: '2026-12-07T09:02:07+10:00', session_max_expires_at: '2026-12-07T09:15:07+10:00',
        commit_grant: { token: 'grant-new', expires_at: '2026-12-07T09:20:07+10:00' },
      },
    }));
    await signIn(stale());
    expect(heading('Are you still working?')).toBeTruthy();
    expect(screen.getByText('You clocked in on Sunday at 7:02 AM. That was 25 hours 58 minutes ago.')).toBeTruthy();
    expect(document.body.textContent).not.toContain('Clock out now');
    await tap('No, I forgot to clock out');
    expect(api.clockOut.mock.calls[0][2]).toMatchObject({ shiftCheck: 'forgot_clock_out', shiftId: '201' });
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.getByText('Your manager will check the clock-out time.')).toBeTruthy();
    expect(screen.queryByText(/Paid time this shift/)).toBeNull();
    // The old session was replaced by the server; nothing ends it here.
    expect(api.end).not.toHaveBeenCalled();
    await tap('Clock in for a new shift');
    expect(greeting()).toBeTruthy();
    expect(screen.getByText('Tap your job to clock in')).toBeTruthy();
    expect(api.start).toHaveBeenCalledTimes(1);
    // The new shift's clock-in uses the new session.
    await tap('Line cook, Clock in');
    expect(api.clockIn.mock.calls[0][1]).toBe('ses-new');
  });

  it('"Yes, still working" shows the actions with the start day; nothing in the flow says "Clock out now"', async () => {
    await boot();
    await signIn(stale());
    await tap('Yes, still working');
    expect(screen.getByText('since Sunday 7:02 AM · 25:58:01')).toBeTruthy();
    expect(document.body.textContent).not.toContain('Clock out now');
    await tap('Clock out');
    expect(api.clockOut.mock.calls[0][2]).toMatchObject({ shiftCheck: 'still_working' });
  });

  it('on a break, "No, I forgot to clock out" ends the break and clocks out in one save, with no meal question', async () => {
    await boot();
    api.endBreak.mockResolvedValue({
      action: 'break_end_clock_out', action_key: 'k', saved: true, status: 'completed', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
      break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-06T12:00:00+10:00', ended_at: '2026-12-07T09:00:07+10:00', duration_seconds: 75_607, paid: true },
      shift: shift('2026-12-06T07:02:00+10:00', { status: 'completed', clocked_out_at: '2026-12-07T09:00:07+10:00', worked_seconds: 18_000 }),
    } satisfies KioskBreakEndResponse);
    await signIn(stale({
      status: 'on_break',
      active_break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-06T12:00:00+10:00', open_check: { state: 'long', open_seconds: 75_600, threshold_seconds: 5_400 } },
    }));
    expect(heading('Are you still working?')).toBeTruthy();
    await tap('No, I forgot to clock out');
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    // The worker answered only the stale-shift check: the server records the long-break answer as "none" (4.20).
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ clockOut: true, shiftCheck: 'forgot_clock_out', breakId: '88' });
    expect(api.endBreak.mock.calls[0][2].breakCheck).toBeUndefined();
    expect(api.endBreak.mock.calls[0][2].fullyRelieved).toBeUndefined();
    expect(api.clockOut).not.toHaveBeenCalled();
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.queryByText(/h \d+ min · /)).toBeNull();
  });

  it('a clock-out under 1 hour asks first; Clock out anyway saves immediately, Go back returns to the actions', async () => {
    await boot();
    await signIn(session(working('2026-12-07T08:48:00+10:00')));
    // Leaving work points out of the box; only a real step back points left (walkthrough #17).
    const icon = (name: string) => screen.getByRole('button', { name }).querySelector('svg')?.getAttribute('data-icon');
    expect(icon('Clock out')).toBe('out');
    await tap('Clock out');
    expect(heading('This shift is only 12 min.')).toBeTruthy();
    expect(screen.getByText('Did you mean to take a break instead?')).toBeTruthy();
    expect(icon('Clock out anyway')).toBe('out');
    expect(icon('Go back')).toBe('left');
    fireEvent.click(screen.getByRole('button', { name: 'Go back' }));
    await flush();
    expect(greeting()).toBeTruthy();
    await tap('Clock out');
    await tap('Clock out anyway');
    expect(api.clockOut).toHaveBeenCalledTimes(1);
    expect(heading("You're clocked out")).toBeTruthy();
  });

  const hours_summary = { today_date: '2026-12-07', week_start_date: '2026-12-06', today_completed_seconds: 0, week_completed_seconds: 0 };

  it.each([
    ['36 min with a 31-minute unpaid meal', '2026-12-07T08:24:00+10:00', 31 * 60 + 40, '4 min', '0:04:'],
    ['70 min with a 35-minute unpaid meal', '2026-12-07T07:50:00+10:00', 35 * 60, '35 min', '0:35:'],
  ])('counts paid time, the same length the worker just saw: %s', async (_name, clockedInAt, meal, length, live) => {
    await boot();
    await signIn(session({ ...working(clockedInAt, { ended_unpaid_break_seconds: meal }), hours_summary }));
    expect(document.querySelector('[data-kiosk-since]')?.textContent).toContain(live);
    expect(document.body.textContent).toContain(`Today${length}`);
    await tap('Clock out');
    expect(heading(`This shift is only ${length}.`)).toBeTruthy();
    expect(api.clockOut).not.toHaveBeenCalled();
  });

  it('does not ask about 95 min with a 30-minute unpaid meal (65 paid minutes)', async () => {
    await boot();
    await signIn(session(working('2026-12-07T07:25:00+10:00', { ended_unpaid_break_seconds: 30 * 60 })));
    await tap('Clock out');
    expect(screen.queryByText('Did you mean to take a break instead?')).toBeNull();
    expect(api.clockOut).toHaveBeenCalledTimes(1);
  });
});

describe('Still here (4.13, 11.2 #11)', () => {
  it('opens at 45 s; Yes extends and restarts; the cap shows one OK; at 0 the screen clears and the session ends', async () => {
    await boot();
    api.extend
      .mockResolvedValueOnce({ expires_at: '2026-12-07T09:03:00+10:00', server_now: '2026-12-07T09:00:46+10:00', ttl_seconds: 120, session_max_expires_at: '2026-12-07T09:15:00+10:00' })
      .mockRejectedValueOnce(new KioskApiError('x', 409, 'session_extension_limit'));
    await signIn(session(working()));
    await flush(44_000);
    expect(screen.queryByRole('alertdialog')).toBeNull();
    await flush(1_000);
    const dialog = screen.getByRole('alertdialog');
    expect(within(dialog).getByText('Still here?')).toBeTruthy();
    expect(within(dialog).getByText('This screen will close soon to keep your information private.')).toBeTruthy();
    expect(within(dialog).getByText('20')).toBeTruthy();
    expect(within(dialog).getByText('seconds')).toBeTruthy();
    expect(document.activeElement?.textContent).toBe("Yes, I'm still here");
    fireEvent.click(within(dialog).getByRole('button', { name: "Yes, I'm still here" }));
    await flush();
    expect(api.extend).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole('alertdialog')).toBeNull();
    await flush(44_000);
    expect(screen.queryByRole('alertdialog')).toBeNull();
    await flush(1_000);
    fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: "Yes, I'm still here" }));
    await flush();
    // At the 15-minute cap: one sentence and one button.
    const limit = screen.getByRole('alertdialog');
    expect(within(limit).getByText('Please sign in again')).toBeTruthy();
    expect(within(limit).getByText('This screen has to close now. Nothing was changed.')).toBeTruthy();
    expect(within(limit).getAllByRole('button').map((b) => b.textContent)).toEqual(['OK']);
    await flush(20_000);
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(screen.getByText('The screen closed to keep your information private.')).toBeTruthy();
    expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
  });

  it('Exit in the dialog leaves with "Nothing was changed."', async () => {
    await boot();
    await signIn(session(working()));
    await flush(45_000);
    fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Exit Change nothing' }));
    await flush();
    expect(screen.getByText('Nothing was changed.')).toBeTruthy();
    expect(screen.getByText("You're still clocked in.")).toBeTruthy();
  });
});

describe('when saving fails (4.15, 11.2 #12, #21, #23)', () => {
  it('says it doesn\'t know, gives the time, retries on its own with the same key, and succeeds without a tap', async () => {
    await boot();
    api.clockIn.mockRejectedValueOnce(new TypeError('Network request failed')).mockResolvedValueOnce(clockInResult());
    await signIn();
    await tap('Line cook, Clock in');
    expect(heading("We don't know if your clock-in was saved.")).toBeTruthy();
    expect(screen.getByText(/The internet may be down\. The time clock keeps trying on its own, even if you leave\. You won't be clocked in twice\./)).toBeTruthy();
    expect(screen.getByText(/^Your clock-in time: 9:00 AM$/)).toBeTruthy();
    expect(screen.getByText('Trying again in 2 seconds')).toBeTruthy();
    await flush(1_000);
    expect(screen.getByText('Trying again in 1 second')).toBeTruthy();
    await flush(1_000);
    expect(api.clockIn).toHaveBeenCalledTimes(2);
    expect(api.clockIn.mock.calls[1][2].actionKey).toBe(api.clockIn.mock.calls[0][2].actionKey);
    expect(heading("You're clocked in")).toBeTruthy();
  });

  it('with the grant running out while the card shows, the final card ends the session at once and clears at 60 s', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    await signIn(session({}, { commit_grant: { token: 'grant-luis', expires_at: '2026-12-07T09:00:30+10:00' } }));
    await tap('Line cook, Clock in');
    expect(heading("We don't know if your clock-in was saved.")).toBeTruthy();
    expect(api.end).not.toHaveBeenCalled();
    await flush(30_000);
    expect(screen.getByText('Remember this time and tell your manager. You can take a photo of this screen.')).toBeTruthy();
    expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
    expect(api.failed).toHaveBeenCalled();
    await flush(58_000);
    expect(screen.getByText('This screen closes in 1 second')).toBeTruthy();
    await flush(1_000);
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(screen.getByText("Sign in again to check. If it still doesn't work, tell your manager.")).toBeTruthy();
  });

  it('Exit keeps it retrying; a later save never touches the idle screen except to confirm, with no name', async () => {
    await boot();
    api.clockIn
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockRejectedValueOnce(new TypeError('Network request failed'))
      .mockResolvedValueOnce(clockInResult());
    await signIn();
    await tap('Line cook, Clock in');
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush();
    expect(screen.getByText("We don't know if your clock-in was saved.")).toBeTruthy();
    expect(screen.getByText("The time clock keeps trying. If it can't save, we'll tell you next time you sign in.")).toBeTruthy();
    // The retries go out unattended, on the commit grant.
    await flush(2_000);
    expect(api.clockIn.mock.calls[1][1]).toBeNull();
    expect(api.clockIn.mock.calls[1][2]).toMatchObject({ commitGrant: 'grant-luis', attended: false });
    // While the 15 s exit message shows, the landing turns it into "Your clock-in was saved."
    await flush(4_000);
    expect(screen.getByText('Your clock-in was saved.')).toBeTruthy();
    expect(screen.getByText('It went through after you left the screen.')).toBeTruthy();
    await flush(15_000);
    expect(screen.getByText('A clock-in from 9:00 AM was saved.')).toBeTruthy();
    expect(screen.queryByText(/Luis/)).toBeNull();
  });

  it('with the network down past the grant, idle shows the couldn\'t-save banner with no name and sends /failed when it can', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    api.failed.mockRejectedValueOnce(new TypeError('Network request failed')).mockResolvedValue({});
    await signIn(session({}, { commit_grant: { token: 'grant-luis', expires_at: '2026-12-07T09:03:00+10:00' } }));
    await tap('Line cook, Clock in');
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush(20_000);
    expect(screen.getByText('A clock-in from 9:00 AM is still sending. Sign in to check yours.')).toBeTruthy();
    await flush(159_000);
    expect(screen.getByText("A clock action at 9:00 AM couldn't be saved. If it was yours, tell your manager.")).toBeTruthy();
    expect(screen.queryByText(/still sending/)).toBeNull();
    expect(screen.queryByText(/Luis/)).toBeNull();
    expect(api.failed).toHaveBeenCalledTimes(1);
    await flush(2_000);
    expect(api.failed).toHaveBeenCalledTimes(2);
    expect(api.failed.mock.calls[1][1]).toEqual({ commitGrant: 'grant-luis' });
  });

  it('a refusal on screen is final: the work list redraws from the error, and the next tap uses a new key (11.2 #5)', async () => {
    await boot();
    api.clockIn.mockRejectedValueOnce(new KioskApiError('raw', 409, 'assignment_changed', undefined, {
      worker: { assignment_version: 4, allowed_work_categories: [{ id: '60', name: 'Grill', code: null }, { id: '61', name: 'Bar', code: null }] },
    }));
    await signIn();
    await tap('Line cook, Clock in');
    expect(greeting()).toBeTruthy();
    expect(screen.getByText('Your clock-in was NOT saved.')).toBeTruthy();
    expect(screen.getByText('Your work list just changed. Please choose again.')).toBeTruthy();
    expect(screen.queryByText('raw')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Line cook, Clock in' })).toBeNull();
    await tap('Grill, Clock in');
    expect(api.start).toHaveBeenCalledTimes(1);
    const [first, second] = api.clockIn.mock.calls.map(([, , params]) => params);
    expect(second.actionKey).not.toBe(first.actionKey);
    expect(second).toMatchObject({ workCategoryId: '60', assignmentVersion: 4 });
  });

  it('a status refusal corrects the status from the error details', async () => {
    await boot();
    api.clockIn.mockRejectedValueOnce(new KioskApiError('raw', 409, 'already_clocked_in', undefined, {
      worker_status: 'working', active_shift: shift('2026-12-07T08:30:00+10:00'),
    }));
    await signIn();
    await tap('Line cook, Clock in');
    expect(screen.getByText("Your status just changed. Here's where you are now.")).toBeTruthy();
    expect(screen.getByText("You're clocked in")).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeTruthy();
  });
});

describe('the next sign-in (4.5, 4.15, 11.2 #24, #25)', () => {
  it.each([
    ['not_saved', 'err', 'Your clock-in at 7:00 AM on Monday was NOT saved.', 'Your manager can see this and will fix the time.'],
    ['unknown', 'info', "We don't know yet if your clock-in at 7:00 AM was saved.", "The time clock is still trying. You don't need to do it again."],
    ['saved_late', 'ok', 'Your clock-in at 7:00 AM was saved.', "It went through after you left. You don't need to do anything."],
  ] as const)('last_action_problem %s shows the %s notice', async (state, tone, title, body) => {
    await boot();
    await signIn(session({ last_action_problem: { state, action_kind: 'clock_in', at: '2026-12-07T07:00:05+10:00', can_report_leaving: false } }));
    const panel = document.querySelector('[data-kiosk-notice] .k-panel') as HTMLElement;
    expect(panel.getAttribute('data-tone')).toBe(tone);
    expect(panel.textContent).toContain(title);
    expect(panel.textContent).toContain(body);
    expect(screen.queryByRole('button', { name: /I'm going home now/ })).toBeNull();
  });

  it('a delivery for this worker still in memory shows the blue notice; a cancel shows nothing', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    await signIn();
    await tap('Line cook, Clock in');
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush(16_000);
    await signIn();
    expect(screen.getByText("We don't know yet if your clock-in at 9:00 AM was saved.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: "This isn't me. Clear the screen." }));
    await flush();
    await signIn(session({ id: 'w-ana', display_name: 'Ana C.', allowed_work_categories: [] }));
    expect(document.querySelector('[data-kiosk-notice]')).toBeNull();
  });

  it('a lost clock-in 8 h old offers "I\'m going home now", which sends a leaving report immediately, never a clock-in', async () => {
    await boot();
    api.leaving.mockResolvedValue({ reported_at: '2026-12-07T09:00:07+10:00' });
    await signIn(session({ last_action_problem: { state: 'not_saved', action_kind: 'clock_in', at: '2026-12-07T01:00:05+10:00', can_report_leaving: true } }));
    expect(screen.getByText(/Going home now\? Tap "I'm going home now"\. Starting work now\? Tap your job\./)).toBeTruthy();
    // One row of tiles fewer while it shows.
    expect(document.querySelectorAll('[data-kiosk-tile]')).toHaveLength(3);
    await tap("I'm going home now, My clock-in didn't save");
    expect(api.leaving).toHaveBeenCalledTimes(1);
    expect(api.clockIn).not.toHaveBeenCalled();
    expect(heading('Your manager will fix your time')).toBeTruthy();
    expect(screen.getByText("We told your manager you're leaving now.")).toBeTruthy();
    expect(screen.getByText('Nothing was clocked in or out. Tell your manager what time you started today.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });
});

describe('success (4.12)', () => {
  it('shows Saved, the server\'s time, and Undo; a tap restarts the 12 s with "More time added"; auto-returns to idle', async () => {
    await boot();
    await signIn();
    await tap('Line cook, Clock in');
    expect(heading("You're clocked in")).toBeTruthy();
    expect(screen.getByText('Saved')).toBeTruthy();
    expect(screen.getByText('Luis R. · Line cook · Kitchen Main')).toBeTruthy();
    // As long as Undo shows: 12 s from the saved punch (round 1, N2).
    expect(screen.getByText('This screen closes in 12 seconds')).toBeTruthy();
    // A touch in the first second doesn't add time.
    fireEvent.pointerDown(document.querySelector('main') as Element);
    expect(screen.queryByText('More time added')).toBeNull();
    await flush(3_000);
    fireEvent.pointerDown(document.querySelector('main') as Element);
    await flush();
    expect(screen.getByText('More time added')).toBeTruthy();
    await flush(1_200);
    expect(screen.getByText('This screen closes in 11 seconds')).toBeTruthy();
    await flush(10_800);
    expect(heading('Enter your PIN')).toBeTruthy();
  });
});

describe('tap safety matrix (4.22, 11.2 #20)', () => {
  // jsdom has no layout: every control gets the same box, so a repeated tap at the same
  // point is the worst case, where whatever the new screen shows sits under the finger.
  beforeEach(() => {
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockReturnValue({
      left: 0, top: 0, right: 200, bottom: 100, width: 200, height: 100, x: 0, y: 0, toJSON: () => ({}),
    } as DOMRect);
  });

  function pointerTap(el: Element) {
    el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: 60, clientY: 40, pointerId: 1, isPrimary: true }));
    el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: 60, clientY: 40, pointerId: 1, isPrimary: true }));
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
  }

  /** The worst case: the first forward control on the new screen, or any control at all. */
  function underFinger(): Element {
    return document.querySelector('[data-lock="fwd"]:not(:disabled)') ?? document.querySelector('.kiosk button:not(:disabled)') ?? document.body;
  }

  type Case = { name: string; setup: () => Promise<void>; trigger: () => Element; expectAfter: () => void; sends?: number };
  const cases: Case[] = [
    {
      name: 'Clock out (short shift) → short-shift step',
      setup: () => signIn(session(working('2026-12-07T08:48:00+10:00'))),
      trigger: () => screen.getByRole('button', { name: 'Clock out' }),
      expectAfter: () => expect(heading('This shift is only 12 min.')).toBeTruthy(),
    },
    {
      name: 'Back to work (meal of 34 min) → meal question',
      setup: () => signIn(session({
        ...working(), status: 'on_break',
        active_break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T08:26:00+10:00', open_check: { state: 'ok' } },
      })),
      trigger: () => screen.getByRole('button', { name: 'Back to work, End my lunch' }),
      expectAfter: () => expect(heading('Were you fully off duty for your whole lunch?')).toBeTruthy(),
    },
    {
      name: '"Yes, still working" → actions',
      setup: () => signIn(session(working('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_480, occurrence: null } }))),
      trigger: () => screen.getByRole('button', { name: 'Yes, still working' }),
      expectAfter: () => expect(greeting()).toBeTruthy(),
    },
    {
      name: 'a job tile → success',
      setup: () => signIn(),
      trigger: () => screen.getByRole('button', { name: 'Line cook, Clock in' }),
      expectAfter: () => expect(heading("You're clocked in")).toBeTruthy(),
      sends: 1,
    },
  ];

  for (const c of cases) {
    it.each([200, 500, 1_000, 1_200, 1_500])(`${c.name}: a second and third tap %i ms apart change nothing`, async (gap) => {
      await boot();
      await c.setup();
      await flush(INPUT_LOCK_MS);
      const before = punches();
      pointerTap(c.trigger());
      await flush();
      c.expectAfter();
      for (let i = 0; i < 2; i += 1) {
        await flush(gap);
        pointerTap(underFinger());
        await flush();
        c.expectAfter();
      }
      await flush(INPUT_LOCK_MS);
      expect(punches()).toBe(before + (c.sends ?? 0));
    });
  }

  it.each([200, 500, 1_000, 1_200, 1_500])('Done → idle: taps %i ms apart on the keypad type nothing', async (gap) => {
    await boot();
    await signIn();
    await tap('Line cook, Clock in');
    await flush(INPUT_LOCK_MS);
    pointerTap(screen.getByRole('button', { name: 'Done' }));
    await flush();
    expect(heading('Enter your PIN')).toBeTruthy();
    for (let i = 0; i < 2; i += 1) {
      await flush(gap);
      pointerTap(screen.getByRole('button', { name: '8' }));
      await flush();
    }
    expect(screen.getByText('0 of 6 digits entered')).toBeTruthy();
  });

  it.each([200, 500, 1_000, 1_200, 1_500])('Yes on Still here: taps %i ms apart never answer what is under it', async (gap) => {
    await boot();
    await signIn(session(working('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_480, occurrence: null } })));
    api.extend.mockResolvedValue({ expires_at: '2026-12-07T09:03:00+10:00', server_now: '2026-12-07T09:00:46+10:00', ttl_seconds: 120, session_max_expires_at: '2026-12-07T09:15:00+10:00' });
    await flush(45_000);
    pointerTap(within(screen.getByRole('alertdialog')).getByRole('button', { name: "Yes, I'm still here" }));
    await flush();
    expect(screen.queryByRole('alertdialog')).toBeNull();
    for (let i = 0; i < 2; i += 1) {
      await flush(gap);
      pointerTap(underFinger());
      await flush();
    }
    expect(heading('Are you still working?')).toBeTruthy();
    expect(punches()).toBe(0);
  });
});


// A tap with under 60 s left starts a background extend that stays in flight until the test settles it.
function pendingExtend() {
  const settle: { resolve: () => void; reject: (err: unknown) => void }[] = [];
  api.extend.mockImplementation(() => new Promise((resolve, reject) => {
    settle.push({
      resolve: () => resolve({ expires_at: '2026-12-07T09:02:10+10:00', server_now: '2026-12-07T09:00:10+10:00', ttl_seconds: 120, session_max_expires_at: '2026-12-07T09:15:00+10:00' }),
      reject,
    });
  }));
  return settle;
}

const SHORT = { expires_at: '2026-12-07T09:00:55+10:00' };

describe('extend and commit fences (4.10, 7.1)', () => {
  it('an extend answered "session expired" while a save is out leaves the save to finish, on the commit grant if need be', async () => {
    await boot();
    const extend = pendingExtend();
    api.clockOut.mockRejectedValueOnce(new KioskApiError('x', 401, 'kiosk_session_expired'));
    await signIn(session(working(), SHORT));
    await flush(INPUT_LOCK_MS);
    fireEvent.pointerDown(screen.getByRole('button', { name: 'Clock out' }));
    fireEvent.click(screen.getByRole('button', { name: 'Clock out' }));
    expect(api.clockOut).toHaveBeenCalledTimes(1);
    extend[0].reject(new KioskApiError('x', 401, 'kiosk_session_expired'));
    await flush();
    expect(heading('Enter your PIN')).toBeNull();
    expect(heading("You're clocked out")).toBeTruthy();
    expect(api.clockOut).toHaveBeenCalledTimes(2);
    expect(api.clockOut.mock.calls[1][2]).toMatchObject({ actionKey: api.clockOut.mock.calls[0][2].actionKey, commitGrant: 'grant-luis' });
  });

  it('an extend in flight for one worker is never joined or cleared by the next worker\'s', async () => {
    await boot();
    pendingExtend();
    await signIn(session(working(), SHORT));
    await flush(INPUT_LOCK_MS);
    fireEvent.pointerDown(screen.getByRole('button', { name: 'Clock out' }));
    expect(api.extend).toHaveBeenCalledTimes(1);
    expect(api.extend.mock.calls[0][1]).toBe('ses-luis');
    fireEvent.click(screen.getByRole('button', { name: /^Exit/ }));
    await flush(16_000);
    await signIn(session({ id: 'w-ana', display_name: 'Ana C.' }, { session_token: 'ses-ana', ...SHORT }));
    await flush(INPUT_LOCK_MS);
    fireEvent.pointerDown(document.querySelector('main') as Element);
    expect(api.extend).toHaveBeenCalledTimes(2);
    expect(api.extend.mock.calls[1][1]).toBe('ses-ana');
  });

  it('a save sent at tap time goes once, even when the screen is stopped while its extend is out', async () => {
    await boot();
    const extend = pendingExtend();
    let finishClockOut!: () => void;
    api.clockOut.mockImplementationOnce(() => new Promise((resolve) => { finishClockOut = () => resolve(clockOutResult()); }));
    await signIn(session(working(), SHORT));
    await flush(INPUT_LOCK_MS);
    fireEvent.pointerDown(screen.getByRole('button', { name: 'Clock out' }));
    fireEvent.click(screen.getByRole('button', { name: 'Clock out' }));
    await flush();
    expect(heading('Saving your clock-out…')).toBeTruthy();
    expect(api.clockOut).toHaveBeenCalledTimes(1);
    // The site closes while the extend is still out: the stop screen replaces the session, and the device token stays.
    extend[0].reject(new KioskApiError('x', 403, 'site_archived'));
    await flush();
    expect(heading('Saving your clock-out…')).toBeNull();
    finishClockOut();
    await flush(60_000);
    expect(heading('Saving your clock-out…')).toBeNull();
    expect(api.clockOut).toHaveBeenCalledTimes(1);
  });
});

describe('a sleep that spans the end of the count (4.10)', () => {
  it('commitIsLate catches a 4.5 s sleep that overshot the end by only 500 ms', () => {
    // Last tick at 1.0 s, the count ends at 5.0 s, the tablet wakes at 5.5 s: the timer is only 500 ms late.
    expect(commitIsLate(5_500, 5_000, 1_000)).toBe(true);
    expect(commitIsLate(5_000, 5_000, 4_800)).toBe(false);
    expect(commitIsLate(5_100, 5_000, 4_850)).toBe(false);
    // A timer that fires long after its time is late whatever the ticks say.
    expect(commitIsLate(8_100, 5_000, 8_000)).toBe(true);
  });
});

describe('"I\'m going home now" (8.10)', () => {
  const lost = () => session({ last_action_problem: { state: 'not_saved', action_kind: 'clock_in', at: '2026-12-07T01:00:05+10:00', can_report_leaving: true } });

  it('a saved report ends no session of its own: the server did, in the same transaction', async () => {
    await boot();
    api.leaving.mockResolvedValue({ reported_at: '2026-12-07T09:00:07+10:00' });
    await signIn(lost());
    await tap("I'm going home now, My clock-in didn't save");
    expect(heading('Your manager will fix your time')).toBeTruthy();
    expect(api.leaving).toHaveBeenCalledTimes(1);
    expect(api.end).not.toHaveBeenCalled();
    expect(api.intent).not.toHaveBeenCalled();
  });

  it('when it can\'t be sent, Exit stops it: no grant retries, no failure report, no empty session token', async () => {
    await boot();
    api.leaving.mockRejectedValue(new TypeError('Network request failed'));
    await signIn(lost());
    await tap("I'm going home now, My clock-in didn't save");
    expect(heading("We don't know if your manager was told.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /^Exit/ }));
    await flush(120_000);
    expect(api.leaving).toHaveBeenCalledTimes(1);
    expect(api.leaving.mock.calls[0][1]).toBe('ses-luis');
    expect(api.failed).not.toHaveBeenCalled();
    expect(api.cancel).not.toHaveBeenCalled();
    expect(api.end).toHaveBeenCalledWith('dev-1', 'ses-luis');
  });
});

describe('the in-memory notice never crosses workers (4.15)', () => {
  it('a different worker with the same display name sees only the server\'s own news', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    await signIn();
    await tap('Line cook, Clock in');
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush(16_000);
    await signIn(session({ id: 'w-other', allowed_work_categories: [] }, { session_token: 'ses-other' }));
    expect(greeting()).toBeTruthy();
    expect(document.querySelector('[data-kiosk-notice]')).toBeNull();
    expect(screen.queryByText(/We don't know yet if your clock-in/)).toBeNull();
  });

  it('a save that lands while a namesake is signed in leaves their screen alone', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    await signIn();
    await tap('Line cook, Clock in');
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush(16_000);
    await signIn(session({ id: 'w-other', allowed_work_categories: [] }, { session_token: 'ses-other' }));
    const before = document.querySelector('main')?.innerHTML;
    api.clockIn.mockResolvedValueOnce(clockInResult());
    await flush(30_000);
    expect(api.clockIn.mock.calls.at(-1)?.[2]).toMatchObject({ commitGrant: 'grant-luis', attended: false });
    expect(greeting()).toBeTruthy();
    expect(screen.queryByText(/was saved/)).toBeNull();
    expect(document.querySelector('main')?.innerHTML).toBe(before);
  });
});

describe('wake from sleep (9)', () => {
  it('a tablet waking on the idle screen resumes an unattended delivery at once', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    await signIn();
    await tap('Line cook, Clock in');
    fireEvent.click(screen.getByRole('button', { name: 'Exit The time clock keeps trying' }));
    await flush();
    expect(api.clockIn).toHaveBeenCalledTimes(1);
    // The tablet sleeps for 10 s with every timer frozen, then wakes.
    const fakeNow = performance.now.bind(performance);
    vi.spyOn(performance, 'now').mockImplementation(() => fakeNow() + 10_000);
    document.dispatchEvent(new Event('visibilitychange'));
    expect(api.clockIn).toHaveBeenCalledTimes(2);
    expect(api.clockIn.mock.calls[1][2]).toMatchObject({ commitGrant: 'grant-luis', attended: false });
  });
});

describe('Still here and the "we don\'t know" card, closing details', () => {
  it('Yes at the 15-minute cap opens the limit dialog at once, with no extend call', async () => {
    await boot();
    await signIn(session(working(), { session_max_expires_at: '2026-12-07T09:02:00+10:00' }));
    await flush(45_000);
    fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: "Yes, I'm still here" }));
    await flush();
    expect(api.extend).not.toHaveBeenCalled();
    const limit = screen.getByRole('alertdialog');
    expect(within(limit).getByText('Please sign in again')).toBeTruthy();
    expect(within(limit).getAllByRole('button').map((b) => b.textContent)).toEqual(['OK']);
  });

  it('closing the dialog gives focus back to where it was', async () => {
    await boot();
    api.extend.mockResolvedValue({ expires_at: '2026-12-07T09:03:00+10:00', server_now: '2026-12-07T09:00:46+10:00', ttl_seconds: 120, session_max_expires_at: '2026-12-07T09:15:00+10:00' });
    await signIn(session(working()));
    await flush(INPUT_LOCK_MS);
    const clockOut = screen.getByRole('button', { name: 'Clock out' });
    clockOut.focus();
    await flush(45_000);
    expect(document.activeElement?.textContent).toBe("Yes, I'm still here");
    fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: "Yes, I'm still here" }));
    await flush();
    expect(screen.queryByRole('alertdialog')).toBeNull();
    expect(document.activeElement).toBe(clockOut);
  });

  it('Escape on the "we don\'t know" card is Exit: the retries keep going', async () => {
    await boot();
    api.clockIn.mockRejectedValue(new TypeError('Network request failed'));
    await signIn();
    await tap('Line cook, Clock in');
    expect(heading("We don't know if your clock-in was saved.")).toBeTruthy();
    fireEvent.keyDown(document, { key: 'Escape' });
    await flush();
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(screen.getByText("The time clock keeps trying. If it can't save, we'll tell you next time you sign in.")).toBeTruthy();
  });
});

describe('the next session after a forgotten clock-out (8.10)', () => {
  const nextSession = {
    token: 'ses-next',
    expires_at: '2026-12-07T09:02:07+10:00',
    session_max_expires_at: '2026-12-07T09:15:07+10:00',
    commit_grant: { token: 'grant-next', expires_at: '2026-12-07T09:20:07+10:00' },
  };
  const result = clockOutResult({ next_session: nextSession } as Partial<KioskClockActionResponse>);
  const base = buildSession(session(), 0, 0)!;

  it('a prompt answer gets the 2 minutes it was issued', () => {
    const next = buildNextSession(result, base, 1_000, 1_100)!;
    expect(next.deadline).toBe(1_000 + NEXT_SESSION_MAX_MS);
  });

  it('a late retry counts the time already gone, so the deadline is never overestimated', () => {
    // The request left 90 s after sign-in; the new session was issued at the clock-out, 83 s earlier.
    const next = buildNextSession(result, base, 90_000, 90_100)!;
    expect(next.deadline).toBe(90_000 + 37_000);
    expect(next.serverAt?.serverMs).toBe(Date.parse('2026-12-07T09:01:30+10:00'));
  });

  it('a retry after the new session already ended offers no new shift', () => {
    expect(buildNextSession(result, base, 200_000, 200_100)).toBeNull();
  });
});

describe('the notice for a delivery with no usable time', () => {
  it('never prints "at  on"', () => {
    const worker = session().worker;
    const notice = lastActionNotice({ state: 'unknown', action_kind: 'clock_in', at: '' }, worker, TZ)!;
    expect(notice.titleKey).toBe('notice.lastUnknown.tNoTime');
    expect(lastActionNotice({ state: 'not_saved', action_kind: 'clock_in', at: 'garbage' }, worker, TZ)!.titleKey).toBe('notice.lastNotSaved.tNoTime');
    expect(lastActionNotice({ state: 'saved_late', action_kind: 'clock_in', at: '' }, worker, TZ)!.titleKey).toBe('notice.lastSavedLate.tNoTime');
  });
});

describe('live elapsed time, fresh PIN status, and device identity (Part A)', () => {
  it('ticks elapsed shift time live every second while the worker screen is open and refreshes on every PIN entry', async () => {
    await boot();
    await signIn(session(working('2026-12-07T08:58:30+10:00')));
    expect(screen.getByText('since 8:58 AM · 0:01:30')).toBeTruthy();

    await flush(3_000);
    expect(screen.getByText('since 8:58 AM · 0:01:33')).toBeTruthy();

    await tap('Exit Change nothing');
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();

    // Entering the PIN again calls startSession fresh and displays the server's new elapsed time.
    await signIn(session(working('2026-12-07T08:58:30+10:00'), {
      server_now: '2026-12-07T09:05:12+10:00',
      expires_at: '2026-12-07T09:07:12+10:00',
      session_max_expires_at: '2026-12-07T09:20:12+10:00',
      commit_grant: { token: 'grant-luis-2', expires_at: '2026-12-07T09:25:12+10:00' },
    }));
    expect(api.start).toHaveBeenCalledTimes(2);
    expect(screen.getByText('since 8:58 AM · 0:06:42')).toBeTruthy();
  });

  it('shows the paired device name in the header, keeps Managers out of the PIN column, and lets a manager switch time clocks without losing the old token until pairing succeeds', async () => {
    await boot();
    expect(document.querySelector('.k-hdr-name')?.textContent).toContain('Counter Tablet');
    const switchBtn = screen.getByRole('button', { name: 'Managers: switch time clock' });
    // In the header, named for managers, and nowhere in the worker's PIN flow.
    expect(switchBtn.closest('header.k-hdr')).toBeTruthy();
    expect(switchBtn.textContent?.trim()).toBe('Managers');
    expect(document.querySelector('main')?.textContent).not.toMatch(/switch|Managers/);

    // It steps aside, and can't be tapped, once a worker starts their PIN.
    fireEvent.keyDown(document, { key: '7' });
    expect((switchBtn as HTMLButtonElement).disabled).toBe(true);
    fireEvent.keyDown(document, { key: 'Backspace' });
    expect((switchBtn as HTMLButtonElement).disabled).toBe(false);

    fireEvent.click(switchBtn);
    expect(screen.getByRole('alertdialog')).toBeTruthy();
    expect(screen.getByText('Switch this time clock?')).toBeTruthy();
    expect(screen.getByText(/This browser stays connected to Counter Tablet/)).toBeTruthy();

    // Hardware keyboard digits are blocked behind the dialog.
    fireEvent.keyDown(document, { key: '7' });

    // Cancel keeps the paired idle screen and device token intact, with no stray digits.
    fireEvent.click(screen.getByRole('button', { name: 'Keep this time clock' }));
    expect(screen.queryByRole('alertdialog')).toBeNull();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('dev-1');
    expect(document.querySelectorAll('.k-dot.k-dot-on').length).toBe(0);

    // Re-open the dialog: Enter pairing code is forward-locked for 1 s so a double-tap cannot trigger it.
    fireEvent.click(screen.getByRole('button', { name: 'Managers: switch time clock' }));
    fireEvent.click(screen.getByRole('button', { name: 'Enter pairing code' }));
    await flush();
    expect(screen.getByRole('alertdialog')).toBeTruthy();

    // After the 1 s forward lock clears, confirming opens setup with Back and keeps the old token.
    await flush(1_050);
    fireEvent.click(screen.getByRole('button', { name: 'Enter pairing code' }));
    await flush();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('dev-1');
    expect(screen.getByRole('heading', { name: 'Set up this time clock' })).toBeTruthy();

    // Back returns to idle without breaking the existing time clock.
    fireEvent.click(screen.getByRole('button', { name: 'Back' }));
    await flush();
    expect(screen.getByRole('heading', { name: 'Enter your PIN' })).toBeTruthy();
    expect(window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY)).toBe('dev-1');
  });
});
