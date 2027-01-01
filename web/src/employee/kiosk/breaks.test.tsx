// @vitest-environment jsdom
// W3 component tests (kiosk spec 11.2 #6, #7, #17, #18, #20; 12 #7, #20): the break tiles,
// the meal question, the long-break check and the chained check, through the real KioskScreen.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { KioskScreen } from '../kiosk';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  type KioskBreakEndResponse,
  type KioskBreakOpenCheck,
  type KioskBreakStartResponse,
  type KioskBreakSummary,
  type KioskBreakType,
  type KioskSessionResponse,
  type KioskShiftSummary,
  type KioskWorker,
} from '../kiosk-api';
import { INPUT_LOCK_MS, LANDING_GUARD_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T09:00:00+10:00';

const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};

function shift(clockedInAt: string, over: Partial<KioskShiftSummary> = {}): KioskShiftSummary {
  return {
    id: '201', status: 'working', timezone: TZ, clocked_in_at: clockedInAt, clocked_out_at: null,
    clock_in_work_date: clockedInAt.slice(0, 10), clock_out_work_date: null, workweek_started_on: '2026-12-06',
    crosses_midnight: false, worked_seconds: null, open_check: { state: 'ok' }, ...over,
  };
}

const STALE = { open_check: { state: 'stale' as const, reason: 'elapsed' as const, open_seconds: 93_480, occurrence: null } };
const LONG: KioskBreakOpenCheck = { state: 'long', open_seconds: 16_500, threshold_seconds: 5_400 };
const LONG_REVIEW = [{ id: '1', exception_type: 'long_break_review' }];

function session(worker: Partial<KioskWorker> = {}): KioskSessionResponse {
  return {
    session_token: 'ses-luis',
    expires_at: '2026-12-07T09:02:00+10:00',
    ttl_seconds: 120,
    timezone: TZ,
    server_now: NOW,
    local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      display_name: 'Luis R.',
      status: 'working',
      active_shift: shift('2026-12-07T05:00:00+10:00'),
      active_break: null,
      last_action_problem: null,
      assignment_version: 3,
      allowed_work_categories: [],
      break_types: ['paid_rest', 'unpaid_meal'],
      // These journeys were written with the after-lunch question on (W-B1 makes it opt-in).
      meal_relief_question: true,
      ...worker,
    },
    session_max_expires_at: '2026-12-07T09:15:00+10:00',
    commit_grant: { token: 'grant-luis', expires_at: '2026-12-07T09:20:00+10:00' },
  };
}

/** On a break that started at `startedAt` (site time), with the server's open_check. */
function onBreak(type: KioskBreakType, startedAt: string, over: Partial<KioskWorker> = {}, check: KioskBreakOpenCheck = { state: 'ok' }): Partial<KioskWorker> {
  return {
    status: 'on_break',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    active_break: { id: '88', break_type: type, started_at: startedAt, open_check: check },
    ...over,
  };
}

function startResult(type: KioskBreakType): KioskBreakStartResponse {
  return {
    action: 'break_start', action_key: 'k', saved: true, status: 'on_break', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
    break: { id: '90', break_type: type, started_at: '2026-12-07T09:00:07+10:00' }, shift: shift('2026-12-07T05:00:00+10:00'),
  };
}

function endResult(brk: Partial<KioskBreakSummary>, over: Partial<KioskBreakEndResponse> = {}): KioskBreakEndResponse {
  const clockOut = over.action === 'break_end_clock_out';
  return {
    action: 'break_end', action_key: 'k', saved: true, status: clockOut ? 'completed' : 'working', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
    break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T08:26:00+10:00', ended_at: '2026-12-07T09:00:07+10:00', duration_seconds: 2_047, ...brk },
    shift: clockOut
      ? shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: '2026-12-07T09:00:07+10:00', worked_seconds: 12_360 })
      : shift('2026-12-07T05:00:00+10:00'),
    ...over,
  };
}

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

/** Waits out the forward lock, then clicks (the keyboard and assistive-technology path). */
async function tap(name: string | RegExp) {
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name }));
  await flush();
}

const heading = (name: string | RegExp) => screen.queryByRole('heading', { name });
const greeting = () => heading('Hi, Luis R.');
const screenName = () => document.querySelector('main')?.getAttribute('data-kiosk-screen');
const bandOf = (el: Element) => el.closest('[data-band]')?.getAttribute('data-band') ?? null;

let api: {
  start: MockInstance<typeof kioskApi.startSession>;
  status: MockInstance<typeof kioskApi.status>;
  startBreak: MockInstance<typeof kioskApi.startBreak>;
  endBreak: MockInstance<typeof kioskApi.endBreak>;
  clockOut: MockInstance<typeof kioskApi.clockOut>;
  intent: MockInstance<typeof kioskApi.sendIntent>;
  cancel: MockInstance<typeof kioskApi.cancelIntent>;
};
const punches = () => api.startBreak.mock.calls.length + api.endBreak.mock.calls.length + api.clockOut.mock.calls.length;

