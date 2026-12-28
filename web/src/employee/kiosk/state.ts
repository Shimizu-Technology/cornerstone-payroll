// The time clock's screen state as a pure reducer (kiosk spec 3 and 9).
// No React, no fetch and no clock reads: every event that needs the time
// carries `now`, a monotonic performance.now() value from the controller.

import type {
  KioskActionKind,
  KioskBreakEndResponse,
  KioskBreakType,
  KioskBreakStartResponse,
  KioskClockActionResponse,
  KioskDeviceFields,
  KioskDeviceInfo,
  KioskIdentification,
  KioskSessionResponse,
  KioskWorker,
  KioskWorkerStatus,
} from '../kiosk-api';
import type { ActionBody } from './delivery';
import { t } from './i18n';
import type { StringKey } from './strings.en';

// Timer values from spec 7.1. Each is a named constant so it changes in one place.
export const PARTIAL_CLEAR_MS = 10_000;
export const KEY_BOUNCE_MS = 150;
export const EXIT_MESSAGE_MS = 15_000;
export const WRONG_PIN_MESSAGE_MS = 30_000;
export const SLOW_NOTE_MS = 4_000;
export const GRACE_MS = 5_000;
/**
 * How long a success screen with Undo stays up (walkthrough #17: 5 s closed before a worker could read it).
 * Never shorter than the Undo offer itself: SAVE_OK keeps the screen up until undoUntil (round 1, N2).
 */
export const SUCCESS_UNDO_MS = 10_000;
export const SUCCESS_MS = 15_000;
export const SUCCESS_MAX_MS = 60_000;
/**
 * How long the post-lunch screen stays up when it offers "Worked during lunch? Tell your manager"
 * (W-B v2.1): long enough to read it and decide, still inside the 60 s cap.
 */
export const SUCCESS_LUNCH_REPORT_MS = 30_000;
/**
 * The server takes an Undo up to 15 s after the time it recorded the punch (Kiosk::UNDO_WINDOW_SECONDS).
 * The tablet offers it for 12 s from that same recorded time, 3 s under the server's limit, so a tap at
 * the last moment still lands in time (round 1, N2).
 */
export const UNDO_OFFER_MS = 12_000;
export const UNCONFIRMED_MS = 60_000;
/** "More time added" shows this long after a tap restarts the success countdown (4.12). */
export const SUCCESS_BUMP_MS = 1_200;
/** Still here (4.13): 45 s without a tap, then 20 s to answer, opening at least 25 s before the server session ends. */
export const IDLE_WARN_MS = 45_000;
export const STILL_HERE_MS = 20_000;
/** A signed-in screen hidden this long (the tablet slept) is signed out on waking; a shorter cover, such as a notification, isn't. */
export const HIDDEN_SIGN_OUT_MS = 15_000;
export const STILL_HERE_LEAD_MS = 25_000;
/** A tap with under 60 s left extends the session in the background (7.1). */
export const EXTEND_BELOW_MS = 60_000;
/** Before a countdown: extend when under GRACE + 15 s are left; at the cap, refuse a count without GRACE + 3 s (4.10). */
export const COVER_MS = GRACE_MS + 15_000;
export const COVER_MIN_MS = GRACE_MS + 3_000;
/** Short-shift step (4.21), in paid time, and the leaving offer (4.6) [J]. */
export const SHORT_SHIFT_MS = 60 * 60_000;
/**
 * When the lunch question is asked: at once for a lunch recorded from Dec 26, 2026 (minimum 0, a lunch of
 * any length is unpaid); one minute before its 30-minute minimum for a lunch recorded earlier. The server
 * still checks the exact, unrounded interval.
 */
export function mealQuestionMs(worker: KioskWorker): number {
  const seconds = worker.active_break?.minimum_unpaid_meal_seconds ?? 0;
  return Math.max(0, seconds - 60) * 1000;
}
/** Job tiles per page: tablet, phone, short phone (4.7). */
export const PAGE_TILES = { tablet: 6, phone: 3, shortPhone: 2, compact: 4 } as const;
export const OFFLINE_RETRY_STEPS_S = [5, 10, 20, 30] as const;
export const CODE_MIN_DIGITS = 2;
export const CODE_MAX_DIGITS = 24;
/** PIN only: the 3rd wrong PIN in a row warns that the 4th waits this long (7.2). */
export const FREE_TRIES = 3;
export const FIRST_WAIT_SECONDS = 5;

/** Today's server has no identification setting yet; it signs workers in with number + PIN. */
export const FALLBACK_IDENTIFICATION: KioskIdentification = {
  mode: 'worker_code_and_pin',
  pin_min: 4,
  pin_max: 8,
  code_max: CODE_MAX_DIGITS,
  code_digits_only: true,
};

export type ActionKind = KioskActionKind;
export type StopReason = 'offline' | 'paused' | 'expired' | 'revoked' | 'switchedOff' | 'siteClosed';
/** Why a pairing didn't work: the red banner above the setup steps (4.17). */
export type SetupError = 'codeExpired' | 'codeInvalid' | 'siteClosed' | 'switchedOff' | 'offline';
export type StillKey = 'still.clocked_out' | 'still.working' | 'still.meal' | 'still.rest' | 'still.onDuty';

export interface Entry {
  step: 'code' | 'pin';
  code: string;
  digits: string;
  /** Number + PIN: the worker number was kept once after a wrong PIN (4.3). */
  codeKept: boolean;
}

export type IdleMessage =
  | { kind: 'wrong'; nextWaitSeconds: number | null }
  | { kind: 'signInOffline' }
  | { kind: 'signInAgain' }
  | { kind: 'noAccess' }
  | { kind: 'modeChanged' }
  | { kind: 'codeLocked'; code: string; until: string | null }
  | { kind: 'done'; still: StillKey }
  | { kind: 'privacy'; still: StillKey }
  | { kind: 'notMe' }
  /** A half-typed number or PIN cleared itself after PARTIAL_CLEAR_MS without a tap (round 1, N2). */
  | { kind: 'partialCleared' }
  | { kind: 'breakNotEnded' }
  | { kind: 'closedMidCount'; action: ActionKind; slept: boolean }
  | { kind: 'unconfirmed'; action: ActionKind }
  | { kind: 'keepTrying'; action: ActionKind; actionKey: string }
  | { kind: 'savedLate'; action: ActionKind }
  /**
   * The tablet slept on a success screen while an Undo was shown or sent, so the screen closed
   * (final review, item 1): what came of the Undo, said once on idle. A refusal reads as too late,
   * because Undo can't come back after a sleep.
   */
  | { kind: 'undoAfterSleep'; outcome: 'undone' | 'expired' | 'unknown'; action: ActionKind };

export interface WorkerNotice {
  tone: 'err' | 'info' | 'ok' | 'brk';
  titleKey: StringKey;
  titleParams?: Record<string, string | number>;
  bodyKey?: StringKey;
  bodyParams?: Record<string, string | number>;
  /** One more sentence, such as the way home after a lost clock-in (4.5). */
  extraKey?: StringKey;
}

