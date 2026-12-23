// @vitest-environment jsdom
// The landing map (kiosk spec 4.22) as data. After any tap that changes the screen, no
// enabled control on the new screen may sit where that tap landed, except a control that
// undoes or cancels the step (Back, Cancel, Previous jobs, and Exit right after Continue).
//
// LANDING_MAP is the list PR E1's Playwright overlap spec measures at the five viewports
// (11.4): each entry names the trigger, the screen it opens and the controls allowed at its
// spot. Here, without layout, every transition is driven through the real KioskScreen and
// checked by band: the trigger must sit in the band the map says, and the new screen may
// hold nothing enabled in an overlapping band except the allowed controls.
import { act, cleanup, fireEvent, render } from '@testing-library/react';
import { createElement } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  type KioskSessionResponse,
  type KioskShiftSummary,
  type KioskWorker,
} from '../kiosk-api';
import { INPUT_LOCK_MS } from './tapGuard';

/** Where a control sits. Bands A, Q and B are the worker screens' action zone (4.22). */
export type Spot =
  | 'A' | 'A:pager-l' | 'A:pager-r'
  | 'Q' | 'Q:chained'
  | 'B:l' | 'B:r' | 'B:full'
  | 'safe' | 'header' | 'header:l' | 'dialog:yes' | 'dialog:exit'
  | 'idle:continue' | 'idle:keypad' | 'info';

export interface LandingTransition {
  id: string;
  /** data-kiosk-screen of the screen the tap is on, and of the one it opens. */
  from: string;
  to: string;
  /** A selector for the trigger, for the E2E spec. */
  trigger: string;
  spot: Spot;
  /** Selectors of the only controls allowed at the trigger's spot on the new screen. */
  allowed: string[];
  /** Viewports where layout alone can't separate and the landing guard covers it (revision 5 changelog). */
  guardCovered?: string[];
  /** The PR that owns the destination screen's final layout, when it isn't W2. */
  owner?: 'W3';
}

const EXIT = '[data-kiosk-exit]';
const SHORT_PHONE = ['375x667'];
const PHONES = ['390x844+40%', '375x667'];