async function boot(companyTypes: KioskBreakType[] = ['paid_rest', 'unpaid_meal']) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  api = {
    status: vi.spyOn(kioskApi, 'status').mockResolvedValue({
      device, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
      identification: { mode: 'pin_only', pin_length: 6 }, break_types: companyTypes, lock: { state: 'open' },
      renew_by: device.expires_at, phone_clock_allowed: true,
    }),
    start: vi.spyOn(kioskApi, 'startSession'),
    startBreak: vi.spyOn(kioskApi, 'startBreak'),
    endBreak: vi.spyOn(kioskApi, 'endBreak'),
    clockOut: vi.spyOn(kioskApi, 'clockOut'),
    intent: vi.spyOn(kioskApi, 'sendIntent').mockResolvedValue({}),
    cancel: vi.spyOn(kioskApi, 'cancelIntent').mockResolvedValue({}),
  };
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  vi.spyOn(kioskApi, 'reportFailed').mockResolvedValue({});
  render(<KioskScreen />);
  await flush();
}

async function signIn(res: KioskSessionResponse = session()) {
  api.start.mockResolvedValueOnce(res);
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

// Any pictographic emoji at all (UI-05: Lucide-style SVG only).
const EMOJI = /\p{Extended_Pictographic}/u;

describe('direct break buttons on clocked-in worker screen (Item 5)', () => {
  it('two allowed types show Short break and Lunch right on the worker screen with the Guam meal rule', async () => {
    await boot();
    await signIn();
    expect(screenName()).toBe('worker');
    const rest = screen.getByRole('button', { name: 'Short break, 15 min · Paid' });
    const meal = screen.getByRole('button', { name: 'Lunch, Unpaid if off duty the whole time' });
    // Rest first, then meal; both forward-locked, both in band A, each with its own SVG icon.
    expect(rest.compareDocumentPosition(meal) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    for (const tile of [rest, meal]) {
      expect(tile.getAttribute('data-lock')).toBe('fwd');
      expect(bandOf(tile)).toBe('A');
    }
    expect(rest.querySelector('svg[data-icon="cup"]')).toBeTruthy();
    expect(meal.querySelector('svg[data-icon="meal"]')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Exit Change nothing' }).closest('.k-slot-r')).toBeTruthy();
    expect(document.querySelector('.kiosk')?.textContent).not.toMatch(EMOJI);
    expect(punches()).toBe(0);
  });

  it('shows rest then meal whatever order the server sends, then the optional on-duty meal', async () => {
    await boot();
    await signIn(session({ rest_break_minutes: 20, break_types: ['on_duty_meal', 'unpaid_meal', 'paid_rest'] }));
    const buttons = [...document.querySelectorAll('[data-band="A"] [data-kiosk-break-type]')].map((el) => el.getAttribute('data-kiosk-break-type'));
    expect(buttons).toEqual(['paid_rest', 'unpaid_meal', 'on_duty_meal']);
    expect(screen.getByText('20 min · Paid')).toBeTruthy();
    expect(screen.getByText('Unpaid if off duty the whole time')).toBeTruthy();
    expect(screen.getByText('Paid · Staying on duty')).toBeTruthy();
  });

  it('the meal button saves immediately at tap time, commits unpaid_meal once, and success states the meal rule', async () => {
    await boot();
    api.startBreak.mockResolvedValue(startResult('unpaid_meal'));
    await signIn();
    await tap(/^Lunch,/);
    expect(api.startBreak).toHaveBeenCalledTimes(1);
    expect(api.startBreak.mock.calls[0][2]).toMatchObject({ breakType: 'unpaid_meal', shiftId: '201' });
    expect(heading('Your lunch started')).toBeTruthy();
    expect(screen.getByText("Lunch · unpaid if off duty the whole time. Sign in again when you're back.")).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
  });

  it('the rest button, then Undo on success: calls undoAction and returns to the worker screen', async () => {
    await boot();
    api.startBreak.mockResolvedValue(startResult('paid_rest'));
    const undoSpy = vi.spyOn(kioskApi, 'undoAction').mockResolvedValue({
      undone: true,
      undone_action: 'break_start',
      original_action_key: 'k',
      server_now: NOW,
      worker: {
        status: 'working',
        active_shift: shift('2026-12-07T05:00:00+10:00'),
        active_break: null,
        assignment_version: 3,
        allowed_work_categories: [],
        break_types: ['paid_rest', 'unpaid_meal'],
      },
    });
    await signIn();
    await tap(/^Short break,/);
    expect(heading('Your break started')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(undoSpy).toHaveBeenCalledTimes(1);
    expect(greeting()).toBeTruthy();
    expect(screen.getByText('Undone. Your break start was taken back.')).toBeTruthy();
    expect(screen.getByText("You're still clocked in.")).toBeTruthy();
  });

  it('Exit on worker screen leaves with "Nothing was changed." and sends nothing', async () => {
    await boot();
    await signIn();
    fireEvent.click(screen.getByRole('button', { name: 'Exit Change nothing' }));
    await flush();
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(screen.getByText('Nothing was changed.')).toBeTruthy();
    expect(punches()).toBe(0);
    expect(api.intent).not.toHaveBeenCalled();
  });

  it.each<[string, KioskBreakType[] | undefined, KioskBreakType[], KioskBreakType, RegExp]>([
    ['only a meal allowed', ['unpaid_meal'], ['paid_rest', 'unpaid_meal'], 'unpaid_meal', /^Lunch,/],
    ['only an on-duty meal', ['on_duty_meal'], ['paid_rest', 'unpaid_meal'], 'on_duty_meal', /^On-duty meal,/],
    ['no worker list: the company allows only rest breaks', undefined, ['paid_rest'], 'paid_rest', /^Short break,/],
  ])('one allowed type (%s): renders only that break button and saves immediately on tap', async (_name, workerTypes, companyTypes, type, label) => {
    await boot(companyTypes);
    api.startBreak.mockResolvedValue(startResult(type));
    await signIn(session({ break_types: workerTypes }));
    expect(document.querySelectorAll('[data-kiosk-break-type]')).toHaveLength(1);
    await tap(label);
    expect(api.startBreak).toHaveBeenCalledTimes(1);
    expect(api.startBreak.mock.calls[0][2]).toMatchObject({ breakType: type });
    expect(heading(type === 'unpaid_meal' ? 'Your lunch started' : 'Your break started')).toBeTruthy();
  });

  it('no allowed types: there are no break buttons', async () => {
    await boot([]);
    await signIn(session({ break_types: [] }));
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeTruthy();
    expect(document.querySelector('[data-kiosk-break-type]')).toBeNull();
  });
});

describe('meal question (4.9, 11.2 #7, 12 #7)', () => {
  it.each([['08:16:03', 'success'], ['08:16:00', 'mealQuestion']])('asks one minute before the recorded 45-minute minimum at %s', async (time, expected) => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ minimum_unpaid_meal_seconds: 2700, paid: true, duration_seconds: 2638 }));
    const worker = onBreak('unpaid_meal', `2026-12-07T${time}+10:00`);
    await signIn(session({ ...worker, active_break: { ...worker.active_break!, minimum_unpaid_meal_seconds: 2700 } }));
    await tap('Back to work, End my lunch');
    expect(screenName()).toBe(expected);
    if (expected === 'success') expect(screen.getByText(/paid \(under 45 minutes\)/)).toBeTruthy();
  });

  it('asks a lunch recorded from Dec 26, 2026 (minimum 0) at any length', async () => {
    await boot();
    const worker = onBreak('unpaid_meal', '2026-12-07T08:55:00+10:00');
    await signIn(session({ ...worker, active_break: { ...worker.active_break!, minimum_unpaid_meal_seconds: 0 } }));
    await tap('Back to work, End my lunch');
    expect(screenName()).toBe('mealQuestion');
  });

  it('an older lunch (30-minute minimum) under 29:00 ends immediately without the question, sends fully_relieved omitted, and success says paid (under 30 minutes)', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ started_at: '2026-12-07T08:31:03+10:00', duration_seconds: 1_746, fully_relieved: null, qualifying_unpaid_meal: false, paid: true, minimum_unpaid_meal_seconds: 1800 }));
    // The server clock runs on from sign-in, so 28:57 there is 28:58 when the forward lock lets the tap through.
    const worker = onBreak('unpaid_meal', '2026-12-07T08:31:03+10:00');
    await signIn(session({ ...worker, active_break: { ...worker.active_break!, minimum_unpaid_meal_seconds: 1800 } }));
    await tap('Back to work, End my lunch');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeNull();
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ breakId: '88', shiftId: '201' });
    // Undefined here means the wire body has no fully_relieved key (kiosk-api.ts endBreak).
    expect(api.endBreak.mock.calls[0][2].fullyRelieved).toBeUndefined();
    expect(screen.getByText('Lunch: 29 min · paid (under 30 minutes)')).toBeTruthy();
  });

  it('names a company lunch in the duration above the question', async () => {
    await boot();
    const worker = onBreak('unpaid_meal', '2026-12-07T08:31:00+10:00');
    await signIn(session({ ...worker, active_break: { ...worker.active_break!, break_type_label: 'Midday pause' } }));
    expect(screen.getByText('On break · Midday pause')).toBeTruthy();
    await tap('Back to work, End my lunch');
    expect(screen.getByText('Midday pause · 29 min')).toBeTruthy();
  });

  it('a meal of 29:00 or more asks: the not-ended line first, the eyebrow, the question as the headline, the rule right under it', async () => {
    await boot();
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:31:00+10:00')));
    await tap('Back to work, End my lunch');
    expect(screenName()).toBe('mealQuestion');
    const info = document.querySelector('[data-kiosk-zone="info"]') as HTMLElement;
    const lines = [...info.children].map((el) => el.textContent);
    expect(lines).toEqual([
      'Your lunch has NOT ended yet. Answer to end it.',
      'Lunch · 29 min',
      'Were you fully off duty for your whole lunch?',
      'If you worked or had to stay responsible for any duties, your lunch is paid.',
      'Work means any task, even a short one.',
    ]);
    expect(info.querySelector('h1')?.textContent).toBe('Were you fully off duty for your whole lunch?');
    expect(document.activeElement).toBe(info.querySelector('h1'));
    // Two neutral, equal answers: same classes, no icon, accessible name exactly the label, in band Q.
    const no = screen.getByRole('button', { name: 'Yes, completely off duty' });
    const yes = screen.getByRole('button', { name: 'No, or I’m unsure' });
    expect(no.className).toBe(yes.className);
    for (const answer of [no, yes]) {
      expect(answer.querySelector('svg')).toBeNull();
      expect(answer.getAttribute('data-lock')).toBe('fwd');
      expect(bandOf(answer)).toBe('Q');
    }
    expect(screen.getByRole('button', { name: 'Back' }).closest('.k-slot-l')).toBeTruthy();
    expect(document.querySelector('.kiosk')?.textContent).not.toMatch(EMOJI);
    expect(punches()).toBe(0);
  });

  it('the eyebrow ticks with the clock (33 min → 34 min) without announcing itself', async () => {
    await boot();
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Back to work, End my lunch');
    const eyebrow = document.querySelector('[data-kiosk-eyebrow="length"]') as HTMLElement;
    const before = eyebrow.textContent;
    expect(before).toMatch(/^Lunch · \d+ min$/);
    const minutes = Number(before?.match(/(\d+) min/)?.[1]);
    await flush(60_000);
    expect(eyebrow.textContent).toBe(`Lunch · ${minutes + 1} min`);
    expect(eyebrow.hasAttribute('role')).toBe(false);
    expect(eyebrow.hasAttribute('aria-live')).toBe(false);
  });

  it('names the length in hours and minutes past an hour, never "75 minutes"', async () => {
    await boot();
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T07:45:00+10:00')));
    await tap('Back to work, End my lunch');
    expect(screen.getByText('Lunch · 1 h 15 min')).toBeTruthy();
  });

  it('"Yes, completely off duty" sends fully_relieved: true immediately; success states the server\'s unpaid result', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ fully_relieved: true, qualifying_unpaid_meal: true, paid: false }));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Back to work, End my lunch');
    await tap('Yes, completely off duty');
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ fullyRelieved: true, breakId: '88' });
    expect(api.endBreak.mock.calls[0][2].clockOut).toBeFalsy();
    expect(heading('Your lunch ended')).toBeTruthy();
    expect(screen.getByText('Lunch: 34 min · unpaid')).toBeTruthy();
  });

  it('"No, or I’m unsure" sends fully_relieved: false immediately; success says paid because full relief wasn’t confirmed', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ fully_relieved: false, qualifying_unpaid_meal: false, paid: true }));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Back to work, End my lunch');
    await tap('No, or I’m unsure');
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ fullyRelieved: false });
    expect(screen.getByText('Lunch: 34 min · paid because full relief wasn’t confirmed')).toBeTruthy();
  });

  it('Go home asks the same question, then saves the break end and the clock-out in one request immediately (12 #7)', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ duration_seconds: 2_079, fully_relieved: true, qualifying_unpaid_meal: true, paid: false }, { action: 'break_end_clock_out' }));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Go home, End my lunch and clock out');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeTruthy();
    await tap('Yes, completely off duty');
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    expect(api.clockOut).not.toHaveBeenCalled();
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ clockOut: true, fullyRelieved: true, breakId: '88', shiftId: '201' });
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.getByText('Luis R. · Paid time this shift: 3 h 26 min')).toBeTruthy();
    expect(screen.getByText('Lunch: 34 min · unpaid')).toBeTruthy();
  });

  it('Go home, then Undo on success: returns to the on-break actions; Go home asks again', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ fully_relieved: false, qualifying_unpaid_meal: false, paid: true }, { action: 'break_end_clock_out' }));
    vi.spyOn(kioskApi, 'undoAction').mockResolvedValue({
      undone: true,
      undone_action: 'break_end_clock_out',
      original_action_key: 'k',
      server_now: NOW,
      worker: {
        status: 'on_break',
        active_shift: shift('2026-12-07T05:00:00+10:00'),
        active_break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T08:26:00+10:00', open_check: { state: 'ok' } },
        assignment_version: 3,
        allowed_work_categories: [],
        break_types: ['paid_rest', 'unpaid_meal'],
      },
    });
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Go home, End my lunch and clock out');
    await tap('No, or I’m unsure');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(greeting()).toBeTruthy();
    expect(screen.getByText('Undone. Your clock-out was taken back.')).toBeTruthy();
    expect(screen.getByText("You're still on lunch.")).toBeTruthy();
    await tap('Go home, End my lunch and clock out');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeTruthy();
  });

  it('Go home offers no Undo once an automatic approval ended the undo window', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ fully_relieved: true, qualifying_unpaid_meal: true, paid: false },
      { action: 'break_end_clock_out', undo_available: false }));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Go home, End my lunch and clock out');
    await tap('Yes, completely off duty');
    expect(heading("You're clocked out")).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });

  it('a retry that crossed 30:00 is refused with meal_relief_required: the over-30 line replaces the eyebrow, and the answer goes out with a new key', async () => {
    await boot();
    api.endBreak
      .mockRejectedValueOnce(new KioskApiError('raw', 422, 'meal_relief_required'))
      .mockResolvedValueOnce(endResult({ fully_relieved: true, qualifying_unpaid_meal: true, paid: false, duration_seconds: 1_812 }));
    // An older lunch with the 30-minute minimum, ended just before the question would show.
    const worker = onBreak('unpaid_meal', '2026-12-07T08:31:05+10:00');
    await signIn(session({ ...worker, active_break: { ...worker.active_break!, minimum_unpaid_meal_seconds: 1800 } }));
    await tap('Back to work, End my lunch');
    expect(screenName()).toBe('mealQuestion');
    const alert = screen.getByRole('alert');
    expect(alert.textContent).toBe('We need to ask about your lunch before saving.');
    expect(screen.queryByText(/^Lunch · /)).toBeNull();
    expect(screen.queryByText('raw')).toBeNull();
    expect(screen.getByText('Your lunch has NOT ended yet. Answer to end it.')).toBeTruthy();
    await tap('Yes, completely off duty');
    const [first, second] = api.endBreak.mock.calls.map(([, , params]) => params);
    expect(first.fullyRelieved).toBeUndefined();
    expect(second).toMatchObject({ fullyRelieved: true });
    expect(second.actionKey).not.toBe(first.actionKey);
    expect(screen.getByText('Lunch: 30 min · unpaid')).toBeTruthy();
  });

  it('Back returns to the on-break actions without ending the break; Exit says the break did NOT end', async () => {
    await boot();
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Back to work, End my lunch');
    fireEvent.click(screen.getByRole('button', { name: 'Back' }));
    await flush();
    expect(greeting()).toBeTruthy();
    expect(screen.getByText("You're on lunch")).toBeTruthy();
    await tap('Back to work, End my lunch');
    fireEvent.click(screen.getByRole('button', { name: 'Exit Change nothing' }));
    await flush();
    expect(screen.getByText('Your break did NOT end.')).toBeTruthy();
    expect(screen.getByText("You're still on lunch. Sign in to end it.")).toBeTruthy();
    expect(punches()).toBe(0);
  });

  it('Still here on the meal question says the break has NOT ended', async () => {
    await boot();
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Back to work, End my lunch');
    await flush(45_000);
    expect(screen.getByRole('alertdialog').textContent).toContain('Your lunch has NOT ended yet. Answer the question to end it.');
  });

  it.each<[string, Partial<KioskWorker>]>([
    ['a rest break of 25 min', onBreak('paid_rest', '2026-12-07T08:35:00+10:00')],
    ['an on-duty meal of 45 min', onBreak('on_duty_meal', '2026-12-07T08:15:00+10:00')],
  ])('never asks for %s', async (_name, worker) => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ break_type: worker.active_break?.break_type ?? 'paid_rest', paid: true }));
    await signIn(session(worker));
    await tap('Back to work, End my break');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeNull();
    expect(heading('Your break ended')).toBeTruthy();
  });
});