export interface Session {
  token: string;
  data: KioskSessionResponse;
  /** Monotonic ms when the server session ends. */
  deadline: number;
  /** Monotonic ms of the 15-minute cap, when the server sent it. */
  maxDeadline: number | null;
  grant: { token: string; expiresAt: number } | null;
  /** The server's clock when the session arrived, for elapsed times on the worker screens. */
  serverAt?: { serverMs: number; atMono: number } | null;
  /** The server said the session can't be extended again (409 session_extension_limit). */
  atCap?: boolean;
}

/** What the countdown and success screens repeat back; never sent. */
export interface PendingDetail {
  categoryName?: string | null;
  /** The lost clock-in's time, for "I'm going home now". */
  lostAt?: string | null;
}

export interface PendingAction {
  epoch: number;
  kind: ActionKind;
  actionKey: string;
  body: ActionBody;
  countdownStartedAt: number;
  detail?: PendingDetail;
  /** The server's time when the count ended, for "Your clock-in time: 7:00 AM". */
  atServerMs?: number | null;
}

export interface LeavingResult {
  action: 'leaving';
  reported_at: string;
}

export type ActionResult = KioskClockActionResponse | KioskBreakStartResponse | KioskBreakEndResponse | LeavingResult;

export interface StillHere {
  until: number;
  limit: boolean;
}

export type WorkerView =
  | 'actions'
  | 'breakType'
  | 'mealQuestion'
  | 'breakCheck'
  | 'shiftCheck'
  | 'shortCheck'
  | 'switchWork'
  | 'stoppedEarlier';

/** A saved mid-shift work switch, shown on the Switch work screen until the worker is done (AP-2). */
export interface SwitchedWork {
  name: string;
  /** The server's switch time (ISO). */
  at: string;
}

/** A saved "I stopped earlier" (AP-2b), shown until the worker is done. Server times (ISO). */
export interface StoppedEarly {
  stoppedAt: string;
  breakEndedAt: string | null;
}

export type KioskState =
  | { kind: 'booting' }
  | { kind: 'setup'; fromStop: StopReason | null; fromIdle?: boolean; busy: boolean; error: SetupError | null }
  | {
    kind: 'setupReady';
    device: KioskDeviceInfo;
    /** pair's own identification, break_types and lock, so Start opens idle with no extra /status (4.18). */
    snapshot: DeviceSnapshot;
    pairedAt: number;
  }
  | {
    kind: 'stop';
    reason: StopReason;
    /** paused_until from the server (ISO), shown as a site time. */
    until: string | null;
    requiresManager: boolean;
    /** A manager locked every time clock (Lock all, AP-2): its own copy, never "too many wrong PINs". */
    managerLock: boolean;
    interrupted: ActionKind | null;
    attempt: number;
    nextRetryAt: number | null;
    busy: boolean;
  }
  | {
    kind: 'idle';
    entry: Entry;
    message: IdleMessage | null;
    messageUntil: number | null;
    /** Monotonic ms when a short wait ends. */
    wait: number | null;
    /** Monotonic ms of the last key, for the 10 s partial clear. */
    keyedAt: number | null;
  }
  | { kind: 'checking'; entry: Entry; startedAt: number; slow: boolean }
  | WorkerState
  | { kind: 'countdown'; session: Session; pending: PendingAction; commitAt: number }
  | { kind: 'saving'; session: Session; pending: PendingAction; attemptAt: number; attempts: number }
  | {
    kind: 'saveFailed';
    session: Session;
    pending: PendingAction;
    attemptAt: number;
    attempts: number;
    /** A retry is on the wire ("Trying again now…"), or the next one is due at nextAt. */
    inFlight: boolean;
    nextAt: number | null;
    stillHere: StillHere | null;
  }
  | { kind: 'unconfirmed'; pending: PendingAction; attemptAt: number; clearsAt: number }
  | {
    kind: 'success';
    session: Session | null;
    pending: PendingAction | null;
    result: ActionResult;
    clearsAt: number;
    shownAt: number;
    /** The auto-return window a tap restarts, and the progress bar's full width. */
    windowMs: number;
    /** A forgotten clock-out handed back a fresh session for "Clock in for a new shift" (8.10), or an undoable punch kept its session open. */
    keepSession: boolean;
    nextSession: Session | null;
    /** True when the worker can tap Undo during the immediate 5 s auto-return window. */
    canUndo: boolean;
    /** The just-ended unpaid lunch the screen offers to report as worked (W-B), its session kept open for it. */
    lunchReport?: { breakId: string; endedAt: string | null } | null;
    /** Undo hides at this monotonic time, inside the server's 15 s limit however often a tap extends the screen. */
    undoUntil: number | null;
    undoing: boolean;
    undoError: StringKey | null;
    /** The tablet slept while an Undo was being sent: it settles, Undo never comes back, then the screen closes. */
    slept?: boolean;
    /** "More time added" until then (4.12). */
    bumpUntil: number | null;
  };

export interface WorkerState {
  kind: 'worker';
  session: Session;
  view: WorkerView;
  page: number;
  mealKind: 'break_end' | 'break_end_clock_out' | null;
  over30: boolean;
  breakCheck: 'still_on_break' | 'forgot_break_end' | null;
  shiftCheck: 'still_working' | 'forgot_clock_out' | null;
  /** The long-break check right after the stale check: its answers can't sit where the first ones were (4.22). */
  chained: boolean;
  notice: WorkerNotice | null;
  stillHere: StillHere | null;
  /** Switch work saved: the Switch work screen shows the confirmation (AP-2). */
  switched?: SwitchedWork | null;
  /** "I stopped earlier" saved (AP-2b): the worker is clocked out; Done, Exit and time-outs never say nothing changed. */
  stoppedEarly?: StoppedEarly | null;
}

export interface KioskConfig {
  identification: KioskIdentification;
  /** The company's allowed break types (8.2); the worker's own list wins when the session has one. */
  breakTypes: KioskBreakType[];
  phoneClockAllowed: boolean;
  renewBy: string | null;
  timezone: string;
  device: KioskDeviceInfo | null;
  /** The server's clock: server ms at a monotonic instant. The tablet's wall clock is never used. */
  serverClock: { serverMs: number; atMono: number } | null;
}

export interface KioskModel {
  state: KioskState;
  config: KioskConfig;
  /** Wrong PINs in a row on this tablet (PIN only); a sign-in resets it. Memory only. */
  wrongInRow: number;
  /** Bumped on every wrong PIN, so the dots shake once. */
  shake: number;
  /** Bumped on every screen change: focus moves to the new <h1>. */
  screenSeq: number;
}

export type DeviceSnapshot = KioskDeviceFields & {
  device: KioskDeviceInfo;
  timezone?: string;
  server_now?: string;
};