export const LANDING_MAP: LandingTransition[] = [
  { id: 'continue→actions', from: 'idle', to: 'worker', trigger: '[data-kiosk-continue]', spot: 'idle:continue', allowed: [EXIT] },
  { id: 'continue→shiftCheck', from: 'idle', to: 'shiftCheck', trigger: '[data-kiosk-continue]', spot: 'idle:continue', allowed: [EXIT] },
  { id: 'continue→lost clock-in', from: 'idle', to: 'worker', trigger: '[data-kiosk-continue]', spot: 'idle:continue', allowed: [EXIT], guardCovered: ['375x667+40%'] },
  { id: 'clockOut(short)→shortCheck', from: 'worker', to: 'shortCheck', trigger: '[data-kiosk-action="clockOut"]', spot: 'A', allowed: [], guardCovered: PHONES },
  { id: 'backToWork(meal)→mealQuestion', from: 'worker', to: 'mealQuestion', trigger: '[data-kiosk-action="endBreak"]', spot: 'A', allowed: [], owner: 'W3', guardCovered: PHONES },
  { id: 'goHome(meal)→mealQuestion', from: 'worker', to: 'mealQuestion', trigger: '[data-kiosk-action="endBreakOut"]', spot: 'A', allowed: [], owner: 'W3', guardCovered: PHONES },
  { id: 'stillWorking→actions', from: 'shiftCheck', to: 'worker', trigger: '[data-kiosk-answer="still_working"]', spot: 'Q', allowed: [], guardCovered: SHORT_PHONE },
  { id: 'stillWorking(long break)→breakCheck', from: 'shiftCheck', to: 'breakCheck', trigger: '[data-kiosk-answer="still_working"]', spot: 'Q', allowed: [], owner: 'W3', guardCovered: PHONES },
  { id: 'stillOnBreak→actions', from: 'breakCheck', to: 'worker', trigger: '[data-kiosk-answer="still_on_break"]', spot: 'Q', allowed: [] },
  { id: 'forgotBreak→actions', from: 'breakCheck', to: 'worker', trigger: '[data-kiosk-answer="forgot_break_end"]', spot: 'Q', allowed: [] },
  { id: 'goBack(short)→actions', from: 'shortCheck', to: 'worker', trigger: '[data-kiosk-answer="back"]', spot: 'Q', allowed: [] },
  { id: 'back(mealQuestion)→actions', from: 'mealQuestion', to: 'worker', trigger: '[data-kiosk-back]', spot: 'B:l', allowed: [], owner: 'W3' },
  { id: 'chainedStillOnBreak→actions', from: 'breakCheck', to: 'worker', trigger: '[data-chained] [data-kiosk-answer="still_on_break"]', spot: 'Q:chained', allowed: [], owner: 'W3', guardCovered: ['375x667+40%'] },
  { id: 'chainedForgotBreak→actions', from: 'breakCheck', to: 'worker', trigger: '[data-chained] [data-kiosk-answer="forgot_break_end"]', spot: 'Q:chained', allowed: [], owner: 'W3', guardCovered: SHORT_PHONE },
  // Switch work with one other job asks first; Switch and Cancel sit in band Q.
  { id: 'switchTo(one job)→confirm', from: 'worker', to: 'switchWork', trigger: '[data-kiosk-action="switchWork"]', spot: 'A', allowed: [] },
  { id: 'cancel(switch)→actions', from: 'switchWork', to: 'worker', trigger: '[data-kiosk-answer="cancel"]', spot: 'Q', allowed: [], guardCovered: ['667x375+40%'] },
  { id: 'switch→switched', from: 'switchWork', to: 'switchWork', trigger: '[data-kiosk-answer="switch"]', spot: 'Q', allowed: [] },
  { id: 'moreJobs→page 2', from: 'worker', to: 'worker', trigger: '[data-kiosk-page="next"]', spot: 'A:pager-r', allowed: ['[data-kiosk-page="prev"]'] },
  // Direct 1-tap immediate saves: actions in band A or answers in band Q go straight to success (band B holds Undo / Done).
  { id: 'clockIn→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="clockIn"]', spot: 'A', allowed: [] },
  { id: 'tile→success', from: 'worker', to: 'success', trigger: '[data-kiosk-tile]', spot: 'A', allowed: [] },
  { id: 'clockOut→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="clockOut"]', spot: 'A', allowed: [] },
  { id: 'clockOut→saveFailed', from: 'worker', to: 'saveFailed', trigger: '[data-kiosk-action="clockOut"]', spot: 'A', allowed: ['[data-kiosk-action="retry"]'] },
  { id: 'startRestBreak→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="startRestBreak"]', spot: 'A', allowed: [] },
  { id: 'startMealBreak→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="startMealBreak"]', spot: 'A', allowed: [] },
  { id: 'startBreak(one type)→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="startRestBreak"]', spot: 'A', allowed: [] },
  { id: 'backToWork→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="endBreak"]', spot: 'A', allowed: [] },
  { id: 'goHome→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="endBreakOut"]', spot: 'A', allowed: [] },
  { id: 'leaving→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="leaving"]', spot: 'A', allowed: [] },
  { id: 'clockOutAnyway→success', from: 'shortCheck', to: 'success', trigger: '[data-kiosk-answer="anyway"]', spot: 'Q', allowed: [] },
  { id: 'forgotOut→success', from: 'shiftCheck', to: 'success', trigger: '[data-kiosk-answer="forgot_clock_out"]', spot: 'Q', allowed: [] },
  { id: 'forgotOut(on break)→success', from: 'shiftCheck', to: 'success', trigger: '[data-kiosk-answer="forgot_clock_out"]', spot: 'Q', allowed: [], guardCovered: ['390x844+40%'] },
  { id: 'mealAnswer→success', from: 'mealQuestion', to: 'success', trigger: '[data-kiosk-answer="no-work"]', spot: 'Q', allowed: [], owner: 'W3' },
  { id: 'mealAnswer(go home)→success', from: 'mealQuestion', to: 'success', trigger: '[data-kiosk-answer="some-work"]', spot: 'Q', allowed: [], owner: 'W3', guardCovered: ['390x844+40%'] },
  { id: 'goHome(long break)→success', from: 'worker', to: 'success', trigger: '[data-kiosk-action="endBreakOut"]', spot: 'A', allowed: [] },
  { id: 'undo→actions', from: 'success', to: 'worker', trigger: '[data-kiosk-undo]', spot: 'B:l', allowed: [] },
  { id: 'done→idle', from: 'success', to: 'idle', trigger: '[data-kiosk-done]', spot: 'B:r', allowed: [], guardCovered: ['375x667+40%'] },
  { id: 'newShift→actions', from: 'success', to: 'worker', trigger: '[data-kiosk-new-shift]', spot: 'B:l', allowed: [] },
  { id: 'exit→idle', from: 'worker', to: 'idle', trigger: EXIT, spot: 'B:r', allowed: [] },
  { id: 'exit(mealQuestion)→idle', from: 'mealQuestion', to: 'idle', trigger: EXIT, spot: 'B:r', allowed: [], owner: 'W3' },
  { id: 'notMe→idle', from: 'worker', to: 'idle', trigger: '.k-hdr-btn', spot: 'header', allowed: [] },
  { id: 'failedExit→idle', from: 'saveFailed', to: 'idle', trigger: EXIT, spot: 'B:full', allowed: [] },
  { id: 'unconfirmedExit→idle', from: 'unconfirmed', to: 'idle', trigger: EXIT, spot: 'B:full', allowed: [] },
  { id: 'stillHereExit→idle', from: 'worker', to: 'idle', trigger: '.k-dialog .k-dialog-exit', spot: 'dialog:exit', allowed: [] },
  { id: 'stillHereYes→worker', from: 'worker', to: 'worker', trigger: '.k-dialog .k-btn-ink', spot: 'dialog:yes', allowed: [] },
];