describe('long-break check (4.19, 11.2 #17, #18, 12 #20)', () => {
  const longMeal = () => onBreak('unpaid_meal', '2026-12-07T04:25:00+10:00', {}, LONG);

  it('states the time as a fact and asks a true yes/no question with Yes and No answers in band Q', async () => {
    await boot();
    await signIn(session(longMeal()));
    expect(screenName()).toBe('breakCheck');
    expect(screen.getByText('Please check')).toBeTruthy();
    expect(screen.getByText('Your lunch started at 4:25 AM. That was 4 hours 35 minutes ago.')).toBeTruthy();
    expect(heading('Are you still on your break?')).toBeTruthy();
    expect(screen.getByText('Tap No if you came back earlier and forgot to end your break. Your manager will fix the time.')).toBeTruthy();
    for (const name of ['Yes, still on break', 'No, I forgot to end it']) expect(bandOf(screen.getByRole('button', { name }))).toBe('Q');
    // Not chained: this check opened straight from sign-in.
    expect(document.querySelector('[data-band="Q"]')?.hasAttribute('data-chained')).toBe(false);
  });

  it('"No, I forgot to end it" → Back to work: no meal question, break_check forgot_break_end, no fully_relieved, paid for now (#17)', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ started_at: '2026-12-07T04:25:00+10:00', duration_seconds: 16_507, paid: true, fully_relieved: null }, {
      review_exceptions: LONG_REVIEW,
    }));
    await signIn(session(longMeal()));
    await tap('No, I forgot to end it');
    expect(greeting()).toBeTruthy();
    expect(screen.getByText('Your manager will fix your break time.')).toBeTruthy();
    expect(screen.getByText('Now choose: back to work, or go home.')).toBeTruthy();
    await tap('Back to work, End my lunch');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeNull();
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ breakCheck: 'forgot_break_end', breakId: '88' });
    expect(api.endBreak.mock.calls[0][2].fullyRelieved).toBeUndefined();
    expect(screen.getByText('Lunch: paid for now. Your manager will check the time.')).toBeTruthy();
    // Forgot-break recovery creates a manager review, so Undo is not offered.
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
    // The recorded end is the report time, so no length is stated.
    expect(screen.queryByText(/4 h 35 min/)).toBeNull();
  });

  it('"Yes, still on break" → Go home: no meal question, one request with break_check still_on_break, "4 h 35 min · paid for now" (#18)', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ started_at: '2026-12-07T04:25:00+10:00', duration_seconds: 16_507, paid: true, fully_relieved: null }, {
      action: 'break_end_clock_out',
      review_exceptions: LONG_REVIEW,
    }));
    await signIn(session(longMeal()));
    await tap('Yes, still on break');
    expect(screen.getByText('Your manager will check this break.')).toBeTruthy();
    expect(screen.getByText('It is longer than usual, so it stays paid for now. Now choose: back to work, or go home.')).toBeTruthy();
    await tap('Go home, End my lunch and clock out');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeNull();
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ clockOut: true, breakCheck: 'still_on_break' });
    expect(api.endBreak.mock.calls[0][2].fullyRelieved).toBeUndefined();
    expect(screen.getByText('Lunch: 4 h 35 min · paid for now. Your manager will check it.')).toBeTruthy();
  });

  it('a long rest break names the rest break in the fact', async () => {
    await boot();
    await signIn(session(onBreak('paid_rest', '2026-12-07T08:10:00+10:00', {}, { state: 'long', open_seconds: 3_000, threshold_seconds: 1_800 })));
    expect(screen.getByText('Your short break started at 8:10 AM. That was 50 minutes ago.')).toBeTruthy();
  });

  it('a meal that crossed its limit while on the question saves paid with its review, and success says paid for now', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ duration_seconds: 5_460, paid: true, fully_relieved: null, qualifying_unpaid_meal: false }, {
      review_exceptions: LONG_REVIEW,
    }));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00')));
    await tap('Back to work, End my lunch');
    await tap('Yes, completely off duty');
    expect(screen.getByText('Lunch: 1 h 31 min · paid for now. Your manager will check it.')).toBeTruthy();
    expect(screen.queryByText(/unpaid/)).toBeNull();
  });
});