export type SignInFailure =
  | { kind: 'wrong' }
  | { kind: 'wait'; seconds: number }
  | { kind: 'paused'; until: string | null; requiresManager: boolean; managerLock?: boolean }
  | { kind: 'codeLocked'; until: string | null; retryAfterSeconds: number | null }
  | { kind: 'modeChanged'; identification: KioskIdentification | null }
  | { kind: 'noAccess' }
  | { kind: 'offline' }
  | { kind: 'again' }
  | { kind: 'stop'; reason: StopReason };

export type KioskEvent =
  | { type: 'BOOT' }
  | { type: 'NO_DEVICE' }
  /** sentAt: when the status request left. The server read server_now after it, so the clock is anchored there. */
  | { type: 'DEVICE_READY'; snapshot: DeviceSnapshot; sentAt?: number; now: number }
  | { type: 'STATUS_OK'; snapshot: DeviceSnapshot; sentAt?: number; now: number }
  | { type: 'OFFLINE'; now: number }
  | { type: 'OFFLINE_RETRY_START' }
  | { type: 'STOP'; reason: StopReason; until?: string | null; requiresManager?: boolean; managerLock?: boolean }
  | { type: 'OPEN_SETUP' }
  | { type: 'SETUP_BACK'; now: number }
  | { type: 'SETUP_SUBMIT' }
  | { type: 'SETUP_FAILED'; error: SetupError }
  | { type: 'SETUP_EDIT' }
  | { type: 'PAIRED'; snapshot: DeviceSnapshot; now: number }
  | { type: 'START_CLOCK' }
  | { type: 'DIGIT'; digit: string; now: number }
  | { type: 'DELETE'; now: number }
  | { type: 'ERASE'; now: number }
  | { type: 'CHANGE_CODE'; now: number }
  | { type: 'CONTINUE'; now: number }
  | { type: 'PARTIAL_TIMEOUT'; now: number }
  | { type: 'MESSAGE_TIMEOUT'; now: number }
  | { type: 'WAIT_TICK'; now: number }
  | { type: 'SLOW'; now: number }
  | { type: 'SIGN_IN_OK'; session: Session; notice?: WorkerNotice | null; now: number }
  | { type: 'SIGN_IN_FAILED'; failure: SignInFailure; now: number }
  | { type: 'CLEAR'; message: IdleMessage | null; now: number }
  | { type: 'SHOW_VIEW'; view: WorkerView; mealKind?: 'break_end' | 'break_end_clock_out' | null; over30?: boolean }
  | { type: 'BACK' }
  | { type: 'PAGE'; delta: 1 | -1 }
  /** A worker-screen result that changes nothing else, such as a pay stub request (#880). */
  | { type: 'NOTICE'; notice: WorkerNotice }
  | { type: 'SWITCH_WORK_OK'; token: string; switched: SwitchedWork; workSwitch: KioskWorker['work_switch'] }
  | { type: 'STOPPED_EARLIER_OK'; token: string; saved: StoppedEarly }
  | { type: 'CHECK_ANSWER'; answer: 'still_working' | 'still_on_break' | 'forgot_break_end' }
  | { type: 'START_COUNTDOWN'; pending: PendingAction; now: number }
  | { type: 'BEGIN_SAVE'; pending: PendingAction; now: number; atServerMs?: number | null }
  | { type: 'CANCEL_COUNTDOWN'; now: number }
  | { type: 'COMMIT'; now: number; atServerMs?: number | null }
  | { type: 'DROP_COUNTDOWN'; slept: boolean; now: number }
  | { type: 'DELIVERY_ATTEMPT'; actionKey: string }
  | {
    type: 'SAVE_OK';
    actionKey?: string;
    result: ActionResult;
    nextSession?: Session | null;
    canUndo?: boolean;
    undoUntil?: number | null;
    lunchReport?: { breakId: string; endedAt: string | null } | null;
    now: number;
  }
  | { type: 'UNDO_START' }
  | { type: 'UNDO_CLOSE'; now: number }
  /** The success screen was hidden while its Undo was being sent (final review, item 1). */
  | { type: 'SUCCESS_SLEPT' }
  | { type: 'UNDO_OK'; undoneAction: ActionKind; worker: Partial<KioskWorker>; serverNow?: string | null; sentAt?: number; now: number }
  /** sessionEnded: the server had already ended the session, so nothing is left to end (review 2, 3). */
  | { type: 'UNDO_FAILED'; errorKey: StringKey; sessionEnded?: boolean; now: number }
  | { type: 'SAVE_FAILED'; actionKey?: string; nextAt?: number | null; now: number }
  | { type: 'RETRY_NOW'; now: number }
  | { type: 'GIVE_UP'; actionKey: string; now: number }
  | {
    type: 'SAVE_REFUSED';
    actionKey?: string;
    bodyKey: StringKey;
    tone?: WorkerNotice['tone'];
    /** Fresh worker fields from the refusal's details (work list, status, break). */
    workerPatch?: Partial<KioskWorker>;
    view?: WorkerView;
    over30?: boolean;
    now: number;
  }
  | { type: 'DELIVERY_SAVED_LATE'; actionKey: string; now: number }
  | { type: 'DELIVERY_ENDED_LATE'; actionKey: string; now: number }
  | { type: 'STILL_HERE_OPEN'; until: number; limit?: boolean }
  | { type: 'STILL_HERE_CLOSE' }
  | { type: 'SESSION_EXTENDED'; token: string; deadline: number; maxDeadline: number | null }
  | { type: 'SESSION_AT_CAP'; token: string }
  | { type: 'NEW_SHIFT'; now: number }
  | { type: 'SUCCESS_TAP'; now: number }
  | { type: 'SUCCESS_TIMEOUT'; now: number }
  | { type: 'UNCONFIRMED_TIMEOUT'; now: number };

export function freshEntry(identification: KioskIdentification): Entry {
  return { step: identification.mode === 'pin_only' ? 'pin' : 'code', code: '', digits: '', codeKept: false };
}

/** Digits the PIN step needs before Continue turns on. */
export function pinNeeded(identification: KioskIdentification): number {
  return identification.mode === 'pin_only' ? identification.pin_min ?? identification.pin_length : identification.pin_min;
}

export function pinMax(identification: KioskIdentification): number {
  return identification.mode === 'pin_only' ? identification.pin_max ?? identification.pin_length : identification.pin_max;
}

export function entryReady(entry: Entry, identification: KioskIdentification): boolean {
  return entry.step === 'code' ? entry.code.length >= CODE_MIN_DIGITS : entry.digits.length >= pinNeeded(identification);
}

/** Wet-glove bounce: the same key again within 150 ms counts once (4.2). */
export function isKeyBounce(last: { key: string; at: number } | null, key: string, now: number): boolean {
  return last !== null && last.key === key && now - last.at < KEY_BOUNCE_MS;
}

