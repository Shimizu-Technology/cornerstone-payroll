// Fixtures for the redesigned time clock specs (kiosk spec 11.4). "Harbor Finch
// Kitchen" and everyone in it are made up; the shapes follow
// web/src/employee/kiosk-api.ts. Every /api/v1/kiosk/* call is answered here, so
// the specs never reach a server or a real company.
//
// Time runs on Playwright's fake clock, paused: the 1 s forward lock, the 2 s
// landing guard, the 5 s countdown and the 45 s "Still here?" move only when a
// spec calls `advance`, so the runs are fast and every tap gap is exact.
//
// Nothing reaches the internet: Google Fonts is answered from e2e/fonts, so the
// text measures the same on every machine and no CDN change can move a label.
import { expect, test, type BrowserContext, type Page, type Route } from '@playwright/test';
import { serveFonts } from './helpers/google-fonts';
import { pseudoize } from '../src/employee/kiosk/i18n';
import { STRINGS, type StringKey } from '../src/employee/kiosk/strings.en';

/** The kiosk projects' baseURL is the employee dev server (playwright.config.ts). */
export const KIOSK_PATH = '/kiosk';
export const DEVICE_TOKEN_KEY = 'cornerstone_kiosk_device_token';
export const DEVICE_TOKEN = 'e2e-device-token';
export const SESSION_TOKEN = 'e2e-session-token';
export const COMMIT_GRANT = 'e2e-commit-grant';
export const PIN = '246813';

export const TZ = 'Pacific/Guam';
export const NOW = '2026-12-07T09:00:00+10:00';
const NOW_MS = Date.parse(NOW);
const iso = (offsetMs: number) => new Date(NOW_MS + offsetMs).toISOString();

/** The five sizes of spec 11.4; `tablet` decides which project runs them. */
export const VIEWPORTS = [
  { name: '1180x820', width: 1180, height: 820, tablet: true },
  { name: '820x1180', width: 820, height: 1180, tablet: true },
  { name: '1024x672', width: 1024, height: 672, tablet: true },
  { name: '390x844', width: 390, height: 844, tablet: false },
  { name: '375x667', width: 375, height: 667, tablet: false },
] as const;
export type Viewport = (typeof VIEWPORTS)[number];

/**
 * Every size the time clock must fit with no page scroll (the layout spec): the five above, phones
 * upright and turned sideways, and tablets both ways. `tablet` picks the project as above.
 */
export const FIT_VIEWPORTS = [
  ...VIEWPORTS,
  { name: '430x932', width: 430, height: 932, tablet: false },
  { name: '667x375', width: 667, height: 375, tablet: false },
  { name: '844x390', width: 844, height: 390, tablet: false },
  { name: '932x430', width: 932, height: 430, tablet: false },
  { name: '768x1024', width: 768, height: 1024, tablet: true },
  { name: '1024x768', width: 1024, height: 768, tablet: true },
  { name: '1366x1024', width: 1366, height: 1024, tablet: true },
] as const;
export type FitViewport = (typeof FIT_VIEWPORTS)[number];

/**
 * What a device actually shows in Safari with its toolbars up (the sizes Leon saw on his iPhone),
 * plus a short landscape tablet window. The layout spec checks them at normal text.
 */
export const SAFARI_VIEWPORTS = [
  { name: '375x555', width: 375, height: 555, tablet: false },
  { name: '390x664', width: 390, height: 664, tablet: false },
  { name: '667x325', width: 667, height: 325, tablet: false },
  { name: '812x325', width: 812, height: 325, tablet: false },
  { name: '844x340', width: 844, height: 340, tablet: false },
  { name: '768x920', width: 768, height: 920, tablet: true },
  { name: '900x540', width: 900, height: 540, tablet: true },
] as const;
export type SafariViewport = (typeof SAFARI_VIEWPORTS)[number];

/** The landing map and tap matrix run at the five sizes and on phones turned sideways. */
export const LANDING_VIEWPORTS = [
  ...VIEWPORTS,
  { name: '667x375', width: 667, height: 375, tablet: false },
  { name: '844x390', width: 844, height: 390, tablet: false },
] as const;
export type LandingViewport = (typeof LANDING_VIEWPORTS)[number];

/** Normal text, and +40% text through the dev-only pseudo-locale (`?kioskPseudo=1`, kiosk spec 9). */
export const TEXT_SIZES = [
  { name: 'normal', pseudo: false },
  { name: '+40%', pseudo: true },
] as const;
export type TextSize = (typeof TEXT_SIZES)[number];

/** Tags the projects grep on: kiosk-tablet, kiosk-phone, and kiosk-ipad-webkit (1180×820 only). */
export function viewportTag(vp: { name: string; tablet: boolean }): string {
  return vp.tablet ? (vp.name === '1180x820' ? '@kiosk-tablet @kiosk-ipad' : '@kiosk-tablet') : '@kiosk-phone';
}

const device = {
  id: '10',
  name: 'Counter Tablet',
  company_name: 'Harbor Finch Kitchen',
  site_id: '5',
  site_name: 'Kitchen Main',
  timezone: TZ,
  paired_at: '2026-12-01T08:00:00+10:00',
  expires_at: '2027-01-04T08:00:00+10:00',
};

const CATEGORY_NAMES = ['Line cook', 'Prep', 'Dish', 'Host', 'Server', 'Bar', 'Expo', 'Runner'];
const CATEGORIES = CATEGORY_NAMES.map((name, i) => ({ id: String(40 + i), name, code: null }));