describe('the chained check (4.20, 4.22)', () => {
  const staleLong = () => ({ ...onBreak('unpaid_meal', '2026-12-07T04:25:00+10:00', {}, LONG), active_shift: shift('2026-12-06T07:02:00+10:00', STALE) });

  it('"Yes, still working" on a long break opens the long-break check in the chained layout', async () => {
    await boot();
    await signIn(session(staleLong()));
    expect(heading('Are you still working?')).toBeTruthy();
    expect(screen.getByText('You clocked in on Sunday at 7:02 AM. That was 25 hours 58 minutes ago.')).toBeTruthy();
    await tap('Yes, still working');
    expect(heading('Are you still on your break?')).toBeTruthy();
    expect(document.activeElement).toBe(document.querySelector('main h1'));
    const band = document.querySelector('[data-band="Q"]') as HTMLElement;
    expect(band.hasAttribute('data-chained')).toBe(true);
    expect(band.classList.contains('k-chained')).toBe(true);
    expect(document.querySelector('main')?.classList.contains('k-wk-chained')).toBe(true);
    expect([...band.querySelectorAll('button')].map((b) => b.textContent)).toEqual(['Yes, still on break', 'No, I forgot to end it']);
    expect(punches()).toBe(0);
  });

  it('chained "Yes, still on break" → Back to work sends both check answers and no meal answer', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ started_at: '2026-12-07T04:25:00+10:00', duration_seconds: 16_507, paid: true }, {
      review_exceptions: LONG_REVIEW,
    }));
    await signIn(session(staleLong()));
    await tap('Yes, still working');
    await tap('Yes, still on break');
    expect(screen.getByText('Your manager will check this break.')).toBeTruthy();
    await tap('Back to work, End my lunch');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeNull();
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ shiftCheck: 'still_working', breakCheck: 'still_on_break' });
    expect(api.endBreak.mock.calls[0][2].fullyRelieved).toBeUndefined();
    expect(screen.getByText('Lunch: 4 h 35 min · paid for now. Your manager will check it.')).toBeTruthy();
  });

  it('chained "No, I forgot to end it" → Go home saves immediately with both answers', async () => {
    await boot();
    api.endBreak.mockResolvedValue(endResult({ paid: true }, { action: 'break_end_clock_out' }));
    await signIn(session(staleLong()));
    await tap('Yes, still working');
    await tap('No, I forgot to end it');
    await tap('Go home, End my lunch and clock out');
    expect(heading('Were you fully off duty for your whole lunch?')).toBeNull();
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    expect(api.endBreak.mock.calls[0][2]).toMatchObject({ clockOut: true, shiftCheck: 'still_working', breakCheck: 'forgot_break_end' });
    expect(screen.getByText('Lunch: paid for now. Your manager will check the time.')).toBeTruthy();
  });

  it('Exit on the chained check changes nothing', async () => {
    await boot();
    await signIn(session(staleLong()));
    await tap('Yes, still working');
    fireEvent.click(screen.getByRole('button', { name: 'Exit Change nothing' }));
    await flush();
    expect(heading('Enter your PIN')).toBeTruthy();
    expect(punches()).toBe(0);
  });
});