export function stillKeyFor(data: KioskSessionResponse['worker']): StillKey {
  if (data.status === 'clocked_out') return 'still.clocked_out';
  if (data.status === 'working') return 'still.working';
  const type = data.active_break?.break_type;
  if (type === 'paid_rest') return 'still.rest';
  if (type === 'on_duty_meal') return 'still.onDuty';
  return 'still.meal';
}

export function stillKeyForStatus(status: KioskWorkerStatus): StillKey {
  return status === 'clocked_out' ? 'still.clocked_out' : status === 'working' ? 'still.working' : 'still.meal';
}

export function initialModel(): KioskModel {
  return {
    state: { kind: 'booting' },
    config: {
      identification: FALLBACK_IDENTIFICATION,
      breakTypes: [],
      phoneClockAllowed: false,
      renewBy: null,
      timezone: 'Pacific/Guam',
      device: null,
      serverClock: null,
    },
    wrongInRow: 0,
    shake: 0,
    screenSeq: 0,
  };
}

/** The screen identity. A change moves focus to the new <h1>; checking stays on the idle screen. */
export function screenKey(state: KioskState): string {
  switch (state.kind) {
    case 'idle':
    case 'checking':
      return `idle:${state.entry.step}`;
    case 'worker':
      return `worker:${state.view}:${state.page}${state.switched ? ':switched' : ''}${state.stoppedEarly ? ':stopped' : ''}`;
    case 'stop':
      return `stop:${state.reason}:${state.managerLock ? 'lock' : state.requiresManager ? 'hold' : ''}`;
    default:
      return state.kind;
  }
}

function idleState(entry: Entry, extra: Partial<Extract<KioskState, { kind: 'idle' }>> = {}): Extract<KioskState, { kind: 'idle' }> {
  return { kind: 'idle', entry, message: null, messageUntil: null, wait: null, keyedAt: null, ...extra };
}

function withMessage(entry: Entry, message: IdleMessage | null, now: number, ttl = EXIT_MESSAGE_MS) {
  return idleState(entry, { message, messageUntil: message ? now + ttl : null });
}

function stopState(
  reason: StopReason,
  now: number | null,
  extra: Partial<Extract<KioskState, { kind: 'stop' }>> = {},
): Extract<KioskState, { kind: 'stop' }> {
  return {
    kind: 'stop',
    reason,
    until: null,
    requiresManager: false,
    managerLock: false,
    interrupted: null,
    attempt: 0,
    nextRetryAt: reason === 'offline' && now !== null ? now + OFFLINE_RETRY_STEPS_S[0] * 1000 : null,
    busy: false,
    ...extra,
  };
}

/** `anchoredAt`: the monotonic instant the request left, never the reply (review 2, 4; as buildSession does). */
function configFrom(config: KioskConfig, snapshot: DeviceSnapshot, anchoredAt: number): KioskConfig {
  const serverMs = snapshot.server_now ? Date.parse(snapshot.server_now) : Number.NaN;
  return {
    identification: snapshot.identification ?? config.identification ?? FALLBACK_IDENTIFICATION,
    breakTypes: snapshot.break_types ?? config.breakTypes,
    phoneClockAllowed: snapshot.phone_clock_allowed === true,
    renewBy: snapshot.renew_by ?? snapshot.device.expires_at ?? null,
    timezone: snapshot.timezone || snapshot.device.timezone || config.timezone,
    device: snapshot.device,
    serverClock: Number.isFinite(serverMs) ? { serverMs, atMono: anchoredAt } : config.serverClock,
  };
}

/** Where a fresh status puts an idle or recovering tablet: idle, idle with a wait, or paused. */
function stateForLock(snapshot: DeviceSnapshot, identification: KioskIdentification, now: number): KioskState {
  const lock = snapshot.lock;
  if (lock?.state === 'paused') {
    return stopState('paused', now, {
      until: lock.paused_until ?? null,
      requiresManager: lock.requires_manager === true,
      managerLock: lock.trigger === 'manager_lock',
    });
  }
  if (lock?.state === 'delay') {
    return idleState(freshEntry(identification), { wait: now + Math.max(1, lock.retry_after_seconds) * 1000 });
  }
  return idleState(freshEntry(identification));
}

function interruptedBy(state: KioskState): ActionKind | null {
  return state.kind === 'countdown' ? state.pending.kind : null;
}

/** The first view after sign-in comes from the server (9): a stale shift, then a long break, else the actions. */
export function firstView(worker: KioskWorker): WorkerView {
  if (worker.status !== 'clocked_out' && worker.active_shift?.open_check?.state === 'stale') return 'shiftCheck';
  if (worker.status === 'on_break' && worker.active_break?.open_check?.state === 'long') return 'breakCheck';
  return 'actions';
}

export function workerState(session: Session, extra: Partial<Omit<WorkerState, 'kind' | 'session'>> = {}): WorkerState {
  return {
    kind: 'worker',
    session,
    view: 'actions',
    page: 0,
    mealKind: null,
    over30: false,
    breakCheck: null,
    shiftCheck: null,
    chained: false,
    notice: null,
    stillHere: null,
    ...extra,
  };
}

/** The live worker session, on any screen that holds one. */
export function sessionOf(state: KioskState): Session | null {
  switch (state.kind) {
    case 'worker':
    case 'countdown':
    case 'saving':
    case 'saveFailed':
      return state.session;
    case 'success':
      return state.nextSession ?? state.session;
    default:
      return null;
  }
}

function mapSession(state: KioskState, token: string, fn: (session: Session) => Session): KioskState {
  switch (state.kind) {
    case 'worker':
    case 'countdown':
    case 'saving':
    case 'saveFailed':
      return state.session.token === token ? { ...state, session: fn(state.session) } : state;
    case 'success':
      if (state.nextSession?.token === token) return { ...state, nextSession: fn(state.nextSession) };
      return state.session?.token === token ? { ...state, session: fn(state.session) } : state;
    default:
      return state;
  }
}

/** Fresh worker fields from a refusal (8.4): a new work list, or the status as the server sees it. */
export function patchWorker(session: Session, patch: Partial<KioskWorker>): Session {
  return { ...session, data: { ...session.data, worker: { ...session.data.worker, ...patch } } };
}