/** The band a control sits in, read from the DOM's landing-map markers. */
export function spotOf(el: Element): Spot {
  if (el.closest('.k-dialog')) return el.classList.contains('k-dialog-exit') ? 'dialog:exit' : 'dialog:yes';
  // The manager control keeps to the header's left; tokens.css and the landing spec hold it there.
  if (el.matches('.k-hdr-mgr')) return 'header:l';
  if (el.closest('.k-hdr')) return 'header';
  if (el.matches('[data-kiosk-continue]')) return 'idle:continue';
  if (el.closest('[data-kiosk-keypad]')) return 'idle:keypad';
  if (el.closest('[data-kiosk-zone="safe"]')) return 'safe';
  const b = el.closest('[data-band="B"]');
  if (b) return el.closest('.k-slot-l') ? 'B:l' : el.closest('.k-slot-r') ? 'B:r' : 'B:full';
  const q = el.closest('[data-band="Q"]');
  if (q) return q.hasAttribute('data-chained') ? 'Q:chained' : 'Q';
  if (el.closest('.k-pager')) return el.parentElement?.firstElementChild === el ? 'A:pager-l' : 'A:pager-r';
  if (el.closest('[data-band="A"]')) return 'A';
  return 'info';
}

const OVERLAPS: Record<Spot, Spot[]> = {
  A: ['A', 'A:pager-l', 'A:pager-r', 'idle:keypad'],
  // A page keeps its full height, so the tiles never move under the pager row (4.7).
  'A:pager-l': ['A:pager-l', 'idle:keypad'],
  'A:pager-r': ['A:pager-r', 'idle:keypad'],
  Q: ['Q', 'idle:keypad'],
  // The chained long-break check puts its one row where no first answer was: the lower slot on tablets,
  // lifted on phones; at 375×667 the question text leaves no free row and the landing guard covers it.
  'Q:chained': ['Q:chained'],
  'B:l': ['B:l', 'B:full', 'idle:continue'],
  'B:r': ['B:r', 'B:full', 'idle:continue'],
  'B:full': ['B:l', 'B:r', 'B:full', 'idle:continue'],
  'idle:continue': ['B:l', 'B:r', 'B:full', 'idle:continue'],
  'idle:keypad': ['A', 'A:pager-l', 'A:pager-r', 'Q', 'idle:keypad'],
  safe: ['safe'],
  header: ['header'],
  'header:l': ['header:l'],
  'dialog:yes': ['dialog:yes'],
  'dialog:exit': ['dialog:exit', 'B:l', 'B:r', 'B:full', 'idle:continue'],
  info: ['info'],
};

// ----- A driver for each transition, through the real KioskScreen -----

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T09:00:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};
const CATS = Array.from({ length: 8 }, (_, i) => ({ id: String(40 + i), name: `Job ${i + 1}`, code: null }));