describe('W3 tap safety (4.22, 11.2 #20)', () => {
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

  function underFinger(): Element {
    return document.querySelector('[data-lock="fwd"]:not(:disabled)') ?? document.querySelector('.kiosk button:not(:disabled)') ?? document.body;
  }

  const meal = () => session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00'));
  const staleLong = () => session({ ...onBreak('unpaid_meal', '2026-12-07T04:25:00+10:00', {}, LONG), active_shift: shift('2026-12-06T07:02:00+10:00', STALE) });
  const longMeal = () => session(onBreak('unpaid_meal', '2026-12-07T04:25:00+10:00', {}, LONG));

  type Case = { name: string; setup: () => Promise<void>; trigger: () => Element; screen: string; sends?: number };
  const cases: Case[] = [
    { name: 'Go home (meal of 34 min) → meal question', setup: () => signIn(meal()), trigger: () => screen.getByRole('button', { name: 'Go home, End my lunch and clock out' }), screen: 'mealQuestion' },
    { name: 'the meal button → success', setup: async () => { api.startBreak.mockResolvedValue(startResult('unpaid_meal')); await signIn(); }, trigger: () => screen.getByRole('button', { name: /^Lunch,/ }), screen: 'success', sends: 1 },
    { name: '"Yes, completely off duty" → success', setup: async () => { api.endBreak.mockResolvedValue(endResult({ fully_relieved: true, qualifying_unpaid_meal: true, paid: false })); await signIn(meal()); await tap('Back to work, End my lunch'); }, trigger: () => screen.getByRole('button', { name: 'Yes, completely off duty' }), screen: 'success', sends: 1 },
    { name: 'Back on the meal question → actions', setup: async () => { await signIn(meal()); await tap('Back to work, End my lunch'); }, trigger: () => screen.getByRole('button', { name: 'Back' }), screen: 'worker' },
    { name: '"Yes, still working" on a long break → chained check', setup: () => signIn(staleLong()), trigger: () => screen.getByRole('button', { name: 'Yes, still working' }), screen: 'breakCheck' },
    { name: 'chained "No, I forgot to end it" → actions', setup: async () => { await signIn(staleLong()); await tap('Yes, still working'); }, trigger: () => screen.getByRole('button', { name: 'No, I forgot to end it' }), screen: 'worker' },
    { name: '"Yes, still on break" → actions', setup: () => signIn(longMeal()), trigger: () => screen.getByRole('button', { name: 'Yes, still on break' }), screen: 'worker' },
  ];

  for (const c of cases) {
    it.each([200, 500, 1_000, 1_200, 1_500])(`${c.name}: a second and third tap %i ms apart change nothing`, async (gap) => {
      await boot();
      await c.setup();
      await flush(INPUT_LOCK_MS);
      const before = punches();
      pointerTap(c.trigger());
      await flush();
      expect(screenName()).toBe(c.screen);
      const title = () => document.querySelector('main h1')?.textContent;
      const first = title();
      for (let i = 0; i < 2; i += 1) {
        await flush(gap);
        pointerTap(underFinger());
        await flush();
        expect(screenName()).toBe(c.screen);
      }
      expect(title()).toBe(first);
      expect(punches()).toBe(before + (c.sends ?? 0));
    });

    it(`${c.name}: a tap 2000 ms later, once the landing guard has ended, is a real tap`, async () => {
      await boot();
      api.endBreak.mockResolvedValue(endResult({}));
      api.startBreak.mockResolvedValue(startResult('unpaid_meal'));
      api.clockOut.mockResolvedValue({
        action: 'clock_out', action_key: 'k', saved: true, status: 'completed', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
        punch: { id: '1', punch_type: 'clock_out', capture_channel: 'kiosk', occurred_at: '2026-12-07T09:00:07+10:00', work_date: '2026-12-07', timezone: TZ },
        shift: shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: '2026-12-07T09:00:07+10:00', worked_seconds: 14_407 }),
      });
      await c.setup();
      await flush(INPUT_LOCK_MS);
      pointerTap(c.trigger());
      await flush();
      expect(screenName()).toBe(c.screen);
      await flush(LANDING_GUARD_MS);
      pointerTap(underFinger());
      await flush();
      expect(screenName()).not.toBe(c.screen);
    });
  }
});