function shift(clockedInAt: string, over: Record<string, unknown> = {}) {
  return {
    id: '201',
    status: 'working',
    timezone: TZ,
    clocked_in_at: clockedInAt,
    clocked_out_at: null,
    clock_in_work_date: clockedInAt.slice(0, 10),
    clock_out_work_date: null,
    workweek_started_on: '2026-12-06',
    crosses_midnight: false,
    worked_seconds: null,
    open_check: { state: 'ok' },
    ...over,
  };
}

const stale = { open_check: { state: 'stale', reason: 'elapsed', open_seconds: 93_000, occurrence: null } };
// A meal started 4 h 35 min before NOW (spec 11.4 #7).
const longBreak = {
  id: '88',
  break_type: 'unpaid_meal',
  started_at: '2026-12-07T04:25:00+10:00',
  open_check: { state: 'long', open_seconds: 16_500, threshold_seconds: 5_400 },
};
const breakAt = (type: string, startedAt: string) => ({ id: '88', break_type: type, started_at: startedAt, open_check: { state: 'ok' } });

/** The worker the session hands back, per scenario. */
export const WORKERS = {
  out: {},
  outOne: { allowed_work_categories: [] },
  lost: { last_action_problem: { state: 'not_saved', action_kind: 'clock_in', at: '2026-12-07T01:00:00+10:00', can_report_leaving: true } },
  working: { status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00') },
  workingOneBreak: { status: 'working', active_shift: shift('2026-12-07T05:00:00+10:00'), break_types: ['paid_rest'] },
  short: { status: 'working', active_shift: shift('2026-12-07T08:48:00+10:00') },
  stale: { status: 'working', active_shift: shift('2026-12-06T07:02:00+10:00', stale) },
  meal: { status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: breakAt('unpaid_meal', '2026-12-07T08:26:00+10:00') },
  rest: { status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: breakAt('paid_rest', '2026-12-07T08:50:00+10:00') },
  longBreak: { status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: longBreak },
  staleLongBreak: { status: 'on_break', active_shift: shift('2026-12-06T07:02:00+10:00', stale), active_break: longBreak },
  // Clocked in on Line cook with seven other jobs: Switch work is offered (AP-2).
  workingSwitch: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T05:00:00+10:00', min_segment_seconds: 60 },
  },
  // The same, 20 s after the last switch: the first-minute wait (AP-2).
  workingSwitchWait: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    work_switch: { current_work_category: { id: '41', name: 'Prep' }, segment_started_at: '2026-12-07T08:59:40+10:00', min_segment_seconds: 60 },
  },
  // "I stopped earlier" (AP-2b): clocked in at 5:00 AM; the server's earliest stop is clock-in.
  workingEarly: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    stop_earlier: { earliest_stop_at: '2026-12-07T05:00:00.000000+10:00' },
  },
  // On a lunch since 6:00 AM: the break end comes first, then the lunch question (AP-2b).
  mealEarly: {
    status: 'on_break',
    active_shift: shift('2026-12-07T05:00:00+10:00', { status: 'on_break' }),
    active_break: { ...breakAt('unpaid_meal', '2026-12-07T06:00:00+10:00'), minimum_unpaid_meal_seconds: 1_800 },
    stop_earlier: { earliest_stop_at: '2026-12-07T06:00:00.000000+10:00', earliest_break_end_at: '2026-12-07T06:00:00.000000+10:00' },
  },
  // The stale-shift and short-shift checks, each offering "I stopped earlier" (AP-2b).
  staleEarly: {
    status: 'working',
    active_shift: shift('2026-12-06T07:02:00+10:00', stale),
    stop_earlier: { earliest_stop_at: '2026-12-06T07:02:00.000000+10:00' },
  },
  shortEarly: {
    status: 'working',
    active_shift: shift('2026-12-07T08:48:00+10:00'),
    stop_earlier: { earliest_stop_at: '2026-12-07T08:48:00.000000+10:00' },
  },
  // A busy band A on a phone: "I stopped earlier" takes the end of Clock out's row (AP-2b).
  switchEarly: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T05:00:00+10:00', min_segment_seconds: 60 },
    stop_earlier: { earliest_stop_at: '2026-12-07T05:00:00.000000+10:00' },
  },
  threeBreaksEarly: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'],
    stop_earlier: { earliest_stop_at: '2026-12-07T05:00:00.000000+10:00' },
  },
  // The busiest band A: three breaks, and Switch work in the bottom row on a sideways phone.
  switchThreeBreaksEarly: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'],
    work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T05:00:00+10:00', min_segment_seconds: 60 },
    stop_earlier: { earliest_stop_at: '2026-12-07T05:00:00.000000+10:00' },
  },
  // Dec 19 QA: clocked in at 7:29 AM, a 31-minute unpaid meal already ended, back at work at 9:00 AM.
  // 1 h 31 min on the clock, 1 h 0 min paid; Switch work and "I stopped earlier" offered as in Video 04.
  workingAfterMeal: {
    status: 'working',
    active_shift: shift('2026-12-07T07:29:00+10:00', { ended_unpaid_break_seconds: 1_860 }),
    work_switch: { current_work_category: { id: '41', name: 'Prep' }, segment_started_at: '2026-12-07T07:29:00+10:00', min_segment_seconds: 60 },
    stop_earlier: { earliest_stop_at: '2026-12-07T08:30:00.000000+10:00' },
  },
  // 36 min on the clock with a 31 min 40 sec unpaid meal ended: 4 paid minutes.
  shortAfterMeal: {
    status: 'working',
    active_shift: shift('2026-12-07T08:24:00+10:00', { ended_unpaid_break_seconds: 1_900 }),
    hours_summary: { today_date: '2026-12-07', week_start_date: '2026-12-06', today_completed_seconds: 0, week_completed_seconds: 0 },
  },
  // Two jobs only, so the button names the other one; and the same worker seconds after clocking in.
  twoJobsEarly: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    allowed_work_categories: CATEGORIES.slice(0, 2),
    work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T05:00:00+10:00', min_segment_seconds: 60 },
    stop_earlier: { earliest_stop_at: '2026-12-07T05:00:00.000000+10:00' },
  },
  // The same worker 20 s after the last switch: the confirmation's first-minute wait.
  twoJobsWait: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    allowed_work_categories: CATEGORIES.slice(0, 2),
    work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T08:59:40+10:00', min_segment_seconds: 60 },
  },
  // Three jobs, so two others to pick from: Switch work keeps the job list.
  threeJobs: {
    status: 'working',
    active_shift: shift('2026-12-07T05:00:00+10:00'),
    allowed_work_categories: CATEGORIES.slice(0, 3),
    work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T05:00:00+10:00', min_segment_seconds: 60 },
  },
  justClockedIn: {
    status: 'working',
    active_shift: shift('2026-12-07T08:59:40+10:00'),
    stop_earlier: { earliest_stop_at: '2026-12-07T08:59:40.000000+10:00' },
  },
  // A lunch started under the old 30-minute minimum, 28:50 at sign-in: no question, so the server's 422 opens it (W3's over-30 retry).
  meal28: { status: 'on_break', active_shift: shift('2026-12-07T05:00:00+10:00'), active_break: { ...breakAt('unpaid_meal', '2026-12-07T08:31:10+10:00'), minimum_unpaid_meal_seconds: 1_800 } },
} satisfies Record<string, Record<string, unknown>>;
export type WorkerName = keyof typeof WORKERS;