function reduceState(model: KioskModel, event: KioskEvent): KioskModel {
  const { state, config } = model;
  const mode = config.identification;

  switch (event.type) {
    case 'BOOT':
      return { ...model, state: { kind: 'booting' } };

    case 'NO_DEVICE':
      return { ...model, state: { kind: 'setup', fromStop: null, busy: false, error: null } };

    case 'DEVICE_READY': {
      const nextConfig = configFrom(config, event.snapshot, event.sentAt ?? event.now);
      return { ...model, config: nextConfig, state: stateForLock(event.snapshot, nextConfig.identification, event.now) };
    }

    case 'STATUS_OK': {
      const nextConfig = configFrom(config, event.snapshot, event.sentAt ?? event.now);
      const modeChanged = nextConfig.identification.mode !== config.identification.mode;
      const lock = event.snapshot.lock;
      if (state.kind === 'stop' && (state.reason === 'offline' || state.reason === 'paused' || state.reason === 'siteClosed')) {
        if (state.reason === 'paused' && lock?.state === 'paused') {
          return {
            ...model,
            config: nextConfig,
            state: {
              ...state,
              until: lock.paused_until ?? null,
              requiresManager: lock.requires_manager === true,
              managerLock: lock.trigger === 'manager_lock',
            },
          };
        }
        return { ...model, config: nextConfig, state: stateForLock(event.snapshot, nextConfig.identification, event.now) };
      }
      if (state.kind === 'booting') {
        return { ...model, config: nextConfig, state: stateForLock(event.snapshot, nextConfig.identification, event.now) };
      }
      if (state.kind === 'idle') {
        if (lock?.state === 'paused') return { ...model, config: nextConfig, state: stateForLock(event.snapshot, nextConfig.identification, event.now) };
        const entry = modeChanged ? freshEntry(nextConfig.identification) : state.entry;
        const wait = lock?.state === 'delay' && state.wait === null
          ? event.now + Math.max(1, lock.retry_after_seconds) * 1000
          : state.wait;
        return { ...model, config: nextConfig, state: { ...state, entry, wait } };
      }
      if (state.kind === 'setupReady') return model;
      return { ...model, config: nextConfig };
    }

    case 'OFFLINE': {
      if (state.kind === 'stop' && state.reason === 'offline') {
        const attempt = state.attempt + 1;
        const step = OFFLINE_RETRY_STEPS_S[Math.min(attempt, OFFLINE_RETRY_STEPS_S.length - 1)];
        return { ...model, state: { ...state, attempt, busy: false, nextRetryAt: event.now + step * 1000 } };
      }
      if (state.kind === 'stop' || state.kind === 'setup' || state.kind === 'setupReady') return model;
      return { ...model, state: stopState('offline', event.now, { interrupted: interruptedBy(state) }) };
    }

    case 'OFFLINE_RETRY_START':
      if (state.kind !== 'stop') return model;
      return { ...model, state: { ...state, busy: true } };

    case 'STOP':
      return {
        ...model,
        state: stopState(event.reason, null, {
          until: event.until ?? null,
          requiresManager: event.requiresManager === true,
          managerLock: event.managerLock === true,
          interrupted: interruptedBy(state),
          nextRetryAt: null,
        }),
      };

    case 'OPEN_SETUP':
      if (state.kind === 'stop') {
        return { ...model, state: { kind: 'setup', fromStop: state.reason, busy: false, error: null } };
      }
      if (state.kind === 'idle') {
        return { ...model, state: { kind: 'setup', fromStop: null, fromIdle: true, busy: false, error: null } };
      }
      return model;

    case 'SETUP_BACK':
      if (state.kind !== 'setup' || state.busy) return model;
      if (state.fromStop !== null) return { ...model, state: stopState(state.fromStop, event.now) };
      if (state.fromIdle) return { ...model, state: idleState(freshEntry(config.identification)) };
      return model;

    case 'SETUP_SUBMIT':
      if (state.kind !== 'setup' || state.busy) return model;
      return { ...model, state: { ...state, busy: true, error: null } };

    case 'SETUP_FAILED':
      if (state.kind !== 'setup' || !state.busy) return model;
      return { ...model, state: { ...state, busy: false, error: event.error } };

    // Typing a new code clears the last pairing error.
    case 'SETUP_EDIT':
      if (state.kind !== 'setup' || state.error === null) return model;
      return { ...model, state: { ...state, error: null } };

    case 'PAIRED':
      if (state.kind !== 'setup') return model;
      return {
        ...model,
        wrongInRow: 0,
        config: configFrom(config, event.snapshot, event.now),
        state: { kind: 'setupReady', device: event.snapshot.device, snapshot: event.snapshot, pairedAt: event.now },
      };

    // Straight to idle on pair's own blocks: the right keypad, and any wait or pause, with no extra call (4.18, R-SF3).
    case 'START_CLOCK':
      if (state.kind !== 'setupReady') return model;
      return { ...model, state: stateForLock(state.snapshot, config.identification, state.pairedAt) };

    case 'DIGIT': {
      if (state.kind !== 'idle' || !/^\d$/.test(event.digit)) return model;
      if (state.wait !== null && event.now < state.wait) return model;
      const { entry } = state;
      let next = entry;
      if (entry.step === 'code') {
        const max = mode.mode === 'worker_code_and_pin' ? Math.min(mode.code_max || CODE_MAX_DIGITS, CODE_MAX_DIGITS) : CODE_MAX_DIGITS;
        if (entry.code.length < max) next = { ...entry, code: entry.code + event.digit };
      } else if (entry.digits.length < pinMax(mode)) {
        next = { ...entry, digits: entry.digits + event.digit };
      }
      return { ...model, state: { ...state, entry: next, message: null, messageUntil: null, keyedAt: event.now } };
    }

    case 'DELETE': {
      if (state.kind !== 'idle') return model;
      const { entry } = state;
      const next = entry.step === 'code' ? { ...entry, code: entry.code.slice(0, -1) } : { ...entry, digits: entry.digits.slice(0, -1) };
      return { ...model, state: { ...state, entry: next, keyedAt: event.now } };
    }

    case 'ERASE': {
      if (state.kind !== 'idle') return model;
      const { entry } = state;
      const next = entry.step === 'code' ? { ...entry, code: '' } : { ...entry, digits: '' };
      const partial = next.code.length > 0 || next.digits.length > 0;
      return { ...model, state: { ...state, entry: next, message: null, messageUntil: null, keyedAt: partial ? event.now : null } };
    }

    case 'CHANGE_CODE':
      if (state.kind !== 'idle' || state.entry.step !== 'pin' || mode.mode === 'pin_only') return model;
      return {
        ...model,
        state: { ...state, entry: { step: 'code', code: state.entry.code, digits: '', codeKept: false }, message: null, messageUntil: null, keyedAt: event.now },
      };

    case 'CONTINUE': {
      if (state.kind !== 'idle') return model;
      if (state.wait !== null && event.now < state.wait) return model;
      if (!entryReady(state.entry, mode)) return model;
      if (state.entry.step === 'code') {
        return {
          ...model,
          state: { ...state, entry: { step: 'pin', code: state.entry.code, digits: '', codeKept: false }, message: null, messageUntil: null, keyedAt: event.now },
        };
      }
      return { ...model, state: { kind: 'checking', entry: state.entry, startedAt: event.now, slow: false } };
    }

    case 'PARTIAL_TIMEOUT': {
      if (state.kind !== 'idle' || state.keyedAt === null) return model;
      if (event.now - state.keyedAt < PARTIAL_CLEAR_MS) return model;
      // Say so when something was typed: digits vanishing on their own looks like the tablet lost them.
      const typed = state.entry.code !== '' || state.entry.digits !== '';
      return {
        ...model,
        state: typed
          ? { ...state, entry: freshEntry(mode), keyedAt: null, message: { kind: 'partialCleared' }, messageUntil: event.now + EXIT_MESSAGE_MS }
          : { ...state, entry: freshEntry(mode), keyedAt: null },
      };
    }

    case 'MESSAGE_TIMEOUT':
      if (state.kind !== 'idle' || state.messageUntil === null || event.now < state.messageUntil) return model;
      return { ...model, state: { ...state, message: null, messageUntil: null } };

    case 'WAIT_TICK':
      if (state.kind !== 'idle' || state.wait === null || event.now < state.wait) return model;
      return { ...model, state: { ...state, wait: null } };

    case 'SLOW':
      if (state.kind === 'checking' && !state.slow && event.now - state.startedAt >= SLOW_NOTE_MS) {
        return { ...model, state: { ...state, slow: true } };
      }
      return model;

    case 'SIGN_IN_OK':
      if (state.kind !== 'checking') return model;
      return {
        ...model,
        wrongInRow: 0,
        state: workerState(event.session, { view: firstView(event.session.data.worker), notice: event.notice ?? null }),
      };

    case 'SIGN_IN_FAILED':
      if (state.kind !== 'checking') return model;
      return signInFailed(model, state.entry, event.failure, event.now);

    case 'CLEAR':
      if (state.kind === 'stop' || state.kind === 'setup' || state.kind === 'setupReady' || state.kind === 'booting') return model;
      return { ...model, state: withMessage(freshEntry(mode), event.message, event.now) };

    // Question screens (4.8, 4.9, 4.19 to 4.21). The notice slot clears when the worker moves on.
    case 'SHOW_VIEW':
      if (state.kind !== 'worker' || state.stillHere) return model;
      return {
        ...model,
        state: {
          ...state,
          view: event.view,
          notice: null,
          mealKind: event.mealKind ?? state.mealKind,
          over30: event.over30 ?? false,
          chained: false,
          switched: null,
          stoppedEarly: null,
        },
      };

    // A saved earlier stop has nothing to go back to: only Done, Exit or a time-out leave it.
    case 'BACK':
      if (state.kind !== 'worker' || state.stillHere || state.view === 'actions' || state.stoppedEarly) return model;
      return {
        ...model,
        state: { ...state, view: 'actions', notice: null, over30: false, chained: false, mealKind: null, switched: null, stoppedEarly: null },
      };

    case 'NOTICE':
      if (state.kind !== 'worker' || (state.view !== 'actions' && state.view !== 'switchWork' && state.view !== 'stoppedEarlier')) return model;
      return { ...model, state: { ...state, notice: event.notice } };

    // "I stopped earlier" saved (AP-2b): the worker is clocked out at the stated time. The same
    // screen confirms it, and the worker fields say clocked out, so nothing offers a punch.
    case 'STOPPED_EARLIER_OK': {
      if (state.kind !== 'worker' || state.session.token !== event.token || state.stoppedEarly) return model;
      if (state.view !== 'stoppedEarlier') return model;
      const worker: KioskWorker = {
        ...state.session.data.worker,
        status: 'clocked_out',
        active_shift: null,
        active_break: null,
        work_switch: null,
        stop_earlier: null,
      };
      const session = { ...state.session, data: { ...state.session.data, worker } };
      return { ...model, state: { ...state, session, notice: null, stoppedEarly: event.saved } };
    }

    // Switch work saved (AP-2): the session stays open and the same screen confirms it.
    // It also lands if the worker went Back while it was saving, as long as the same
    // session is still on screen: the switch is saved, so the confirmation shows.
    case 'SWITCH_WORK_OK': {
      if (state.kind !== 'worker' || state.session.token !== event.token || state.switched) return model;
      if (state.view !== 'switchWork' && state.view !== 'actions') return model;
      const worker = { ...state.session.data.worker, work_switch: event.workSwitch ?? null };
      const session = { ...state.session, data: { ...state.session.data, worker } };
      return { ...model, state: { ...state, view: 'switchWork', session, notice: null, switched: event.switched } };
    }

    // A page change is a screen change, so the forward lock covers it (4.7).
    case 'PAGE':
      if (state.kind !== 'worker' || state.view !== 'actions' || state.stillHere) return model;
      return { ...model, state: { ...state, page: Math.max(0, state.page + event.delta), notice: null } };

    case 'CHECK_ANSWER': {
      if (state.kind !== 'worker' || state.stillHere) return model;
      const worker = state.session.data.worker;
      if (event.answer === 'still_working' && state.view === 'shiftCheck') {
        // On a long break, the long-break check comes next, in the chained layout (4.20, 4.22).
        if (worker.status === 'on_break' && worker.active_break?.open_check?.state === 'long') {
          return { ...model, state: { ...state, view: 'breakCheck', shiftCheck: 'still_working', chained: true, notice: null } };
        }
        return { ...model, state: { ...state, view: 'actions', shiftCheck: 'still_working', chained: false, notice: null } };
      }
      if (state.view === 'breakCheck' && (event.answer === 'still_on_break' || event.answer === 'forgot_break_end')) {
        const notice: WorkerNotice = event.answer === 'still_on_break'
          ? { tone: 'info', titleKey: 'notice.longBreak.t', bodyKey: 'notice.longBreak.b' }
          : { tone: 'info', titleKey: 'notice.forgotBreak.t', bodyKey: 'notice.forgotBreak.b' };
        return { ...model, state: { ...state, view: 'actions', breakCheck: event.answer, chained: false, notice } };
      }
      return model;
    }

    case 'START_COUNTDOWN':
      if (state.kind !== 'worker' || state.stillHere) return model;
      return { ...model, state: { kind: 'countdown', session: state.session, pending: event.pending, commitAt: event.now + GRACE_MS } };

    // Immediate durable save at tap time (no pre-save countdown delay); Undo is available on Success.
    case 'BEGIN_SAVE':
      if (state.kind !== 'worker' || state.stillHere) return model;
      return {
        ...model,
        state: {
          kind: 'saving',
          session: state.session,
          pending: { ...event.pending, atServerMs: event.atServerMs ?? null },
          attemptAt: event.now,
          attempts: 1,
        },
      };

    // Cancel goes back to the actions with the check answers kept, so the worker picks again without a PIN (4.10).
    case 'CANCEL_COUNTDOWN': {
      if (state.kind !== 'countdown') return model;
      const { body } = state.pending;
      return {
        ...model,
        state: workerState(state.session, {
          breakCheck: body.breakCheck ?? null,
          shiftCheck: body.shiftCheck === 'still_working' ? 'still_working' : null,
          notice: { tone: 'ok', titleKey: 'notice.canceled.t', bodyKey: stillKeyFor(state.session.data.worker) },
        }),
      };
    }

    // Exactly one commit per countdown: only `countdown` accepts it, and it moves
    // to `saving` in the same dispatch, before the controller sends anything (4.10).
    case 'COMMIT':
      if (state.kind !== 'countdown') return model;
      return {
        ...model,
        state: {
          kind: 'saving',
          session: state.session,
          pending: { ...state.pending, atServerMs: event.atServerMs ?? null },
          attemptAt: event.now,
          attempts: 1,
        },
      };

    case 'DROP_COUNTDOWN':
      if (state.kind !== 'countdown') return model;
      return {
        ...model,
        state: withMessage(freshEntry(mode), { kind: 'closedMidCount', action: state.pending.kind, slept: event.slept }, event.now),
      };

    case 'DELIVERY_ATTEMPT':
      if (state.kind !== 'saveFailed' || state.pending.actionKey !== event.actionKey || state.inFlight) return model;
      return { ...model, state: { ...state, inFlight: true, attempts: state.attempts + 1, nextAt: null } };

    // A result reaches the screen only while that action's own saving or "we don't know" screen shows (P11).
    case 'SAVE_OK': {
      if (state.kind !== 'saving' && state.kind !== 'saveFailed' && state.kind !== 'unconfirmed') return model;
      if (event.actionKey !== undefined && state.pending.actionKey !== event.actionKey) return model;
      const session = state.kind === 'unconfirmed' ? null : state.session;
      const nextSession = event.nextSession ?? null;
      const undoUntil = event.undoUntil ?? null;
      const canUndo = event.canUndo === true && session !== null && nextSession === null && (undoUntil === null || event.now < undoUntil);
      const lunchReport = session !== null && nextSession === null ? event.lunchReport ?? null : null;
      // The optional lunch report gets the longer window, so the auto-clear never races the worker's read.
      // With Undo, the screen stays up at least as long as the button does.
      const undoLeft = canUndo && undoUntil !== null ? undoUntil - event.now : 0;
      const duration = lunchReport ? SUCCESS_LUNCH_REPORT_MS : canUndo ? Math.min(Math.max(SUCCESS_UNDO_MS, undoLeft), SUCCESS_MAX_MS) : SUCCESS_MS;
      return {
        ...model,
        state: {
          kind: 'success',
          session,
          pending: state.pending,
          result: event.result,
          clearsAt: event.now + duration,
          shownAt: event.now,
          windowMs: duration,
          keepSession: nextSession !== null || canUndo || lunchReport !== null,
          nextSession,
          canUndo,
          lunchReport,
          undoUntil: canUndo ? undoUntil : null,
          undoing: false,
          undoError: null,
          bumpUntil: null,
        },
      };
    }

    case 'UNDO_START':
      if (state.kind !== 'success' || !state.canUndo || state.undoing) return model;
      return { ...model, state: { ...state, undoing: true, undoError: null, bumpUntil: null } };

    // The offer ends inside the server's limit; a request already on the wire settles on its own answer.
    case 'UNDO_CLOSE':
      if (state.kind !== 'success' || !state.canUndo || state.undoing || state.undoUntil === null || event.now < state.undoUntil) return model;
      // With Undo gone, only a lunch report still needs the session: the controller ends it now (review 1, 4).
      return { ...model, state: { ...state, canUndo: false, keepSession: state.nextSession !== null || (state.lunchReport ?? null) !== null } };

    case 'SUCCESS_SLEPT':
      if (state.kind !== 'success' || !state.undoing) return model;
      return { ...model, state: { ...state, slept: true, canUndo: false } };

    case 'UNDO_OK': {
      if (state.kind !== 'success' || !state.session) return model;
      const serverMs = event.serverNow ? Date.parse(event.serverNow) : Number.NaN;
      // server_now was read after the undo request left: anchor it there, never at the reply (review 1, 3).
      const atMono = event.sentAt ?? event.now;
      const serverClock = Number.isFinite(serverMs) ? { serverMs, atMono } : model.config.serverClock;
      const patchedSession = patchWorker(state.session, event.worker);
      const nextSession: Session = Number.isFinite(serverMs)
        ? { ...patchedSession, serverAt: { serverMs, atMono } }
        : patchedSession;
      return {
        ...model,
        config: { ...model.config, serverClock },
        state: workerState(nextSession, {
          shiftCheck: state.pending?.body.shiftCheck === 'still_working' ? 'still_working' : null,
          // Always null in practice: a punch carrying either break-check answer never offers Undo
          // (the controller's canUndo), so this only guards a future change to that rule.
          breakCheck: state.pending?.body.breakCheck ?? null,
          // Name what was taken back and where the worker is now: the restored buttons alone look like nothing happened.
          notice: {
            tone: 'info',
            titleKey: 'notice.undone.t',
            titleParams: { action: t(`act.${event.undoneAction}`) },
            bodyKey: stillKeyFor(nextSession.data.worker),
          },
        }),
      };
    }

    case 'UNDO_FAILED': {
      if (state.kind !== 'success') return model;
      // After a sleep, Undo never comes back (final review, item 1).
      const canUndo = !state.slept && event.errorKey === 'success.undoFailed' && (state.undoUntil === null || event.now < state.undoUntil);
      return {
        ...model,
        state: {
          ...state,
          undoing: false,
          canUndo,
          // With nothing left to undo, only a lunch report still needs the session: the controller ends it now (review 2, 3).
          keepSession: event.sessionEnded !== true && (canUndo || state.nextSession !== null || (state.lunchReport ?? null) !== null),
          undoError: event.errorKey,
          // Never past the screen's 60 s cap, whenever the answer came back.
          clearsAt: Math.min(event.now + SUCCESS_UNDO_MS, state.shownAt + SUCCESS_MAX_MS),
          windowMs: SUCCESS_UNDO_MS,
          bumpUntil: null,
        },
      };
    }

    case 'SAVE_FAILED':
      if (state.kind !== 'saving' && state.kind !== 'saveFailed') return model;
      if (event.actionKey !== undefined && state.pending.actionKey !== event.actionKey) return model;
      return {
        ...model,
        state: {
          kind: 'saveFailed',
          session: state.session,
          pending: state.pending,
          attemptAt: state.attemptAt,
          attempts: state.attempts,
          inFlight: false,
          nextAt: event.nextAt ?? null,
          stillHere: state.kind === 'saveFailed' ? state.stillHere : null,
        },
      };

    // Try now: the same key, at once; the card stays and says it's trying (4.15).
    case 'RETRY_NOW':
      if (state.kind !== 'saveFailed' || state.inFlight) return model;
      return { ...model, state: { ...state, inFlight: true, attempts: state.attempts + 1, nextAt: null } };

    // Retries ran out while the worker is still on the card: the final card (4.15).
    case 'GIVE_UP':
      if ((state.kind !== 'saving' && state.kind !== 'saveFailed') || state.pending.actionKey !== event.actionKey) return model;
      return { ...model, state: { kind: 'unconfirmed', pending: state.pending, attemptAt: state.attemptAt, clearsAt: event.now + UNCONFIRMED_MS } };

    case 'SAVE_REFUSED': {
      if (state.kind !== 'saving' && state.kind !== 'saveFailed') return model;
      if (event.actionKey !== undefined && state.pending.actionKey !== event.actionKey) return model;
      const session = event.workerPatch ? patchWorker(state.session, event.workerPatch) : state.session;
      const { body } = state.pending;
      const view = event.view ?? 'actions';
      return {
        ...model,
        state: workerState(session, {
          view,
          over30: event.over30 ?? false,
          mealKind: view === 'mealQuestion' && (state.pending.kind === 'break_end' || state.pending.kind === 'break_end_clock_out')
            ? state.pending.kind
            : null,
          breakCheck: body.breakCheck ?? null,
          shiftCheck: body.shiftCheck === 'still_working' ? 'still_working' : null,
          notice: view === 'mealQuestion'
            ? null
            : { tone: event.tone ?? 'err', titleKey: `notSaved.${state.pending.kind}`, bodyKey: event.bodyKey },
        }),
      };
    }

    // The retry landed after the worker left: their 15 s exit message, if it still shows, says so (4.14).
    case 'DELIVERY_SAVED_LATE':
      if (state.kind !== 'idle' || state.message?.kind !== 'keepTrying' || state.message.actionKey !== event.actionKey) return model;
      return {
        ...model,
        state: { ...state, message: { kind: 'savedLate', action: state.message.action }, messageUntil: event.now + EXIT_MESSAGE_MS },
      };

    // It stopped trying, or was refused, after the worker left: "keeps trying" would no longer be true.
    case 'DELIVERY_ENDED_LATE':
      if (state.kind !== 'idle' || state.message?.kind !== 'keepTrying' || state.message.actionKey !== event.actionKey) return model;
      return {
        ...model,
        state: { ...state, message: { kind: 'unconfirmed', action: state.message.action }, messageUntil: event.now + EXIT_MESSAGE_MS },
      };

    case 'STILL_HERE_OPEN':
      if (state.kind !== 'worker' && state.kind !== 'saveFailed') return model;
      return { ...model, state: { ...state, stillHere: { until: event.until, limit: event.limit === true } } };

    case 'STILL_HERE_CLOSE':
      if ((state.kind !== 'worker' && state.kind !== 'saveFailed') || !state.stillHere) return model;
      return { ...model, state: { ...state, stillHere: null } };

    case 'SESSION_EXTENDED':
      return {
        ...model,
        state: mapSession(state, event.token, (session) => ({
          ...session,
          deadline: event.deadline,
          maxDeadline: event.maxDeadline ?? session.maxDeadline,
        })),
      };

    case 'SESSION_AT_CAP':
      return { ...model, state: mapSession(state, event.token, (session) => ({ ...session, atCap: true })) };

    // Clock in for a new shift: the forgotten clock-out's fresh session opens the job tiles, no PIN (4.12, 8.10).
    case 'NEW_SHIFT':
      if (state.kind !== 'success' || !state.nextSession) return model;
      return { ...model, state: workerState(state.nextSession) };

    case 'SUCCESS_TAP':
      if (state.kind !== 'success' || state.undoing) return model;
      {
        // Up to 60 s in all; a tap that can't add time changes nothing (4.12).
        const clearsAt = Math.min(event.now + state.windowMs, state.shownAt + SUCCESS_MAX_MS);
        if (clearsAt <= state.clearsAt) return model;
        return { ...model, state: { ...state, clearsAt, bumpUntil: event.now + SUCCESS_BUMP_MS } };
      }

    case 'SUCCESS_TIMEOUT':
      if (state.kind !== 'success' || state.undoing || event.now < state.clearsAt) return model;
      return { ...model, state: idleState(freshEntry(mode)) };

    case 'UNCONFIRMED_TIMEOUT':
      if (state.kind !== 'unconfirmed' || event.now < state.clearsAt) return model;
      return { ...model, state: withMessage(freshEntry(mode), { kind: 'unconfirmed', action: state.pending.kind }, event.now) };

    default:
      return model;
  }
}