function shift(at: string, over: Partial<KioskShiftSummary> = {}): KioskShiftSummary {
  return {
    id: '201', status: 'working', timezone: TZ, clocked_in_at: at, clocked_out_at: null, clock_in_work_date: at.slice(0, 10),
    clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false, worked_seconds: null, open_check: { state: 'ok' }, ...over,
  };
}
function sessionFor(worker: Partial<KioskWorker>, grantSeconds = 1_200): KioskSessionResponse {
  return {
    session_token: 'ses', expires_at: '2026-12-07T09:02:00+10:00', ttl_seconds: 120, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      display_name: 'Luis R.', status: 'clocked_out', active_shift: null, active_break: null, last_action_problem: null,
      assignment_version: 3, allowed_work_categories: CATS, break_types: ['paid_rest', 'unpaid_meal'], meal_relief_question: true, ...worker,
    },
    session_max_expires_at: '2026-12-07T09:15:00+10:00',
    commit_grant: { token: 'g', expires_at: new Date(Date.parse(NOW) + grantSeconds * 1000).toISOString() },
  };
}
const W = {
  out: {} as Partial<KioskWorker>,
  outOne: { allowed_work_categories: [] } as Partial<KioskWorker>,
  lost: { last_action_problem: { state: 'not_saved', action_kind: 'clock_in', at: '2026-12-07T01:00:00+10:00', can_report_leaving: true } } as Partial<KioskWorker>,
  working: { status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00') } as Partial<KioskWorker>,
  twoJobs: {
    status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00'), allowed_work_categories: CATS.slice(0, 2),
    work_switch: { current_work_category: { id: '40', name: 'Job 1' }, segment_started_at: '2026-12-07T05:00:00+10:00', min_segment_seconds: 60 },
  } as Partial<KioskWorker>,
  workingOneBreak: { status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00'), break_types: ['paid_rest'] } as Partial<KioskWorker>,
  short: { status: 'working', active_shift: shift('2026-12-07T08:48:00+10:00') } as Partial<KioskWorker>,
  stale: { status: 'working', active_shift: shift('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_000, occurrence: null } }) } as Partial<KioskWorker>,
  meal: {
    status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'),
    active_break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T08:26:00+10:00', open_check: { state: 'ok' } },
  } as Partial<KioskWorker>,
  rest: {
    status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'),
    active_break: { id: '88', break_type: 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', open_check: { state: 'ok' } },
  } as Partial<KioskWorker>,
  longBreak: {
    status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'),
    active_break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T04:25:00+10:00', open_check: { state: 'long', open_seconds: 16_500, threshold_seconds: 5_400 } },
  } as Partial<KioskWorker>,
  staleLongBreak: {
    status: 'on_break', active_shift: shift('2026-12-06T07:02:00+10:00', { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_000, occurrence: null } }),
    active_break: { id: '88', break_type: 'unpaid_meal', started_at: '2026-12-07T04:25:00+10:00', open_check: { state: 'long', open_seconds: 16_500, threshold_seconds: 5_400 } },
  } as Partial<KioskWorker>,
};

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}
const q = (sel: string) => document.querySelector(sel) as HTMLElement | null;
async function click(sel: string) {
  await flush(INPUT_LOCK_MS);
  const el = q(sel);
  if (!el) throw new Error(`no ${sel} on ${q('main')?.getAttribute('data-kiosk-screen')}`);
  fireEvent.click(el);
  await flush();
}
const screenName = () => q('main')?.getAttribute('data-kiosk-screen') ?? '';

let failNetwork = false;
async function boot(worker: Partial<KioskWorker>, grantSeconds?: number) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device, timezone: TZ, server_now: NOW, local_date: '2026-12-07', identification: { mode: 'pin_only', pin_length: 6 },
    break_types: ['paid_rest', 'unpaid_meal'], lock: { state: 'open' }, renew_by: device.expires_at, phone_clock_allowed: true,
  });
  vi.spyOn(kioskApi, 'startSession').mockResolvedValue(sessionFor(worker, grantSeconds));
  for (const name of ['endSession', 'sendIntent', 'cancelIntent', 'reportFailed'] as const) vi.spyOn(kioskApi, name).mockResolvedValue({} as never);
  const result = {
    action: 'clock_in', action_key: 'k', saved: true, status: 'working', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
    punch: { id: '1', punch_type: 'clock_in', capture_channel: 'kiosk', occurred_at: NOW, work_date: '2026-12-07', timezone: TZ },
    break: { id: '88', break_type: 'paid_rest', started_at: NOW, ended_at: NOW, duration_seconds: 600, paid: true, qualifying_unpaid_meal: false },
    shift: shift(NOW, { clocked_out_at: NOW }),
    next_session: { token: 'ses2', expires_at: '2026-12-07T09:02:00+10:00', session_max_expires_at: '2026-12-07T09:15:00+10:00', commit_grant: { token: 'g2', expires_at: '2026-12-07T09:20:00+10:00' } },
  };
  // Only a forgotten clock-out hands back a fresh session (8.10).
  const punch = (action: string) => (_device: string, _session: string | null, params: { shiftCheck?: string }) => {
    if (failNetwork) return Promise.reject(new TypeError('Network request failed'));
    const { next_session: next, ...rest } = result;
    return Promise.resolve({ ...rest, action, ...(params?.shiftCheck === 'forgot_clock_out' ? { next_session: next } : {}) } as never);
  };
  for (const [name, action] of [['clockIn', 'clock_in'], ['clockOut', 'clock_out'], ['startBreak', 'break_start'], ['endBreak', 'break_end'], ['reportLeaving', 'leaving']] as const) {
    vi.spyOn(kioskApi, name).mockImplementation(punch(action) as never);
  }
  vi.spyOn(kioskApi, 'switchWorkCategory').mockResolvedValue({
    action: 'switch_work_category', action_key: 'k', saved: true,
    switch: {
      id: '900', sequence_number: 1, from_work_category_id: '40', from_work_category_name: 'Job 1',
      to_work_category_id: '41', to_work_category_name: 'Job 2', switched_at: NOW, capture_channel: 'kiosk',
    },
    work_switch: { current_work_category: { id: '41', name: 'Job 2' }, segment_started_at: NOW, min_segment_seconds: 60 },
  });
  vi.spyOn(kioskApi, 'undoAction').mockResolvedValue({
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
  render(createElement(KioskScreen));
  await flush();
}
async function signIn() {
  for (const d of '246813') {
    fireEvent.click(document.querySelector(`[data-key="${d}"]`) as Element);
    vi.advanceTimersByTime(200);
  }
}

type Driver = { worker: Partial<KioskWorker>; reach?: () => Promise<void>; network?: 'down'; grantSeconds?: number };
const signedIn = async () => { await signIn(); await click('[data-kiosk-continue]'); };
const counting = (sel: string) => async () => { await signedIn(); await click(sel); };

const DRIVERS: Record<string, Driver> = {
  'continue→actions': { worker: W.out, reach: signIn },
  'continue→shiftCheck': { worker: W.stale, reach: signIn },
  'continue→lost clock-in': { worker: W.lost, reach: signIn },
  'clockOut(short)→shortCheck': { worker: W.short, reach: signedIn },
  'backToWork(meal)→mealQuestion': { worker: W.meal, reach: signedIn },
  'goHome(meal)→mealQuestion': { worker: W.meal, reach: signedIn },
  'stillWorking→actions': { worker: W.stale, reach: signedIn },
  'stillWorking(long break)→breakCheck': { worker: W.staleLongBreak, reach: signedIn },
  'stillOnBreak→actions': { worker: W.longBreak, reach: signedIn },
  'forgotBreak→actions': { worker: W.longBreak, reach: signedIn },
  'goBack(short)→actions': { worker: W.short, reach: counting('[data-kiosk-action="clockOut"]') },
  'back(mealQuestion)→actions': { worker: W.meal, reach: counting('[data-kiosk-action="endBreak"]') },
  'chainedStillOnBreak→actions': { worker: W.staleLongBreak, reach: counting('[data-kiosk-answer="still_working"]') },
  'chainedForgotBreak→actions': { worker: W.staleLongBreak, reach: counting('[data-kiosk-answer="still_working"]') },
  'switchTo(one job)→confirm': { worker: W.twoJobs, reach: signedIn },
  'cancel(switch)→actions': { worker: W.twoJobs, reach: counting('[data-kiosk-action="switchWork"]') },
  'switch→switched': { worker: W.twoJobs, reach: counting('[data-kiosk-action="switchWork"]') },
  'moreJobs→page 2': { worker: W.out, reach: signedIn },
  'clockIn→success': { worker: W.outOne, reach: signedIn },
  'tile→success': { worker: W.out, reach: signedIn },
  'clockOut→success': { worker: W.working, reach: signedIn },
  'clockOut→saveFailed': { worker: W.working, network: 'down', reach: signedIn },
  'startRestBreak→success': { worker: W.working, reach: signedIn },
  'startMealBreak→success': { worker: W.working, reach: signedIn },
  'startBreak(one type)→success': { worker: W.workingOneBreak, reach: signedIn },
  'backToWork→success': { worker: W.rest, reach: signedIn },
  'goHome→success': { worker: W.rest, reach: signedIn },
  'leaving→success': { worker: W.lost, reach: signedIn },
  'clockOutAnyway→success': { worker: W.short, reach: counting('[data-kiosk-action="clockOut"]') },
  'forgotOut→success': { worker: W.stale, reach: signedIn },
  'forgotOut(on break)→success': { worker: W.staleLongBreak, reach: signedIn },
  'mealAnswer→success': { worker: W.meal, reach: counting('[data-kiosk-action="endBreak"]') },
  'mealAnswer(go home)→success': { worker: W.meal, reach: counting('[data-kiosk-action="endBreakOut"]') },
  'goHome(long break)→success': { worker: W.longBreak, reach: counting('[data-kiosk-answer="still_on_break"]') },
  'undo→actions': { worker: W.working, reach: counting('[data-kiosk-action="clockOut"]') },
  'done→idle': { worker: W.working, reach: counting('[data-kiosk-action="clockOut"]') },
  'newShift→actions': { worker: W.stale, reach: counting('[data-kiosk-answer="forgot_clock_out"]') },
  'exit→idle': { worker: W.working, reach: signedIn },
  'exit(mealQuestion)→idle': { worker: W.meal, reach: counting('[data-kiosk-action="endBreak"]') },
  'notMe→idle': { worker: W.working, reach: signedIn },
  'failedExit→idle': { worker: W.working, network: 'down', reach: counting('[data-kiosk-action="clockOut"]') },
  'unconfirmedExit→idle': {
    worker: W.working,
    network: 'down',
    grantSeconds: 20,
    reach: async () => { await counting('[data-kiosk-action="clockOut"]')(); await flush(20_000); },
  },
  'stillHereExit→idle': { worker: W.working, reach: async () => { await signedIn(); await flush(45_000); } },
  'stillHereYes→worker': { worker: W.working, reach: async () => { await signedIn(); await flush(45_000); } },
};

function enabledControls(): Element[] {
  return [...document.querySelectorAll('.kiosk button:not(:disabled), .kiosk summary')];
}

describe('the landing map (4.22, 12 #8)', () => {
  beforeEach(() => {
    window.localStorage.clear();
    vi.restoreAllMocks();
    failNetwork = false;
  });
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it('has a driver for every transition, and lists every immediate-save trigger', () => {
    expect(Object.keys(DRIVERS).sort()).toEqual(LANDING_MAP.map((t) => t.id).sort());
    expect(LANDING_MAP.filter((t) => t.to === 'success').length).toBeGreaterThanOrEqual(14);
  });

  it.each(LANDING_MAP.map((t) => [t.id, t] as const))('%s: the tap lands on nothing but an allowed control', async (_id, transition) => {
    const driver = DRIVERS[transition.id];
    await boot(driver.worker, driver.grantSeconds);
    failNetwork = driver.network === 'down';
    await driver.reach?.();
    expect(screenName()).toBe(transition.from);
    const trigger = q(transition.trigger);
    expect(trigger, `${transition.trigger} on ${transition.from}`).not.toBeNull();
    expect(spotOf(trigger as Element)).toBe(transition.spot);

    await click(transition.trigger);
    expect(screenName()).toBe(transition.to);
    const clash = enabledControls().filter((el) => OVERLAPS[transition.spot].includes(spotOf(el)))
      .filter((el) => !transition.allowed.some((sel) => el.matches(sel)));
    expect(clash.map((el) => `${spotOf(el)}: ${el.textContent}`)).toEqual([]);
  });
});