export const PUNCH_PATHS = ['/clock/in', '/clock/out', '/breaks/start', '/breaks/end', '/sessions/leaving_report'] as const;

export interface MockState {
  worker: Record<string, unknown>;
  /** Abort every punch, as if the network were down. */
  netDown: boolean;
  grantSeconds: number;
  /** Answer the next /breaks/end without fully_relieved with 422 meal_relief_required. */
  mealRefuse: boolean;
  /** No device token in storage: the tablet opens on Setup. */
  unpaired: boolean;
  /** Abort /status, as if the internet were down (the offline stop screen). */
  statusDown: boolean;
  /** Hold every punch until `releaseHeld` (the Saving screen). */
  holdPunches: boolean;
  held: (() => Promise<void>)[];
  /** Refuse the next N sign-ins as a wrong PIN. */
  wrongPins: number;
  /** The pairing's end, when it isn't the fixture's (an urgent renewal banner within 2 days). */
  expiresAt: string | null;
  /** The status lock, when it isn't open (a paused time clock). */
  lock: Record<string, unknown> | null;
  /** Refuse every pairing with this error code (Setup's red banner). */
  pairError: string | null;
  /** The paired site's name, when it isn't the fixture's. */
  siteName: string | null;
  /** The sign-in carries a time cutoff notice (#879). */
  cutoffNotice: boolean;
  /** PIN only while AIRE PINs can still sign in: the server sends pin_min and pin_max. */
  pinRange: { min: number; max: number } | null;
  /** Every request the time clock sent, in order; `attended` is false once the worker has left (X-Kiosk-Attended). */
  calls: { method: string; path: string; body: Record<string, unknown> | null; attended: boolean }[];
}

export function punches(state: MockState) {
  return state.calls.filter((c) => c.method === 'POST' && (PUNCH_PATHS as readonly string[]).includes(c.path));
}

function sessionFor(state: MockState) {
  return {
    session_token: SESSION_TOKEN,
    expires_at: iso(120_000),
    ttl_seconds: 120,
    timezone: TZ,
    server_now: NOW,
    local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      display_name: 'Luis R.',
      status: 'clocked_out',
      active_shift: null,
      active_break: null,
      last_action_problem: null,
      assignment_version: 3,
      allowed_work_categories: CATEGORIES,
      break_types: ['paid_rest', 'unpaid_meal'],
      // These journeys were written with the after-lunch question on (W-B1 makes it opt-in).
      meal_relief_question: true,
      hours_summary: {
        today_date: '2026-12-07',
        week_start_date: '2026-12-06',
        today_completed_seconds: 0,
        week_completed_seconds: 50_400,
      },
      ...state.worker,
    },
    session_max_expires_at: iso(900_000),
    commit_grant: { token: COMMIT_GRANT, expires_at: iso(state.grantSeconds * 1000) },
    ...(state.cutoffNotice ? {
      cutoff_notice: {
        notice_id: '1.0.1796659200', stage: '24h', cutoff_at: '2026-12-07T17:00:00+10:00', time_zone: TZ,
        period: { start_date: '2026-11-22', end_date: '2026-12-05' }, acknowledged: false,
      },
    } : {}),
  };
}