function signInFailed(model: KioskModel, entry: Entry, failure: SignInFailure, now: number): KioskModel {
  const mode = model.config.identification;
  const pinOnly = mode.mode === 'pin_only';
  switch (failure.kind) {
    case 'wrong': {
      const wrongInRow = pinOnly ? model.wrongInRow + 1 : model.wrongInRow;
      // Number + PIN keeps the worker number for one retry (4.3).
      const keep = !pinOnly && !entry.codeKept && entry.code.length > 0;
      const next: Entry = keep ? { step: 'pin', code: entry.code, digits: '', codeKept: true } : freshEntry(mode);
      const nextWaitSeconds = pinOnly && wrongInRow === FREE_TRIES ? FIRST_WAIT_SECONDS : null;
      return {
        ...model,
        wrongInRow,
        shake: model.shake + 1,
        state: idleState(next, {
          message: { kind: 'wrong', nextWaitSeconds },
          messageUntil: now + WRONG_PIN_MESSAGE_MS,
          keyedAt: keep ? now : null,
        }),
      };
    }
    case 'wait':
      return {
        ...model,
        wrongInRow: model.wrongInRow + 1,
        shake: model.shake + 1,
        state: idleState(freshEntry(mode), { wait: now + Math.max(1, failure.seconds) * 1000 }),
      };
    case 'paused':
      return {
        ...model,
        state: stopState('paused', now, {
          until: failure.until,
          requiresManager: failure.requiresManager,
          managerLock: failure.managerLock === true,
        }),
      };
    case 'codeLocked':
      return { ...model, state: withMessage(freshEntry(mode), { kind: 'codeLocked', code: entry.code, until: failure.until }, now) };
    case 'modeChanged': {
      const identification = failure.identification ?? mode;
      const config = { ...model.config, identification };
      return { ...model, config, state: withMessage(freshEntry(identification), { kind: 'modeChanged' }, now) };
    }
    case 'noAccess':
      return { ...model, state: withMessage(freshEntry(mode), { kind: 'noAccess' }, now) };
    case 'offline':
      return { ...model, state: withMessage(freshEntry(mode), { kind: 'signInOffline' }, now) };
    case 'again':
      return { ...model, state: withMessage(freshEntry(mode), { kind: 'signInAgain' }, now) };
    case 'stop':
      return { ...model, state: stopState(failure.reason, now) };
    default:
      return model;
  }
}

export function kioskReducer(model: KioskModel, event: KioskEvent): KioskModel {
  const next = reduceState(model, event);
  if (next === model) return model;
  return screenKey(next.state) === screenKey(model.state) ? next : { ...next, screenSeq: model.screenSeq + 1 };
}