// W-B2: company break options, the after-lunch question off by default, the short-lunch Undo
// hint and the optional "worked during lunch" report.
describe('break options and lunch report (W-B2)', () => {
  const option = (id: string, name: string, kind: KioskBreakType, over: Record<string, unknown> = {}) => ({
    id, company_break_type_id: id, built_in_key: null, name, kind, paid: kind !== 'unpaid_meal',
    expected_minutes: kind === 'paid_rest' ? 10 : null, ...over,
  });
  const lunchOnly = { break_types: ['unpaid_meal'] as KioskBreakType[], meal_relief_question: false };

  it('one Lunch option starts straight away, with no question wording on the button', async () => {
    await boot(['unpaid_meal']);
    api.startBreak.mockResolvedValue(startResult('unpaid_meal'));
    await signIn(session(lunchOnly));
    expect(screen.getByRole('button', { name: 'Lunch, Unpaid' })).toBeTruthy();
    await tap(/^Lunch,/);
    expect(api.startBreak).toHaveBeenCalledTimes(1);
    expect(api.startBreak.mock.calls[0][2]).toMatchObject({ breakType: 'unpaid_meal' });
    expect(screen.getByText("Lunch · unpaid. Sign in again when you're back.")).toBeTruthy();
  });

  it('a company break type sends its id', async () => {
    await boot();
    api.startBreak.mockResolvedValue(startResult('paid_rest'));
    await signIn(session({ meal_relief_question: false, break_options: [option('7', 'Smoke break', 'paid_rest'), option('8', 'Lunch', 'unpaid_meal')] }));
    await tap(/^Smoke break,/);
    expect(api.startBreak.mock.calls[0][2]).toMatchObject({ breakType: 'paid_rest', companyBreakTypeId: '7' });
  });

  it('more than three options open a paged picker', async () => {
    await boot();
    api.startBreak.mockResolvedValue(startResult('paid_rest'));
    const options = ['Coffee', 'Smoke', 'Prayer', 'Stretch', 'Phone', 'Nap'].map((name, i) => option(String(20 + i), `${name} break`, 'paid_rest'));
    await signIn(session({ meal_relief_question: false, break_options: [...options, option('30', 'Lunch', 'unpaid_meal')] }));
    expect(document.querySelectorAll('[data-kiosk-break-option]')).toHaveLength(0);
    await tap(/^Take a break/);
    expect(document.querySelector('[data-kiosk-break-pager]')).toBeTruthy();
    expect(screen.getByText(/^Page 1 of/)).toBeTruthy();
    await tap('More breaks');
    expect(screen.getByText(/^Page 2 of/)).toBeTruthy();
    await tap(/^Nap break,/);
    expect(api.startBreak.mock.calls[0][2]).toMatchObject({ companyBreakTypeId: '25' });
  });

  it('question off: ending lunch skips the question, sends no fully_relieved, and offers the report', async () => {
    await boot(['unpaid_meal']);
    api.endBreak.mockResolvedValue(endResult({ paid: false, qualifying_unpaid_meal: true }));
    const report = vi.spyOn(kioskApi, 'reportWorkedLunch').mockResolvedValue({
      lunch_report: { id: '1', shift_id: '201', break_id: '88', recorded_at: NOW, capture_channel: 'kiosk', status: 'waiting_for_manager' },
    });
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00', lunchOnly)));
    await tap('Back to work, End my lunch');
    expect(api.endBreak).toHaveBeenCalledTimes(1);
    expect(api.endBreak.mock.calls[0][2].fullyRelieved).toBeUndefined();
    expect(heading('Your lunch ended')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /^Worked during lunch\?/ }));
    await flush();
    expect(report).toHaveBeenCalledTimes(1);
    expect(report.mock.calls[0][2]).toMatchObject({ breakId: '88' });
    expect(document.querySelector('[data-kiosk-worked-lunch="sent"]')).toBeTruthy();
    // The report keeps the success screen up for 30s, not the plain 15s.
    await flush(20_000);
    expect(heading('Your lunch ended')).toBeTruthy();
  });

  it('once the worker reports working through the lunch, Undo is gone', async () => {
    await boot(['unpaid_meal']);
    api.endBreak.mockResolvedValue(endResult({ paid: false, qualifying_unpaid_meal: true }));
    vi.spyOn(kioskApi, 'reportWorkedLunch').mockResolvedValue({
      lunch_report: { id: '1', shift_id: '201', break_id: '88', recorded_at: NOW, capture_channel: 'kiosk', status: 'waiting_for_manager' },
    });
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00', lunchOnly)));
    await tap('Back to work, End my lunch');
    expect(screen.getByRole('button', { name: 'Undo' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /^Worked during lunch\?/ }));
    await flush();
    expect(document.querySelector('[data-kiosk-worked-lunch="sent"]')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Undo' })).toBeNull();
  });

  it('a failed Undo keeps the session while the lunch report is still offered (review 2, point 3)', async () => {
    await boot(['unpaid_meal']);
    api.endBreak.mockResolvedValue(endResult({ paid: false, qualifying_unpaid_meal: true }));
    vi.spyOn(kioskApi, 'undoAction').mockRejectedValue(new KioskApiError('expired', 409, 'undo_window_expired'));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00', lunchOnly)));
    await tap('Back to work, End my lunch');
    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    await flush();
    expect(screen.getByRole('alert').textContent).toContain('Too late to undo here');
    expect(screen.getByRole('button', { name: /^Worked during lunch\?/ })).toBeTruthy();
    expect(vi.mocked(kioskApi.endSession)).not.toHaveBeenCalled();
    await tap('Done');
    expect(vi.mocked(kioskApi.endSession)).toHaveBeenCalledTimes(1);
  });

  it('(b) after a sleep, the lunch report is gone with the success screen: nobody can send it as the last worker (final review, item 1)', async () => {
    await boot(['unpaid_meal']);
    api.endBreak.mockResolvedValue(endResult({ paid: false, qualifying_unpaid_meal: true }));
    const report = vi.spyOn(kioskApi, 'reportWorkedLunch');
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:26:00+10:00', lunchOnly)));
    await tap('Back to work, End my lunch');
    expect(screen.getByRole('button', { name: /^Worked during lunch\?/ })).toBeTruthy();
    try {
      for (const state of ['hidden', 'visible'] as const) {
        Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => state });
        document.dispatchEvent(new Event('visibilitychange'));
      }
      await flush();
      expect(heading('Enter your PIN')).toBeTruthy();
      expect(screen.queryByRole('button', { name: /^Worked during lunch\?/ })).toBeNull();
      expect(document.body.textContent).not.toContain('Luis');
      expect(report).not.toHaveBeenCalled();
      expect(vi.mocked(kioskApi.endSession)).toHaveBeenCalledTimes(1);
    } finally {
      Reflect.deleteProperty(document, 'visibilityState');
    }
  });

  it('a lunch under two minutes says Undo keeps you on lunch', async () => {
    await boot(['unpaid_meal']);
    api.endBreak.mockResolvedValue(endResult({ paid: false, started_at: '2026-12-07T08:59:20+10:00', duration_seconds: 47 }));
    await signIn(session(onBreak('unpaid_meal', '2026-12-07T08:59:20+10:00', lunchOnly)));
    await tap('Back to work, End my lunch');
    const hint = document.querySelector('[data-kiosk-undo-hint="short-lunch"]');
    expect(hint?.textContent).toMatch(/Tapped by mistake\? Tap Undo to stay on lunch/);
  });

  it('a reportable lunch from today is offered at the next sign-in', async () => {
    await boot(['unpaid_meal']);
    const report = vi.spyOn(kioskApi, 'reportWorkedLunch').mockRejectedValue(
      new KioskApiError('Ask your manager to mark this lunch paid.', 409, 'payroll_applied'),
    );
    await signIn(session({
      ...lunchOnly,
      reportable_lunches: [{ break_id: '61', shift_id: '201', label: 'Lunch', started_at: '2026-12-07T06:00:00+10:00', ended_at: '2026-12-07T06:30:00+10:00', duration_seconds: 1800 }],
    }));
    const button = screen.getByRole('button', { name: /^Worked during lunch\?/ });
    expect(button.closest('[data-kiosk-recent-lunch]')).toBeTruthy();
    fireEvent.click(button);
    await flush();
    expect(report.mock.calls[0][2]).toMatchObject({ breakId: '61' });
    expect(screen.getByText('Ask your manager to mark this lunch paid.')).toBeTruthy();
    expect(punches()).toBe(0);
  });
});