// `at` is when the fake server recorded the punch: the page's own time since sign-in, after NOW, as
// the real server records a punch when it arrives. The tablet counts Undo from it (round 1, N2).
function punchResult(action: string, body: Record<string, unknown> | null, at = NOW) {
  if (action === 'leaving') return { reported_at: NOW };
  const result: Record<string, unknown> = {
    action,
    action_key: typeof body?.action_key === 'string' ? body.action_key : 'k',
    saved: true,
    status: action === 'clock_out' || action === 'break_end_clock_out' ? 'clocked_out' : action === 'break_start' ? 'on_break' : 'working',
    timezone: TZ,
    site: { id: '5', name: 'Kitchen Main' },
    punch: { id: '1', punch_type: action === 'clock_out' ? 'clock_out' : 'clock_in', capture_channel: 'kiosk', occurred_at: at, work_date: '2026-12-07', timezone: TZ },
    shift: action === 'clock_in'
      ? shift(at)
      : shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: at, worked_seconds: 14_400 }),
    break: action === 'break_start'
      ? { id: '88', break_type: typeof body?.break_type === 'string' ? body.break_type : 'paid_rest', started_at: at, ended_at: null, duration_seconds: null, paid: body?.break_type !== 'unpaid_meal' }
      : { id: '88', break_type: typeof body?.break_type === 'string' ? body.break_type : 'paid_rest', started_at: '2026-12-07T08:50:00+10:00', ended_at: at, duration_seconds: 600, paid: body?.break_type !== 'unpaid_meal' },
  };
  if (body?.shift_check === 'forgot_clock_out') {
    result.next_session = { token: 'e2e-session-2', expires_at: iso(120_000), session_max_expires_at: iso(900_000), commit_grant: { token: 'e2e-grant-2', expires_at: iso(1_200_000) } };
  }
  return result;
}

const ACTIONS: Record<string, (body: Record<string, unknown> | null) => string> = {
  '/clock/in': () => 'clock_in',
  '/clock/out': () => 'clock_out',
  '/breaks/start': () => 'break_start',
  '/breaks/end': (body) => (body?.clock_out ? 'break_end_clock_out' : 'break_end'),
  '/sessions/leaving_report': () => 'leaving',
};

/** The mock behind one page, and the failures it served on purpose (see `collectErrors`). */
interface Holder {
  state: MockState;
  aborted: number;
  statuses: Map<number, number>;
  /** The page's performance.now() at the last sign-in, when its server time was NOW. */
  signedInAt?: number | null;
  /** The page's performance.now() when each punch was recorded, by action key: /undo counts its 15 s from it. */
  recorded?: Map<string, number>;
}

/** The server's undo limit (Kiosk::UNDO_WINDOW_SECONDS): the fake server refuses an undo after it, as the real one does. */
const UNDO_WINDOW_MS = 15_000;

/** The page's own (fake) clock: performance.now(), or null when the page can't be asked. */
async function pageClock(route: Route): Promise<number | null> {
  try {
    return await route.request().frame().evaluate(() => performance.now());
  } catch {
    return null;
  }
}

/** When the fake server records a punch: NOW plus the page's time since sign-in. */
async function recordedAt(route: Route, holder: Holder): Promise<string> {
  const now = await pageClock(route);
  if (now === null || holder.signedInAt == null) return NOW;
  return iso(Math.max(0, Math.round(now - holder.signedInAt)));
}

async function handle(route: Route, holder: Holder): Promise<void> {
  const { state } = holder;
  const req = route.request();
  const json = (status: number, body: unknown) => {
    if (status >= 400 && status !== 404) holder.statuses.set(status, (holder.statuses.get(status) ?? 0) + 1);
    return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
  };
  const abort = () => {
    holder.aborted += 1;
    return route.abort('internetdisconnected');
  };
  const path = new URL(req.url()).pathname.replace(/^.*\/api\/v1\/kiosk/, '');
  const raw = req.postData();
  const body = raw ? (JSON.parse(raw) as Record<string, unknown>) : null;
  state.calls.push({ method: req.method(), path, body, attended: (await req.allHeaders())['x-kiosk-attended'] !== 'false' });

  const dev = {
    ...device,
    ...(state.expiresAt ? { expires_at: state.expiresAt } : {}),
    ...(state.siteName ? { site_name: state.siteName } : {}),
  };
  if (path === '/status') {
    if (state.statusDown) return abort();
    return json(200, {
      device: dev,
      timezone: TZ,
      server_now: NOW,
      local_date: '2026-12-07',
      identification: { mode: 'pin_only', pin_length: 6, ...(state.pinRange ? { pin_min: state.pinRange.min, pin_max: state.pinRange.max } : {}) },
      break_types: ['paid_rest', 'unpaid_meal'],
      lock: state.lock ?? { state: 'open' },
      renew_by: dev.expires_at,
      phone_clock_allowed: true,
    });
  }
  if (path === '/pair') {
    if (state.pairError) return json(422, { code: state.pairError, error: 'raw' });
    return json(201, { device_token: DEVICE_TOKEN, device, timezone: TZ, server_now: NOW, local_date: '2026-12-07', identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest', 'unpaid_meal'], lock: { state: 'open' }, renew_by: device.expires_at, phone_clock_allowed: true });
  }
  if (path === '/sessions') {
    if (state.wrongPins > 0) {
      state.wrongPins -= 1;
      return json(401, { code: 'invalid_credentials', error: 'raw' });
    }
    holder.signedInAt = await pageClock(route);
    return json(201, sessionFor(state));
  }
  if (/^\/actions\/[^/]+\/undo$/.test(path)) {
    const actionKey = decodeURIComponent(path.split('/')[2] ?? 'k');
    const recordedMs = holder.recorded?.get(actionKey);
    const now = await pageClock(route);
    if (recordedMs !== undefined && now !== null && now - recordedMs > UNDO_WINDOW_MS) {
      return json(409, { code: 'undo_window_expired', error: 'raw' });
    }
    return json(200, {
      undone: true,
      undone_action: 'clock_out',
      original_action_key: actionKey,
      server_now: NOW,
      worker: sessionFor(state).worker,
    });
  }
  if (/^\/shifts\/[^/]+\/category_switches$/.test(path)) {
    const to = CATEGORIES.find((c) => c.id === body?.work_category_id) ?? CATEGORIES[1];
    return json(201, {
      action: 'switch_work_category',
      action_key: typeof body?.action_key === 'string' ? body.action_key : 'k',
      saved: true,
      switch: {
        id: '900', sequence_number: 1, from_work_category_id: '40', from_work_category_name: 'Line cook',
        to_work_category_id: to.id, to_work_category_name: to.name, switched_at: NOW, capture_channel: 'kiosk',
      },
      work_switch: { current_work_category: { id: to.id, name: to.name }, segment_started_at: NOW, min_segment_seconds: 60 },
    });
  }
  if (/^\/shifts\/[^/]+\/stopped_earlier$/.test(path)) {
    const stop = typeof body?.clocked_out_at === 'string' ? body.clocked_out_at : NOW;
    const breakEnd = typeof body?.break_ended_at === 'string' ? body.break_ended_at : null;
    if (state.netDown) return abort();
    const result = () => json(200, {
      action: 'stopped_earlier',
      action_key: typeof body?.action_key === 'string' ? body.action_key : 'k',
      saved: true,
      status: 'completed',
      timezone: TZ,
      site: { id: '5', name: 'Kitchen Main' },
      shift: shift('2026-12-07T05:00:00+10:00', { status: 'completed', clocked_out_at: stop }),
      stopped_earlier: { clocked_out_at: stop, reported_at: NOW, ...(breakEnd ? { break_ended_at: breakEnd } : {}) },
      undo_available: false,
      review_exceptions: [{ id: '1', exception_type: 'stale_shift_review' }],
    });
    if (state.holdPunches) {
      state.held.push(result);
      return undefined;
    }
    return result();
  }
  if (path === '/sessions/end' || path.startsWith('/actions/')) return json(202, {});
  if (path === '/sessions/extend') {
    return json(200, { expires_at: iso(240_000), server_now: NOW, ttl_seconds: 120, session_max_expires_at: iso(900_000) });
  }
  const action = ACTIONS[path];
  if (action) {
    if (state.netDown) return abort();
    if (state.mealRefuse && path === '/breaks/end' && body?.fully_relieved === undefined) {
      state.mealRefuse = false;
      return json(422, { code: 'meal_relief_required', error: 'raw' });
    }
    const at = await recordedAt(route, holder);
    const recordedMs = await pageClock(route);
    if (recordedMs !== null && typeof body?.action_key === 'string') {
      (holder.recorded ??= new Map()).set(body.action_key, recordedMs);
    }
    if (state.holdPunches) {
      state.held.push(() => json(200, punchResult(action(body), body, at)));
      return undefined;
    }
    return json(200, punchResult(action(body), body, at));
  }
  return json(404, { code: 'not_found', error: 'raw' });
}

export interface KioskOptions {
  worker?: WorkerName;
  pseudo?: boolean;
  netDown?: boolean;
  grantSeconds?: number;
  mealRefuse?: boolean;
  unpaired?: boolean;
  statusDown?: boolean;
  holdPunches?: boolean;
  wrongPins?: number;
  expiresAt?: string;
  lock?: Record<string, unknown>;
  pairError?: string;
  /** The paired site's name, when it isn't the fixture's (a site named like its company). */
  siteName?: string;
  /** Show the time cutoff card after sign-in. */
  cutoffNotice?: boolean;
  /** Send PIN only with a 4-to-8 style range (AIRE PIN carry-over). */
  pinRange?: { min: number; max: number };
}

/** Answers every held punch (see `holdPunches`). */
export async function releaseHeld(state: MockState): Promise<void> {
  state.holdPunches = false;
  const held = state.held.splice(0);
  for (const answer of held) await answer();
}

const HTTP_ERROR = /^Failed to load resource: the server responded with a status of (\d{3})\b/;
const NETWORK_ERROR = /^Failed to load resource\b|net::ERR_INTERNET_DISCONNECTED|Load failed|NetworkError/;

/**
 * Console errors and uncaught page errors, collected per page; specs assert it stays empty.
 * The browser logs every failed request. Only failures the mock served on purpose are let
 * through: one log line per 401 or 422 it answered (a wrong PIN, the meal refusal), and
 * network errors once it has aborted a request (the "network down" cases). Any other HTTP
 * error, the mock's 404 for an unknown path included, and any network error in a test
 * that aborted nothing, is reported.
 */
export function collectErrors(page: Page): string[] {
  const errors: string[] = [];
  page.on('pageerror', (err) => errors.push(`pageerror: ${err.message}`));
  page.on('console', (msg) => {
    if (msg.type() !== 'error') return;
    const text = msg.text();
    const holder = mocks.get(page);
    const status = HTTP_ERROR.exec(text)?.[1];
    if (status) {
      const left = holder?.statuses.get(Number(status)) ?? 0;
      if (left > 0) {
        holder?.statuses.set(Number(status), left - 1);
        return;
      }
    } else if (NETWORK_ERROR.test(text) && (holder?.aborted ?? 0) > 0) {
      return;
    }
    // WebKit's own warning about the viewport meta tag's Chromium-only key, not the app's.
    if (/^Viewport argument key "interactive-widget" not recognized and ignored\.$/.test(text)) return;
    // The employee shell's install manifest (install.ts) is a blob: URL it revokes on cleanup;
    // the dev server's StrictMode runs that effect twice, and WebKit then fetches the revoked
    // first URL. macOS WebKit includes the Cocoa NSError suffix; Linux WebKit logs plain
    // "Failed to load resource". Match only that exact revoked-blob failure on this origin.
    const source = msg.location().url;
    const isRevokedBlobError = text === 'Failed to load resource: The operation couldn’t be completed. (WebKitBlobResource error 1.)'
      || text === 'Failed to load resource';
    if (isRevokedBlobError && source.startsWith(`blob:${new URL(page.url()).origin}/`)) return;
    errors.push(`console: ${text}${source ? ` (${source})` : ''}`);
  });
  return errors;
}

/** The mock each page answers from; reopening swaps its state, so one page can run several fresh starts. */
const mocks = new WeakMap<Page, Holder>();

/**
 * Opens the time clock on a paused fake clock with every kiosk call mocked.
 * The device token is in localStorage already unless `unpaired`. Calling it again
 * on the same page reloads the time clock with fresh mock state (the clock keeps
 * its time, still paused), which is quicker than a new browser context.
 */
export async function openKiosk(page: Page, options: KioskOptions = {}): Promise<MockState> {
  const state: MockState = {
    worker: WORKERS[options.worker ?? 'out'],
    netDown: Boolean(options.netDown),
    grantSeconds: options.grantSeconds ?? 1_200,
    mealRefuse: Boolean(options.mealRefuse),
    unpaired: Boolean(options.unpaired),
    statusDown: Boolean(options.statusDown),
    holdPunches: Boolean(options.holdPunches),
    held: [],
    wrongPins: options.wrongPins ?? 0,
    expiresAt: options.expiresAt ?? null,
    lock: options.lock ?? null,
    pairError: options.pairError ?? null,
    siteName: options.siteName ?? null,
    cutoffNotice: Boolean(options.cutoffNotice),
    pinRange: options.pinRange ?? null,
    calls: [],
  };
  const existing = mocks.get(page);
  if (existing) {
    if (options.unpaired) throw new Error('openKiosk: reopen an unpaired time clock in a new page');
    // Let the last run's kiosk calls (often the fire-and-forget sessions/end) finish before the
    // reload. A reload cancels a cross-origin fetch still in its CORS preflight, and WebKit
    // reports that cancel as "Fetch API cannot load … due to access control checks", which
    // reaches `collectErrors` as a page error. Punches the old mock holds on purpose never answer.
    // Read the held count on each poll: a held punch can be in flight before the mock records it.
    const previous = existing.state;
    await expect.poll(async () => {
      const inFlight = await page.evaluate(() => (window as KioskE2EWindow).__e2eKioskInFlight ?? 0);
      return inFlight - previous.held.length;
    }, {
      message: 'the last run\'s kiosk calls finished before the reload',
      timeout: 5_000,
    }).toBeLessThanOrEqual(0);
    existing.state = state;
  } else {
    const holder: Holder = { state, aborted: 0, statuses: new Map() };
    mocks.set(page, holder);
    await installKiosk(page.context(), holder, options);
    await page.clock.install({ time: NOW_MS - 1_000 });
    await page.clock.pauseAt(NOW_MS);
  }
  await page.goto(KIOSK_PATH + (options.pseudo ? '?kioskPseudo=1' : ''));
  await page.locator('main[data-kiosk-screen]:not([data-kiosk-screen="booting"])').waitFor();
  await loadFonts(page);
  return state;
}

/**
 * The time clock's two families come from Google Fonts, split by unicode range (served
 * from e2e/fonts here). Load every face it uses up front, for plain text and for the
 * pseudo-locale's accented letters (the latin-ext files), so no file arrives mid-spec
 * and rewraps a label between two measurements.
 */
async function loadFonts(page: Page): Promise<void> {
  await page.evaluate(async () => {
    const sample = 'Aa09·…→ äçéĝĥïķŀñöřšťüŵýž ÄÇÉĜĤÏĶĿÑÖŘŠŤÜŴÝŽ ƒľɱðþ';
    const faces = [
      ...[500, 600, 700, 800].map((w) => `${w} 20px "Plus Jakarta Sans"`),
      ...[400, 500, 600, 700].map((w) => `${w} 20px "Source Sans 3"`),
    ];
    await Promise.all(faces.map((face) => document.fonts.load(face, sample).catch(() => [])));
    await document.fonts.ready;
  });
}

async function installKiosk(context: BrowserContext, holder: Holder, options: KioskOptions) {
  if (!options.unpaired) {
    await context.addInitScript(([key, token]) => {
      // Only on the tab's first load: after that the time clock owns the stored token.
      if (!window.sessionStorage.getItem('e2e-seeded')) {
        window.sessionStorage.setItem('e2e-seeded', '1');
        window.localStorage.setItem(key, token);
      }
    }, [DEVICE_TOKEN_KEY, DEVICE_TOKEN] as const);
  }
  await serveFonts(context);
  await context.route('**/api/v1/kiosk/**', (route) => handle(route, holder));
  // Counts the page's unanswered kiosk calls, so `openKiosk` can wait for them before a reload.
  await context.addInitScript(() => {
    const w = window as KioskE2EWindow;
    const send = window.fetch.bind(window);
    w.__e2eKioskInFlight = 0;
    window.fetch = (input, init) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
      if (!url.includes('/api/v1/kiosk/')) return send(input, init);
      w.__e2eKioskInFlight = (w.__e2eKioskInFlight ?? 0) + 1;
      return send(input, init).finally(() => {
        w.__e2eKioskInFlight = (w.__e2eKioskInFlight ?? 1) - 1;
      });
    };
  });
}

type KioskE2EWindow = Window & { __e2eKioskInFlight?: number };

/** Moves the fake clock, firing every timer on the way (the 250 ms ticks too, so no sleep is detected). */
export async function advance(page: Page, ms: number): Promise<void> {
  await page.clock.runFor(ms);
}

/**
 * Half of `KIOSK_REQUEST_TIMEOUT_MS` (10 s): no single `clock.runFor` step can
 * cross a request's own abort timeout before Playwright's real-time route handler
 * delivers its response.
 */
const SAFE_ADVANCE_STEP_MS = 5_000;

/** Waits until every non-held kiosk fetch started by the page has settled and its response handlers have run. */
async function waitForKioskRequests(page: Page, state: MockState, sawCalls: boolean): Promise<void> {
  const pending = () => page.evaluate(() => (window as KioskE2EWindow).__e2eKioskInFlight ?? 0);
  let flushed = false;
  for (;;) {
    const hadInFlight = (await pending()) > state.held.length;
    if (hadInFlight) {
      await expect.poll(async () => (await pending()) - state.held.length, {
        message: 'in-flight kiosk requests settled',
        timeout: 5_000,
      }).toBeLessThanOrEqual(0);
    }
    if (!hadInFlight && (!sawCalls || flushed)) return;
    // Flush one real-time task (not fake-clock setTimeout) so `response.json()`,
    // `clearTimeout(timer)` and delivery listeners finish before the clock moves again.
    await page.evaluate(() => new Promise<void>((resolve) => {
      const channel = new MessageChannel();
      channel.port1.onmessage = () => resolve();
      channel.port2.postMessage(0);
    }));
    flushed = true;
  }
}

/**
 * Moves the fake clock up to `ms` in steps smaller than `KIOSK_REQUEST_TIMEOUT_MS` (10 s),
 * pausing between steps for any in-flight kiosk fetch to settle in real time. That prevents
 * a long `clock.runFor` from firing `kioskRequest`'s 10 s `AbortController` timeout before
 * Playwright's mock route handler delivers a 200/202 response under CPU load.
 * Stops early once `until()` returns true (after that step's requests have settled).
 */
export async function advanceSettled(
  page: Page,
  state: MockState,
  ms: number,
  options: { until?: () => boolean } = {},
): Promise<void> {
  let remaining = ms;
  while (remaining > 0) {
    if (options.until?.()) return;
    const stepMs = Math.min(remaining, SAFE_ADVANCE_STEP_MS);
    const callsBefore = state.calls.length;
    await advance(page, stepMs);
    remaining -= stepMs;
    await waitForKioskRequests(page, state, state.calls.length > callsBefore);
    if (options.until?.()) return;
  }
}

/** Past the 1 s forward lock and the 2 s landing guard, like a person moving on to a new spot. */
export const settle = (page: Page) => advance(page, 2_100);

export async function screenIs(page: Page, name: string, timeout = 8_000): Promise<void> {
  await page.clock.runFor(1);
  await page.locator(`main[data-kiosk-screen="${name}"]`).waitFor({ timeout });
}

export async function currentScreen(page: Page): Promise<string | null> {
  return page.evaluate(() => document.querySelector('main[data-kiosk-screen]')?.getAttribute('data-kiosk-screen') ?? null);
}

/** The screen, its heading, the countdown's kind, the job page, the PIN digits and Still here, in one read. */
export async function screenSnapshot(page: Page) {
  return page.evaluate(() => {
    const main = document.querySelector('main[data-kiosk-screen]');
    return {
      screen: main?.getAttribute('data-kiosk-screen') ?? null,
      heading: main?.querySelector('h1')?.textContent ?? null,
      kind: main?.getAttribute('data-kind') ?? null,
      page: document.querySelector('.k-pg')?.textContent ?? null,
      digits: document.querySelectorAll('[data-dot="on"]').length,
      stillHere: document.querySelectorAll('[data-kiosk-still-here]').length,
    };
  });
}

export interface Box { x: number; y: number; width: number; height: number }

/** The control's box after scrolling it into view (a short phone's safety scroll), once it's enabled. */
export async function boxOf(page: Page, selector: string): Promise<Box> {
  const locator = page.locator(selector).first();
  await expect(locator).toBeEnabled();
  // A late network answer can re-render the control between finding and measuring it; measure again.
  for (let attempt = 0; ; attempt += 1) {
    try {
      return await locator.evaluate((el) => {
        el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
        const r = el.getBoundingClientRect();
        return { x: r.x, y: r.y, width: r.width, height: r.height };
      });
    } catch (err) {
      if (attempt >= 2) throw err;
    }
  }
}

export const centerOf = (box: Box) => ({ x: box.x + box.width / 2, y: box.y + box.height / 2 });

/**
 * A real press and release at a point. On the touch projects (`hasTouch`: kiosk-phone and
 * kiosk-ipad-webkit) it's a touchscreen tap, so the time clock sees `pointerType: 'touch'`
 * and the browser's own click after it (the echo the guard drops); elsewhere it's a mouse click.
 */
export async function tapAt(page: Page, point: { x: number; y: number }): Promise<void> {
  if (test.info().project.use.hasTouch) await page.touchscreen.tap(point.x, point.y);
  else await page.mouse.click(point.x, point.y);
}

/** A real press and release at the control's centre (pointerdown, pointerup, then the browser's click). */
export async function tap(page: Page, selector: string): Promise<Box> {
  const box = await boxOf(page, selector);
  await tapAt(page, centerOf(box));
  return box;
}

/**
 * Enters the PIN; leaves Continue enabled but still in its lock. `taps` presses the
 * keypad keys for real; otherwise the digits come from the keyboard (which never
 * waits for the lock, 4.22 §6), which is quicker for specs that only need a worker.
 */
export async function enterPin(page: Page, options: { taps?: boolean; pin?: string } = {}): Promise<void> {
  const pin = options.pin ?? PIN;
  await screenIs(page, 'idle');
  await advance(page, 1_100);
  if (!options.taps) {
    await page.keyboard.type(pin);
    await expect(page.locator('[data-dot="on"]')).toHaveCount(pin.length);
    await expect(page.locator('[data-dot="reveal"]')).toHaveCount(0);
    return;
  }
  for (const digit of pin) {
    await tap(page, `[data-key="${digit}"]`);
    await advance(page, 160);
  }
}

/** PIN, then Continue: on the worker's first screen (actions or a check). */
export async function signIn(page: Page, options: { taps?: boolean; pin?: string } = {}): Promise<void> {
  await enterPin(page, options);
  await settle(page);
  await tap(page, '[data-kiosk-continue]');
  await page.locator('main[data-kiosk-screen]:not([data-kiosk-screen="idle"])').waitFor();
}

/** A settled tap on `selector`, waiting for `screen` when given. */
export async function step(page: Page, selector: string, screen?: string): Promise<Box> {
  await settle(page);
  const box = await tap(page, selector);
  if (screen) await screenIs(page, screen);
  return box;
}

/** A time clock string as it shows on screen, in English or the +40% pseudo-locale (no {tokens} filled). */
export function kioskText(key: StringKey, pseudo = false): string {
  const template: string = STRINGS[key];
  return pseudo ? pseudoize(template) : template;
}

const RETRY_BUSY_TEXT = [kioskText('failed.trying'), kioskText('failed.trying', true), ''];

/**
 * On the "couldn't save yet" card, waits until no automatic retry is in flight (the
 * line reads "Trying again in …", not "Trying again now…"): Try now is ignored while
 * one is, and a retry that fired during a settle answers in real time, not on the clock.
 */
export async function retryIdle(page: Page): Promise<void> {
  await expect.poll(
    async () => RETRY_BUSY_TEXT.includes(await page.evaluate(() => document.querySelector('[data-kiosk-retry]')?.textContent ?? '')),
    { message: 'no retry in flight' },
  ).toBe(false);
}

/**
 * Advances past a short commit grant while the network is down and reaches `unconfirmed`.
 * Automatic retries started during `advance` settle in real time across Playwright's
 * route handler, not on the fake clock: if a retry is still in flight when the clock
 * crosses `stopAt`, its rejection clamps `nextAt` to `stopAt` and queues a 0 ms give-up
 * timer on the paused clock. Wait for that in-flight retry to settle (or for `unconfirmed`
 * directly), then tick the clock so `giveUp` runs.
 */
export async function waitForUnconfirmed(page: Page, advanceMs = 21_000): Promise<void> {
  await advance(page, advanceMs);
  await expect.poll(
    async () => page.evaluate((busy) => {
      const screen = document.querySelector('main[data-kiosk-screen]')?.getAttribute('data-kiosk-screen');
      if (screen === 'unconfirmed') return true;
      if (screen !== 'saveFailed') return false;
      return !busy.includes(document.querySelector('[data-kiosk-retry]')?.textContent ?? '');
    }, RETRY_BUSY_TEXT),
    { message: 'in-flight retry settled after grant expiry' },
  ).toBe(true);
  await screenIs(page, 'unconfirmed');
}

/** No PIN or session token in either storage area: only the device token may stay (kiosk spec 6.2, 11.2). */
export async function expectNoSecretsInStorage(page: Page, pin = PIN): Promise<void> {
  const dump = await page.evaluate(() => {
    const read = (s: Storage) => Array.from({ length: s.length }, (_, i) => {
      const key = s.key(i) as string;
      return [key, s.getItem(key) ?? ''] as const;
    });
    return { local: read(window.localStorage), session: read(window.sessionStorage) };
  });
  const entries = [...dump.local, ...dump.session].filter(([key]) => key !== 'e2e-seeded');
  for (const [key, value] of entries) {
    const text = `${key}=${value}`;
    expect(text, `storage entry ${key}`).not.toContain(pin);
    expect(text, `storage entry ${key}`).not.toContain(SESSION_TOKEN);
    expect(text, `storage entry ${key}`).not.toContain(COMMIT_GRANT);
  }
  const keys = entries.map(([key]) => key);
  expect(keys.filter((k) => k !== DEVICE_TOKEN_KEY), 'only the device token is stored').toEqual([]);
}

/** Every kiosk spec runs on the fake clock with reduced motion and the site's time zone. */
export function useKioskContext(vp: { width: number; height: number }) {
  test.use({ viewport: { width: vp.width, height: vp.height }, contextOptions: { reducedMotion: 'reduce' }, timezoneId: TZ });
}
