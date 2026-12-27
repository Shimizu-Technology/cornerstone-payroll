// Side effects for the time clock: API calls, epoch fencing, the status
// heartbeat, session lifetime, the countdown commit, deliveries and the timers
// the reducer can't own (kiosk spec 4.10 to 4.15, 7.1, 9). Every screen change
// goes through kioskReducer.
//
// The device token is the only value kept in browser storage, and kiosk.tsx
// owns that storage: it passes readToken/persistToken in. The worker session,
// the commit grant and every pending delivery stay in React memory.

import { useCallback, useEffect, useRef, useState } from 'react';
import {
  generateKioskActionKey,
  isSessionInvalidCode,
  kioskApi,
  KioskApiError,
  KioskNetworkError,
  type KioskActionKeyPrefix,
  type KioskBreakOption,
  type KioskBreakType,
  type KioskLastActionProblem,
  type KioskPairResponse,
  type KioskSessionResponse,
  type KioskWorker,
} from '../kiosk-api';
import { DeliveryQueue, type ActionBody, type DeliveryEvent, type IdleBanners } from './delivery';
import { classifyKioskError, mapErrorCode, setupErrorFrom, signInFailureFrom, stopReasonForCode } from './errors';
import { formatClock, formatWeekday, t } from './i18n';
import {
  COVER_MIN_MS,
  COVER_MS,
  entryReady,
  EXTEND_BELOW_MS,
  HIDDEN_SIGN_OUT_MS,
  IDLE_WARN_MS,
  initialModel,
  kioskReducer,
  mealQuestionMs,
  PARTIAL_CLEAR_MS,
  sessionOf,
  SHORT_SHIFT_MS,
  SLOW_NOTE_MS,
  STILL_HERE_LEAD_MS,
  STILL_HERE_MS,
  stillKeyFor,
  UNDO_OFFER_MS,
  type ActionKind,
  type ActionResult,
  type DeviceSnapshot,
  type IdleMessage,
  type KioskEvent,
  type KioskModel,
  type KioskState,
  type PendingAction,
  type PendingDetail,
  type Session,
  type StopReason,
  type WorkerNotice,
  type WorkerState,
} from './state';
import type { StringKey } from './strings.en';
import { INPUT_LOCK_MS } from './tapGuard';
import { deadlineFromServer, monotonicNow, serverNowMs, SLEEP_GAP_MS, useSleepGap } from './timers';
import { activeShiftPaidSeconds, breakOptionsFor } from './view';

export const HEARTBEAT_MS = 5 * 60_000;
export const HEARTBEAT_RETRY_MS = 10_000;
export const PAUSED_RECHECK_MS = 10_000;

/**
 * Schedules `onDue` for monotonic timestamp `target`. Rounds up fractional ms
 * and re-arms if the browser fires `setTimeout` slightly early, so reducer
 * guards (`now >= target`) never drop a one-shot timeout permanently.
 */
function scheduleAt(target: number, onDue: () => void): () => void {
  let cancelled = false;
  let id: number | null = null;
  const arm = () => {
    const remaining = target - monotonicNow();
    if (remaining <= 0) {
      if (!cancelled) onDue();
      return;
    }
    id = window.setTimeout(() => {
      if (cancelled) return;
      if (monotonicNow() < target) {
        arm();
      } else {
        onDue();
      }
    }, Math.ceil(remaining));
  };
  arm();
  return () => {
    cancelled = true;
    if (id !== null) window.clearTimeout(id);
  };
}

/**
 * A count that ends after the tablet slept is dropped, never committed: the timer fired more than
 * 2 s after its time, or the 250 ms watch hadn't ticked for more than 2 s, so a sleep that spanned
 * the end by less than 2 s is caught too (4.10).
 */
export function commitIsLate(now: number, commitAt: number, lastTickAt: number): boolean {
  return now - commitAt > SLEEP_GAP_MS || now - lastTickAt > SLEEP_GAP_MS;
}

/** A no-answer Undo is sent again this many times while the session lives. */
export const UNDO_RESENDS = 2;

/** Try now ignores a repeat tap for 400 ms (5, "Touch handling"). */
export const REPEAT_TAP_MS = 400;

const KEY_PREFIX: Record<ActionKind, KioskActionKeyPrefix> = {
  clock_in: 'kiosk-in',
  clock_out: 'kiosk-out',
  break_start: 'kiosk-break-start',
  break_end: 'kiosk-break-end',
  break_end_clock_out: 'kiosk-break-end-out',
  leaving: 'kiosk-leaving',
};

/** The server's time on a worker screen: the session's server_now plus monotonic time. Never the tablet clock. */
export function sessionServerNow(session: Session | null, fallback: { serverMs: number; atMono: number } | null, now = monotonicNow()): number | null {
  if (session?.serverAt) return session.serverAt.serverMs + (now - session.serverAt.atMono);
  return serverNowMs(fallback, now);
}

/**
 * The server time a saved punch was recorded at: the same time Kiosk#undo_action! counts its 15 s from
 * (a shift's clocked_in_at or clocked_out_at, a break's started_at or ended_at). Null when it can't tell.
 */
export function savedPunchServerMs(result: ActionResult): number | null {
  let at: string | null | undefined = null;
  switch (result.action) {
    case 'clock_in': at = result.shift.clocked_in_at; break;
    case 'clock_out':
    case 'break_end_clock_out': at = result.shift.clocked_out_at; break;
    case 'break_start': at = result.break.started_at; break;
    case 'break_end': at = result.break.ended_at; break;
    default: return null;
  }
  const ms = at ? Date.parse(at) : Number.NaN;
  return Number.isFinite(ms) ? ms : null;
}

/**
 * When the tablet stops offering Undo, on the monotonic clock: UNDO_OFFER_MS after the server recorded
 * the punch (3 s under the server's limit), never more than UNDO_OFFER_MS from now. Without the server's
 * time it falls back to UNDO_OFFER_MS from the tap, which is never later than the recorded time.
 */
export function undoOfferEnds(result: ActionResult, serverNow: number | null, now: number, tappedAt: number): number {
  const savedAt = savedPunchServerMs(result);
  if (savedAt === null || serverNow === null) return tappedAt + UNDO_OFFER_MS;
  return Math.min(now + (savedAt + UNDO_OFFER_MS - serverNow), now + UNDO_OFFER_MS);
}

/** Whether the session has reached the 15-minute cap, so another extend can only be refused (4.13). */
function sessionAtCap(session: Session): boolean {
  return session.atCap || (session.maxDeadline !== null && session.deadline >= session.maxDeadline - 1_000);
}

/** When the limit dialog closes on its own: it never outlives the session by more than its own 2 s lead. */
function limitUntil(session: Session | null, now: number): number {
  const cap = session ? Math.max(now + 1_000, session.deadline - 2_000) : now + STILL_HERE_MS;
  return Math.min(now + STILL_HERE_MS, cap);
}

function isoMs(iso: string | null | undefined): number | null {
  if (!iso) return null;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? ms : null;
}

/** The notice for the worker's own earlier action (4.5, 4.15). Every word comes from strings.en.ts. */
export function lastActionNotice(problem: KioskLastActionProblem | null | undefined, worker: KioskWorker, timeZone: string): WorkerNotice | null {
  if (!problem) return null;
  const atMs = isoMs(problem.at);
  const params = {
    action: t(`act.${problem.action_kind}`),
    time: atMs !== null ? formatClock(atMs, timeZone) : '',
    day: atMs !== null ? formatWeekday(atMs, timeZone) : '',
  };
  // Without a usable time the title drops "at  on" rather than printing blanks.
  const timed = atMs !== null;
  if (problem.state === 'unknown') {
    return { tone: 'info', titleKey: timed ? 'notice.lastUnknown.t' : 'notice.lastUnknown.tNoTime', titleParams: params, bodyKey: 'notice.lastUnknown.b' };
  }
  if (problem.state === 'saved_late') {
    return { tone: 'ok', titleKey: timed ? 'notice.lastSavedLate.t' : 'notice.lastSavedLate.tNoTime', titleParams: params, bodyKey: 'notice.lastSavedLate.b' };
  }
  return {
    tone: 'err',
    titleKey: timed ? 'notice.lastNotSaved.t' : 'notice.lastNotSaved.tNoTime',
    titleParams: params,
    bodyKey: 'notice.lastNotSaved.b',
    extraKey: leavingOffered(worker) ? 'notice.lastNotSaved.leave' : undefined,
  };
}

/** "I'm going home now" (4.6): a lost clock-in at least 30 min old, the worker clocked out; the server decides. */
export function leavingOffered(worker: KioskWorker): boolean {
  const p = worker.last_action_problem;
  return !!p && p.state === 'not_saved' && p.action_kind === 'clock_in' && p.can_report_leaving === true && worker.status === 'clocked_out';
}

/** A fresh session handed back by a late retry never gets more than this long (7.1). */
export const NEXT_SESSION_MAX_MS = 120_000;

/** After a forgotten clock-out the server hands back a fresh session for "Clock in for a new shift" (8.10). */
export function buildNextSession(result: ActionResult, base: Session, sentAt: number, now = monotonicNow()): Session | null {
  if (result.action !== 'clock_out' && result.action !== 'break_end_clock_out') return null;
  const next = result.next_session;
  if (!next || typeof next.token !== 'string' || next.token.length === 0) return null;
  // The new session started in the same transaction as the clock-out, but a late retry may be minutes after it:
  // the server's time when this request left is the later of the two, so the new session never looks younger than it is.
  const clockedOutAt = result.shift?.clocked_out_at ?? (result.action === 'clock_out' ? result.punch.occurred_at : null);
  const clockedOutMs = isoMs(clockedOutAt);
  const sentServerMs = base.serverAt ? base.serverAt.serverMs + (sentAt - base.serverAt.atMono) : null;
  const issuedMs = clockedOutMs !== null && sentServerMs !== null ? Math.max(clockedOutMs, sentServerMs) : clockedOutMs;
  const issuedAt = issuedMs !== null ? new Date(issuedMs).toISOString() : null;
  const uncapped = deadlineFromServer({ serverNow: issuedAt, target: next.expires_at, requestStartedAt: sentAt, now });
  if (uncapped === null) return null;
  const deadline = Math.min(uncapped, sentAt + NEXT_SESSION_MAX_MS);
  if (deadline <= now) return null;
  const maxDeadline = deadlineFromServer({ serverNow: issuedAt, target: next.session_max_expires_at, requestStartedAt: sentAt, now });
  const grantDeadline = next.commit_grant
    ? deadlineFromServer({ serverNow: issuedAt, target: next.commit_grant.expires_at, requestStartedAt: sentAt, now })
    : null;
  return {
    token: next.token,
    data: {
      ...base.data,
      session_token: next.token,
      expires_at: next.expires_at,
      session_max_expires_at: next.session_max_expires_at,
      commit_grant: next.commit_grant,
      worker: { ...base.data.worker, status: 'clocked_out', active_shift: null, active_break: null, last_action_problem: null },
    },
    deadline,
    maxDeadline,
    grant: next.commit_grant && grantDeadline !== null ? { token: next.commit_grant.token, expiresAt: grantDeadline } : null,
    serverAt: issuedMs !== null ? { serverMs: issuedMs, atMono: sentAt } : base.serverAt,
  };
}

/** The view a punch came from: the meal question has its own exit message (4.14). */
function viewOf(state: KioskState): string | null {
  return state.kind === 'worker' ? state.view : null;
}

/** A session the worker may see, or null when it is unusable or already expired on arrival. */
export function buildSession(res: KioskSessionResponse, requestStartedAt: number, now = monotonicNow()): Session | null {
  if (typeof res?.session_token !== 'string' || res.session_token.length === 0) return null;
  if (!res.worker || !Array.isArray(res.worker.allowed_work_categories)) return null;
  const deadline = deadlineFromServer({ serverNow: res.server_now, target: res.expires_at, requestStartedAt, now });
  if (deadline === null) return null;
  const maxDeadline = deadlineFromServer({ serverNow: res.server_now, target: res.session_max_expires_at, requestStartedAt, now });
  const grantDeadline = res.commit_grant
    ? deadlineFromServer({ serverNow: res.server_now, target: res.commit_grant.expires_at, requestStartedAt, now })
    : null;
  const serverMs = isoMs(res.server_now);
  return {
    token: res.session_token,
    data: res,
    deadline,
    maxDeadline,
    grant: res.commit_grant && grantDeadline !== null ? { token: res.commit_grant.token, expiresAt: grantDeadline } : null,
    // Anchored where the request left, as deadlineFromServer counts: the server read server_now at some
    // point after that, so the tablet never thinks the server's clock is behind where it is (review 1, 3).
    serverAt: serverMs !== null ? { serverMs, atMono: requestStartedAt } : null,
  };
}

/**
 * pair returns the same identification, break_types and lock blocks as status (8.2). Today's
 * server sends no clock with it, so paired_at (stamped by the server in that same request,
 * ~1–2 s tolerance until the first heartbeat) stands in when server_now is omitted.
 */
export function pairSnapshot(res: KioskPairResponse): DeviceSnapshot {
  return {
    device: res.device,
    identification: res.identification,
    break_types: res.break_types,
    lock: res.lock,
    renew_by: res.renew_by,
    phone_clock_allowed: res.phone_clock_allowed,
    timezone: res.timezone ?? res.device.timezone,
    server_now: res.server_now ?? res.device.paired_at ?? undefined,
  };
}

type WorkerOnly = Extract<KioskState, { kind: 'worker' }>;

/** The worker screen a tap acts on, with the server's time; null under Still here or on any other screen. */
function workerNow(model: KioskModel): { s: WorkerOnly; worker: KioskWorker; serverMs: number | null } | null {
  const s = model.state;
  if (s.kind !== 'worker' || s.stillHere) return null;
  return { s, worker: s.session.data.worker, serverMs: sessionServerNow(s.session, model.config.serverClock) };
}

function shiftCheckBody(s: WorkerOnly): Pick<ActionBody, 'shiftCheck'> {
  return s.shiftCheck ? { shiftCheck: s.shiftCheck } : {};
}

function endBreakBody(s: WorkerOnly, worker: KioskWorker): ActionBody {
  return {
    shiftId: worker.active_shift?.id ?? null,
    breakId: worker.active_break?.id ?? null,
    ...(s.breakCheck ? { breakCheck: s.breakCheck } : {}),
    ...shiftCheckBody(s),
  };
}

/** Use the latest session, including an explicit empty list. */
export function breakTypesFor(worker: KioskWorker, companyTypes: KioskBreakType[]): KioskBreakType[] {
  return worker.break_types ?? companyTypes;
}

/** The breaks this worker can start (W-B1): break_options, else the built-ins for break_types. */
export function breakOptionsOf(worker: KioskWorker, companyTypes: KioskBreakType[]): KioskBreakOption[] {
  return breakOptionsFor(worker, breakTypesFor(worker, companyTypes));
}

/**
 * The lunch the success screen offers to report (W-B v2.1): a just-ended unpaid lunch that counted
 * as unpaid. Its session stays open so "Worked during lunch? Tell your manager" can still send.
 */
export function reportableEndedLunch(result: ActionResult): { breakId: string; endedAt: string | null } | null {
  if (result.action !== 'break_end' && result.action !== 'break_end_clock_out') return null;
  const brk = result.break;
  if (brk.break_type !== 'unpaid_meal' || brk.paid !== false) return null;
  return { breakId: brk.id, endedAt: brk.ended_at ?? null };
}

/** The notice for a switch the server refused, or one we couldn't confirm (AP-2). */
export function switchNotice(code: string | null, network: boolean): WorkerNotice {
  if (network) return { tone: 'info', titleKey: 'notice.switchUnconfirmed.t', bodyKey: 'notice.switchUnconfirmed.b' };
  switch (code) {
    case 'segment_too_short':
      return { tone: 'info', titleKey: 'switch.wait.t', bodyKey: 'switch.wait.b' };
    case 'same_work_category':
      return { tone: 'info', titleKey: 'notice.switchSame.t' };
    case 'on_break':
    case 'not_clocked_in':
    case 'shift_mismatch':
      return { tone: 'err', titleKey: 'notice.switchShiftChanged.t', bodyKey: 'notice.switchShiftChanged.b' };
    case 'work_switch_unavailable':
      return { tone: 'err', titleKey: 'notice.switchOff.t', bodyKey: 'notice.switchOff.b' };
    case 'invalid_work_category':
    case 'work_category_not_assigned':
    case 'work_category_archived':
    case 'no_active_assignment':
      return { tone: 'err', titleKey: 'notice.switchCategory.t', bodyKey: 'notice.switchCategory.b' };
    case 'too_many_switches':
      return { tone: 'err', titleKey: 'notice.switchTooMany.t', bodyKey: 'notice.switchTooMany.b' };
    default:
      return { tone: 'err', titleKey: 'notice.switchFailed.t', bodyKey: 'notice.generic.b' };
  }
}

/** The answer to a refused or unconfirmed "I stopped earlier" (AP-2b), in the screen's notice slot. */
export function stoppedEarlierNotice(code: string | null, network: boolean): WorkerNotice {
  if (network) return { tone: 'info', titleKey: 'early.err.offline.t', bodyKey: 'early.err.offline.b' };
  switch (code) {
    case 'invalid_clock_out_time':
    case 'invalid_break_time':
    case 'future_recovery_time':
    case 'overlapping_break':
      return { tone: 'err', titleKey: 'early.err.time.t', bodyKey: 'early.err.time.b' };
    case 'overlapping_shift':
      return { tone: 'err', titleKey: 'early.err.overlap.t', bodyKey: 'early.err.overlap.b' };
    case 'period_locked':
      return { tone: 'err', titleKey: 'early.err.locked.t', bodyKey: 'early.err.locked.b' };
    case 'meal_relief_required':
      return { tone: 'info', titleKey: 'early.err.meal.t', bodyKey: 'early.err.meal.b' };
    case 'not_clocked_in':
    case 'shift_mismatch':
    case 'shift_already_completed':
    case 'active_break_end_required':
    case 'break_mismatch':
    case 'no_active_break':
    case 'inconsistent_active_break':
      return { tone: 'err', titleKey: 'early.err.changed.t', bodyKey: 'early.err.changed.b' };
    default:
      return { tone: 'err', titleKey: 'early.err.failed.t', bodyKey: 'notice.generic.b' };
  }
}

/** What "I stopped earlier" sends (AP-2b): exact ISO times the worker picked. */
export interface StoppedEarlierInput {
  stopAt: string;
  breakEndAt?: string | null;
  fullyRelieved?: boolean;
}

export interface KioskController {
  model: KioskModel;
  deviceToken: string | null;
  digit: (digit: string) => void;
  deleteDigit: () => void;
  erase: () => void;
  changeCode: () => void;
  continueEntry: () => void;
  retryOffline: () => void;
  openSetup: () => void;
  /** Setup (4.17): sends the code; success shows Time clock ready. */
  pair: (code: string) => void;
  setupEdit: () => void;
  setupBack: () => void;
  /** Time clock ready's Start: idle on pair's own blocks, with no /status call (4.18). */
  startClock: () => void;
  exit: () => void;
  notMe: () => void;
  done: () => void;
  /** Worker actions (4.6): each starts a countdown or opens its question step. */
  clockIn: (categoryId: string | null, categoryName?: string | null) => void;
  clockOut: () => void;
  clockOutAnyway: () => void;
  startBreak: () => void;
  /** A built-in kind, or one of the company's break options (W-B1). */
  chooseBreakType: (choice: KioskBreakType | KioskBreakOption) => void;
  endBreak: (clockOut: boolean) => void;
  answerMeal: (fullyRelieved: boolean) => void;
  answerCheck: (answer: 'still_working' | 'forgot_clock_out' | 'still_on_break' | 'forgot_break_end') => void;
  reportLeaving: () => void;
  back: () => void;
  page: (delta: 1 | -1) => void;
  /** "Send me my pay stub" (#880): a request for the office; the answer is a notice. */
  requestPayStub: () => void;
  /** True while that request is on the wire. */
  payStubBusy: boolean;
  /** Switch work mid-shift (AP-2): open the category screen, then save the chosen one. */
  openSwitchWork: () => void;
  switchWork: (categoryId: string, categoryName: string) => void;
  /** True while a switch is on the wire. */
  switchBusy: boolean;
  /** "I stopped earlier" (AP-2b): open the time picker, then save the stated times. */
  openStoppedEarlier: () => void;
  saveStoppedEarlier: (input: StoppedEarlierInput) => void;
  /** True while that save is on the wire. */
  stoppedEarlierBusy: boolean;
  /** Countdown (4.10). */
  cancelCountdown: () => void;
  commitNow: () => void;
  /** "We don't know" (4.15). */
  retryNow: () => void;
  failedExit: () => void;
  unconfirmedExit: () => void;
  /** Still here (4.13). */
  stillHereYes: () => void;
  stillHereExit: () => void;
  /** Success (4.12): the forgotten clock-out's fresh session opens the job tiles, or Undo reverses a just-saved punch. */
  newShift: () => void;
  undo: () => void;
  /** The idle banners (4.2): still sending, saved, couldn't save. They name no one. */
  banners: IdleBanners;
  /** The server's current time in ms (last server time plus monotonic time), for clocks. */
  serverNow: () => number | null;
}

export function useKioskController({
  readToken,
  persistToken,
}: {
  readToken: () => string | null;
  persistToken: (token: string | null) => void;
}): KioskController {
  const [initialToken] = useState(readToken);
  const [deviceToken, setDeviceToken] = useState<string | null>(initialToken);
  const tokenRef = useRef<string | null>(initialToken);
  const [model, setModel] = useState<KioskModel>(initialModel);
  // The reducer is pure, so the ref always holds what React will render next.
  const modelRef = useRef(model);

  // Bumped whenever a worker session is cleared or replaced. A response or
  // timer from an older epoch must never touch the current screen.
  const epochRef = useRef(0);
  const bootSeqRef = useRef(0);
  const heartbeatFailuresRef = useRef(0);
  // The extend in flight belongs to one session token: another worker's extend never joins it or clears it.
  const extendInFlightRef = useRef<{ token: string; promise: Promise<void> } | null>(null);
  const lastTickRef = useRef(monotonicNow());
  const lastActivityRef = useRef(0);
  const lastRetryAtRef = useRef(Number.NEGATIVE_INFINITY);
  const [queue] = useState(() => new DeliveryQueue(() => tokenRef.current));
  const [banners, setBanners] = useState<IdleBanners>(() => queue.banners());
  const statusInFlightRef = useRef(false);
  const signInFlightRef = useRef(false);

  const send = useCallback((event: KioskEvent) => {
    const next = kioskReducer(modelRef.current, event);
    if (next === modelRef.current) return;
    modelRef.current = next;
    setModel(next);
  }, []);

  const stop = useCallback((reason: StopReason, extra: { until?: string | null; requiresManager?: boolean; managerLock?: boolean } = {}) => {
    epochRef.current += 1;
    const session = sessionOf(modelRef.current.state);
    if (session) queue.endSession(session.token);
    // Only revoked, expired and switched off remove the device token (4.16).
    if (reason === 'revoked' || reason === 'expired' || reason === 'switchedOff') {
      persistToken(null);
      tokenRef.current = null;
      setDeviceToken(null);
    }
    send({ type: 'STOP', reason, ...extra });
  }, [persistToken, queue, send]);

  /** A final device error from any call: the stop screen. Returns true when handled. */
  const handleDeviceError = useCallback((err: unknown): boolean => {
    const classified = classifyKioskError(err);
    if (classified.type !== 'api') return false;
    const reason = stopReasonForCode(classified.code);
    if (!reason) return false;
    stop(reason);
    return true;
  }, [stop]);

  /** sessions/end, fire and forget. A commit grant outlives it (8.10). */
  const endServerSession = useCallback((session: Session | null) => {
    const token = tokenRef.current;
    if (!session || !token) return;
    queue.endSession(session.token);
    const clearedEpoch = epochRef.current;
    kioskApi.endSession(token, session.token).catch((err: unknown) => {
      // Another worker may have signed in since; leave their screen alone.
      if (epochRef.current !== clearedEpoch) return;
      handleDeviceError(err);
    });
  }, [handleDeviceError, queue]);

  const clearToIdle = useCallback((message: IdleMessage | null, endServer: boolean) => {
    const session = sessionOf(modelRef.current.state);
    epochRef.current += 1;
    if (session) queue.endSession(session.token);
    send({ type: 'CLEAR', message, now: monotonicNow() });
    if (endServer) endServerSession(session);
  }, [endServerSession, queue, send]);

  // ----- Boot -----
  const boot = useCallback((token: string | null) => {
    const seq = ++bootSeqRef.current;
    if (!token) {
      send({ type: 'NO_DEVICE' });
      return;
    }
    send({ type: 'BOOT' });
    const sentAt = monotonicNow();
    kioskApi.status(token)
      .then((res) => {
        if (bootSeqRef.current !== seq) return;
        heartbeatFailuresRef.current = 0;
        send({ type: 'DEVICE_READY', snapshot: res, sentAt, now: monotonicNow() });
      })
      .catch((err: unknown) => {
        if (bootSeqRef.current !== seq) return;
        if (handleDeviceError(err)) return;
        send({ type: 'OFFLINE', now: monotonicNow() });
      });
  }, [handleDeviceError, send]);

  useEffect(() => {
    boot(initialToken);
    return () => { bootSeqRef.current += 1; };
  }, [boot, initialToken]);

  // ----- Setup (4.17, 4.18) -----
  const pair = useCallback(async (code: string) => {
    const s = modelRef.current.state;
    if (s.kind !== 'setup' || s.busy) return;
    send({ type: 'SETUP_SUBMIT' });
    try {
      const res = await kioskApi.pair(code);
      if (typeof res?.device_token !== 'string' || res.device_token.length === 0 || !res.device || typeof res.device !== 'object') {
        throw new KioskNetworkError('Invalid pairing response from server', false);
      }
      const snapshot = pairSnapshot(res);
      // Persist only after validating the response shape, so a captive-portal 200 never wipes a stored token.
      const prevToken = tokenRef.current;
      if (prevToken && prevToken !== res.device_token) {
        queue.reset();
        epochRef.current += 1;
      }
      persistToken(res.device_token);
      tokenRef.current = res.device_token;
      setDeviceToken(res.device_token);
      bootSeqRef.current += 1;
      heartbeatFailuresRef.current = 0;
      send({ type: 'PAIRED', snapshot, now: monotonicNow() });
    } catch (err) {
      send({ type: 'SETUP_FAILED', error: setupErrorFrom(err) });
    }
  }, [persistToken, queue, send]);

  const setupEdit = useCallback(() => send({ type: 'SETUP_EDIT' }), [send]);
  const setupBack = useCallback(() => send({ type: 'SETUP_BACK', now: monotonicNow() }), [send]);
  const startClock = useCallback(() => send({ type: 'START_CLOCK' }), [send]);

  // ----- Status: heartbeat, offline retries, paused re-checks -----
  /** One status call. `onRetryable` decides what a network failure means for the caller. */
  const checkStatus = useCallback((onRetryable: () => void, onOk?: () => void) => {
    const token = tokenRef.current;
    if (!token || statusInFlightRef.current) return;
    const seq = bootSeqRef.current;
    statusInFlightRef.current = true;
    const sentAt = monotonicNow();
    kioskApi.status(token)
      .then((res) => {
        if (tokenRef.current !== token || bootSeqRef.current !== seq) return;
        heartbeatFailuresRef.current = 0;
        send({ type: 'STATUS_OK', snapshot: res, sentAt, now: monotonicNow() });
        onOk?.();
      })
      .catch((err: unknown) => {
        if (tokenRef.current !== token || bootSeqRef.current !== seq) return;
        if (handleDeviceError(err)) return;
        onRetryable();
      })
      .finally(() => { statusInFlightRef.current = false; });
  }, [handleDeviceError, send]);

  const kind = model.state.kind;
  // Not while a PIN is being checked: a failed heartbeat retry then would send
  // the tablet offline in the middle of a slow sign-in.
  const onIdleScreen = kind === 'idle';
  const [heartbeatTick, setHeartbeatTick] = useState(0);

  // The idle heartbeat: every 5 minutes and when the tab becomes visible; one
  // failure retries after 10 s, and two in a row show the offline screen (7.1).
  useEffect(() => {
    if (!onIdleScreen) return undefined;
    const delay = heartbeatFailuresRef.current === 1 ? HEARTBEAT_RETRY_MS : HEARTBEAT_MS;
    const run = () => checkStatus(() => {
      // A check that was already on its way when a worker tapped Continue: its failure must
      // not send the tablet offline in the middle of their sign-in. The idle screen checks again.
      if (modelRef.current.state.kind !== 'idle') return;
      heartbeatFailuresRef.current += 1;
      if (heartbeatFailuresRef.current >= 2) {
        heartbeatFailuresRef.current = 0;
        epochRef.current += 1;
        send({ type: 'OFFLINE', now: monotonicNow() });
      } else {
        setHeartbeatTick((n) => n + 1);
      }
    }, () => {
      if (modelRef.current.state.kind === 'idle') setHeartbeatTick((n) => n + 1);
    });
    const id = window.setTimeout(run, delay);
    const onVisible = () => {
      if (document.visibilityState === 'visible') run();
    };
    document.addEventListener('visibilitychange', onVisible);
    return () => {
      window.clearTimeout(id);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, [onIdleScreen, heartbeatTick, checkStatus, send]);

  const retryOffline = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'stop' || s.reason !== 'offline' || s.busy) return;
    if (!tokenRef.current || statusInFlightRef.current) return;
    send({ type: 'OFFLINE_RETRY_START' });
    checkStatus(() => send({ type: 'OFFLINE', now: monotonicNow() }));
  }, [checkStatus, send]);

  // Offline retries on its own at 5, 10, 20, then every 30 s (4.16).
  const offlineRetryAt = model.state.kind === 'stop' && model.state.reason === 'offline' && !model.state.busy
    ? model.state.nextRetryAt
    : null;
  useEffect(() => {
    if (offlineRetryAt === null) return undefined;
    return scheduleAt(offlineRetryAt, retryOffline);
  }, [offlineRetryAt, retryOffline]);

  // Paused re-checks status every 10 s, so a manager's unlock reopens it (7.1).
  // Site closed keeps its token and recovers on its own at the heartbeat cadence (4.16).
  const paused = model.state.kind === 'stop' && model.state.reason === 'paused';
  const siteClosed = model.state.kind === 'stop' && model.state.reason === 'siteClosed';
  useEffect(() => {
    if (!paused && !siteClosed) return undefined;
    const cadence = paused ? PAUSED_RECHECK_MS : HEARTBEAT_MS;
    const id = window.setInterval(() => checkStatus(() => undefined), cadence);
    return () => window.clearInterval(id);
  }, [paused, siteClosed, checkStatus]);

  // ----- Idle timers: partial clear, messages, waits, the slow note -----
  const idle = model.state.kind === 'idle' ? model.state : null;
  const keyedAt = idle?.keyedAt ?? null;
  useEffect(() => {
    if (keyedAt === null) return undefined;
    return scheduleAt(keyedAt + PARTIAL_CLEAR_MS, () => send({ type: 'PARTIAL_TIMEOUT', now: monotonicNow() }));
  }, [keyedAt, send]);

  const messageUntil = idle?.messageUntil ?? null;
  useEffect(() => {
    if (messageUntil === null) return undefined;
    return scheduleAt(messageUntil, () => send({ type: 'MESSAGE_TIMEOUT', now: monotonicNow() }));
  }, [messageUntil, send]);

  const waitUntil = idle?.wait ?? null;
  useEffect(() => {
    if (waitUntil === null) return undefined;
    return scheduleAt(waitUntil, () => send({ type: 'WAIT_TICK', now: monotonicNow() }));
  }, [waitUntil, send]);

  const checkingSince = model.state.kind === 'checking' ? model.state.startedAt : null;
  useEffect(() => {
    if (checkingSince === null) return undefined;
    return scheduleAt(checkingSince + SLOW_NOTE_MS, () => send({ type: 'SLOW', now: monotonicNow() }));
  }, [checkingSince, send]);

  // ----- Keypad -----
  const digit = useCallback((d: string) => send({ type: 'DIGIT', digit: d, now: monotonicNow() }), [send]);
  const deleteDigit = useCallback(() => send({ type: 'DELETE', now: monotonicNow() }), [send]);
  const erase = useCallback(() => send({ type: 'ERASE', now: monotonicNow() }), [send]);
  const changeCode = useCallback(() => send({ type: 'CHANGE_CODE', now: monotonicNow() }), [send]);

  // ----- Sign-in -----
  const signIn = useCallback(async (code: string, pin: string, pinOnly: boolean) => {
    const token = tokenRef.current;
    if (!token) return;
    const startEpoch = epochRef.current;
    // The server may have issued the session at any point after this, so the
    // whole round trip counts against its lifetime.
    const requestStartedAt = monotonicNow();
    signInFlightRef.current = true;
    try {
      const res = await kioskApi.startSession(token, pinOnly ? null : code, pin);
      const closeUnseen = () => {
        if (typeof res?.session_token === 'string' && res.session_token.length > 0) {
          void kioskApi.endSession(token, res.session_token).catch(() => undefined);
        }
      };
      if (epochRef.current !== startEpoch || modelRef.current.state.kind !== 'checking') {
        // The screen was cleared or stopped while this sign-in was in flight; close it unseen.
        closeUnseen();
        return;
      }
      const built = buildSession(res, requestStartedAt);
      if (!built) {
        // Unusable or expired on arrival: never render this worker's data.
        closeUnseen();
        send({ type: 'SIGN_IN_FAILED', failure: { kind: 'again' }, now: monotonicNow() });
        return;
      }
      // A delivery of this worker's still in this tablet's memory outranks the server's older news (4.15).
      const worker = built.data.worker;
      const inMemory = queue.forWorker({ workerId: worker.id ?? null, shiftId: worker.active_shift?.id ?? null });
      const session = inMemory
        ? {
          ...built,
          data: {
            ...built.data,
            worker: {
              ...worker,
              last_action_problem: {
                state: 'unknown' as const,
                action_kind: inMemory.kind,
                at: inMemory.atServerMs !== null ? new Date(inMemory.atServerMs).toISOString() : '',
              },
            },
          },
        }
        : built;
      epochRef.current += 1;
      lastActivityRef.current = monotonicNow();
      const notice = lastActionNotice(session.data.worker.last_action_problem, session.data.worker, modelRef.current.config.timezone);
      send({ type: 'SIGN_IN_OK', session, notice, now: monotonicNow() });
    } catch (err) {
      if (epochRef.current !== startEpoch) return;
      let failure = signInFailureFrom(err);
      if (failure.kind === 'stop') {
        stop(failure.reason);
        return;
      }
      if (failure.kind === 'codeLocked' && !failure.until && failure.retryAfterSeconds !== null) {
        const nowServer = serverNowMs(modelRef.current.config.serverClock);
        if (nowServer !== null) failure = { ...failure, until: new Date(nowServer + failure.retryAfterSeconds * 1000).toISOString() };
      }
      send({ type: 'SIGN_IN_FAILED', failure, now: monotonicNow() });
    } finally {
      signInFlightRef.current = false;
    }
  }, [queue, send, stop]);

  const continueEntry = useCallback(() => {
    const m = modelRef.current;
    const s = m.state;
    if (s.kind !== 'idle' || signInFlightRef.current) return;
    const now = monotonicNow();
    if (s.wait !== null && now < s.wait) return;
    if (!entryReady(s.entry, m.config.identification)) return;
    send({ type: 'CONTINUE', now });
    if (s.entry.step === 'code') return;
    void signIn(s.entry.code, s.entry.digits, m.config.identification.mode === 'pin_only');
  }, [send, signIn]);


  const openSetup = useCallback(() => send({ type: 'OPEN_SETUP' }), [send]);
  const serverNow = useCallback(() => serverNowMs(modelRef.current.config.serverClock), []);

  // ----- Exits (4.14) -----
  // The session token whose "I stopped earlier" save may have reached the server (a dropped
  // connection): its exits say "We don't know if your clock-out was saved", never "Nothing was changed".
  const stoppedEarlierUncertainRef = useRef<string | null>(null);
  /** The idle message after a saved switch or earlier stop (none), an uncertain earlier stop, or else `fallback`. */
  const exitMessage = useCallback((s: WorkerState, fallback: IdleMessage): IdleMessage | null => {
    if (s.switched || s.stoppedEarly) return null;
    if (stoppedEarlierUncertainRef.current === s.session.token) return { kind: 'unconfirmed', action: 'clock_out' };
    return fallback;
  }, []);

  const exit = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'worker') return;
    // A saved work switch (AP-2) or earlier stop (AP-2b) did change something: clear like Done after a saved punch.
    // Exit on the meal question: the break did NOT end. Everywhere else: nothing was changed.
    clearToIdle(exitMessage(s, s.view === 'mealQuestion'
      ? { kind: 'breakNotEnded' }
      : { kind: 'done', still: stillKeyFor(s.session.data.worker) }), true);
  }, [clearToIdle, exitMessage]);

  const notMe = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'worker') return;
    // After a saved work switch (AP-2) or earlier stop (AP-2b), "Nothing was saved" would be untrue.
    clearToIdle(exitMessage(s, { kind: 'notMe' }), true);
  }, [clearToIdle, exitMessage]);

  /** The session timed out (Still here ran out, or the server session lapsed). */
  const timeOut = useCallback((endServer: boolean) => {
    const s = modelRef.current.state;
    if (s.kind !== 'worker') return;
    clearToIdle(exitMessage(s, viewOf(s) === 'mealQuestion'
      ? { kind: 'breakNotEnded' }
      : { kind: 'privacy', still: stillKeyFor(s.session.data.worker) }), endServer);
  }, [clearToIdle, exitMessage]);

  /** Leaving a punch with no answer yet, on the "we don't know" card or (after a sleep) mid-save: the tablet keeps trying, unattended, on the grant (4.15). */
  const leaveFailed = useCallback((endServer: boolean) => {
    const s = modelRef.current.state;
    if (s.kind !== 'saveFailed' && s.kind !== 'saving') return;
    const { kind, actionKey } = s.pending;
    // A leaving report has no grant to keep trying on: it ends with the session (8.10).
    if (kind === 'leaving') queue.abandon(actionKey);
    const stillTrying = queue.find(actionKey) !== undefined;
    queue.leave(actionKey);
    clearToIdle(stillTrying ? { kind: 'keepTrying', action: kind, actionKey } : { kind: 'unconfirmed', action: kind }, endServer);
  }, [clearToIdle, queue]);

  const done = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'success' || s.undoing) return;
    // End the session if it was kept open for Undo or a forgotten clock-out's fresh shift.
    clearToIdle(null, s.keepSession);
  }, [clearToIdle]);

  /**
   * A success screen that slept closes (final review, item 1), ending the session as Done would: only
   * while it is still open (keepSession), so never twice and never one the server already ended. An
   * Undo refusal still on screen is said again on idle, so it can't vanish unread. An Undo still waiting
   * for its answer holds the screen through a short cover only; after a long sleep its outcome isn't known.
   */
  const leaveSuccessAfterSleep = useCallback((long: boolean) => {
    const s = modelRef.current.state;
    if (s.kind !== 'success' || (s.undoing && !long)) return;
    const action = s.pending?.kind ?? null;
    const message: IdleMessage | null = (s.undoing || s.undoError) && action
      ? { kind: 'undoAfterSleep', outcome: s.undoing || s.undoError === 'success.undoUnknown' ? 'unknown' : 'expired', action }
      : null;
    clearToIdle(message, s.keepSession);
  }, [clearToIdle]);

  const unconfirmedExit = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'unconfirmed') return;
    clearToIdle({ kind: 'unconfirmed', action: s.pending.kind }, false);
  }, [clearToIdle]);

  /** The count ended without a commit (sleep, a dead session, a clear): never committed late; the intent closes as dropped. */
  const dropCountdown = useCallback((slept: boolean) => {
    const s = modelRef.current.state;
    if (s.kind !== 'countdown') return;
    // Never committed late: the intent closes as dropped and the worker is told now and at the next sign-in.
    // "I'm going home now" sent no intent, so it has nothing to close.
    if (s.pending.kind !== 'leaving') {
      queue.cancelIntent({
        actionKey: s.pending.actionKey,
        reason: slept ? 'slept' : 'closed_mid_count',
        sessionToken: s.session.token,
        sessionDeadline: s.session.deadline,
        grant: s.session.grant,
        sessionLive: false,
      });
    }
    epochRef.current += 1;
    send({ type: 'DROP_COUNTDOWN', slept, now: monotonicNow() });
    endServerSession(s.session);
  }, [endServerSession, queue, send]);

  // ----- Pay stub request (#880) -----
  // Additive to the punch flow: no countdown and no delivery queue, and the
  // answer only fills the notice slot. A lapsed session ends like a time-out.
  const [payStubBusy, setPayStubBusy] = useState(false);
  const payStubInFlightRef = useRef(false);
  const requestPayStub = useCallback(() => {
    const token = tokenRef.current;
    const s = modelRef.current.state;
    if (!token || s.kind !== 'worker' || s.view !== 'actions' || payStubInFlightRef.current) return;
    const epoch = epochRef.current;
    payStubInFlightRef.current = true;
    setPayStubBusy(true);
    kioskApi.requestStatement(token, s.session.token)
      .then((res) => {
        if (epochRef.current !== epoch) return;
        send({
          type: 'NOTICE',
          notice: res.status === 'already_requested'
            ? { tone: 'info', titleKey: 'notice.payStubAlready.t', bodyKey: 'notice.payStubAlready.b' }
            : { tone: 'ok', titleKey: 'notice.payStubSent.t', bodyKey: 'notice.payStubSent.b' },
        });
      })
      .catch((err: unknown) => {
        if (epochRef.current !== epoch || handleDeviceError(err)) return;
        // Read the code directly: a 429 limit is final here, not a retry.
        const code = err instanceof KioskApiError ? err.code : null;
        if (code && isSessionInvalidCode(code)) {
          timeOut(false);
          return;
        }
        // A dropped connection is not a refusal: the office may or may not have the request.
        const notice = code === 'statement_send_limited'
          ? { tone: 'info' as const, titleKey: 'notice.payStubLimited.t' as const, bodyKey: 'notice.payStubLimited.b' as const }
          : err instanceof KioskNetworkError
            ? { tone: 'info' as const, titleKey: 'notice.payStubUnconfirmed.t' as const, bodyKey: 'notice.payStubUnconfirmed.b' as const }
            : { tone: 'err' as const, titleKey: 'notice.payStubFailed.t' as const, bodyKey: 'notice.generic.b' as const };
        send({ type: 'NOTICE', notice });
      })
      .finally(() => {
        payStubInFlightRef.current = false;
        setPayStubBusy(false);
      });
  }, [handleDeviceError, send, timeOut]);

  // ----- Switch work (AP-2) -----
  // Like the pay stub request: no countdown and no delivery queue. The switch saves
  // at once, and the session stays open so the confirmation can show; Done ends it.
  // A dropped connection keeps the action key, so trying the same job again replays
  // the saved switch rather than adding a second one.
  const [switchBusy, setSwitchBusy] = useState(false);
  const switchInFlightRef = useRef(false);
  const switchKeyRef = useRef<{ categoryId: string; key: string } | null>(null);
  const openSwitchWork = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'worker' || s.view !== 'actions' || !s.session.data.worker.work_switch) return;
    switchKeyRef.current = null;
    send({ type: 'SHOW_VIEW', view: 'switchWork' });
  }, [send]);
  const switchWork = useCallback((categoryId: string, categoryName: string) => {
    const token = tokenRef.current;
    const s = modelRef.current.state;
    const shiftId = s.kind === 'worker' ? s.session.data.worker.active_shift?.id : null;
    if (!token || s.kind !== 'worker' || s.view !== 'switchWork' || s.switched || !shiftId || switchInFlightRef.current) return;
    const epoch = epochRef.current;
    const kept = switchKeyRef.current;
    const actionKey = kept && kept.categoryId === categoryId ? kept.key : generateKioskActionKey('kiosk-switch');
    switchKeyRef.current = { categoryId, key: actionKey };
    switchInFlightRef.current = true;
    setSwitchBusy(true);
    kioskApi.switchWorkCategory(token, s.session.token, { actionKey, shiftId, workCategoryId: categoryId })
      .then((res) => {
        if (epochRef.current !== epoch) return;
        switchKeyRef.current = null;
        send({
          type: 'SWITCH_WORK_OK',
          token: s.session.token,
          switched: { name: res.switch.to_work_category_name || categoryName, at: res.switch.switched_at },
          workSwitch: res.work_switch,
        });
      })
      .catch((err: unknown) => {
        if (epochRef.current !== epoch || handleDeviceError(err)) return;
        const code = err instanceof KioskApiError ? err.code : null;
        if (code && isSessionInvalidCode(code)) {
          timeOut(false);
          return;
        }
        // Only a dropped connection keeps the key: the switch may have saved.
        if (!(err instanceof KioskNetworkError)) switchKeyRef.current = null;
        send({ type: 'NOTICE', notice: switchNotice(code, err instanceof KioskNetworkError) });
      })
      .finally(() => {
        switchInFlightRef.current = false;
        setSwitchBusy(false);
      });
  }, [handleDeviceError, send, timeOut]);

  // ----- I stopped earlier (AP-2b) -----
  // Like Switch work: no countdown and no delivery queue, because the worker picks
  // and confirms the times on their own screen. A dropped connection keeps the action
  // key for the same times, so Save again replays the saved answer instead of a second save.
  const [stoppedEarlierBusy, setStoppedEarlierBusy] = useState(false);
  const stoppedEarlierInFlightRef = useRef(false);
  const stoppedEarlierKeyRef = useRef<{ body: string; key: string } | null>(null);
  const openStoppedEarlier = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'worker' || s.stillHere) return;
    if (s.view !== 'actions' && s.view !== 'shortCheck' && s.view !== 'shiftCheck') return;
    if (s.session.data.worker.status === 'clocked_out' || !s.session.data.worker.active_shift) return;
    stoppedEarlierKeyRef.current = null;
    send({ type: 'SHOW_VIEW', view: 'stoppedEarlier' });
  }, [send]);
  const saveStoppedEarlier = useCallback((input: StoppedEarlierInput) => {
    const token = tokenRef.current;
    const s = modelRef.current.state;
    if (!token || s.kind !== 'worker' || s.view !== 'stoppedEarlier' || s.stoppedEarly || stoppedEarlierInFlightRef.current) return;
    const worker = s.session.data.worker;
    const shiftId = worker.active_shift?.id;
    if (!shiftId) return;
    const breakId = worker.status === 'on_break' ? worker.active_break?.id ?? null : null;
    const body = JSON.stringify([shiftId, input.stopAt, breakId, input.breakEndAt ?? null, input.fullyRelieved ?? null]);
    const kept = stoppedEarlierKeyRef.current;
    const actionKey = kept && kept.body === body ? kept.key : generateKioskActionKey('kiosk-stopped-earlier');
    stoppedEarlierKeyRef.current = { body, key: actionKey };
    const epoch = epochRef.current;
    stoppedEarlierInFlightRef.current = true;
    setStoppedEarlierBusy(true);
    kioskApi.stoppedEarlier(token, s.session.token, {
      actionKey,
      shiftId,
      clockedOutAt: input.stopAt,
      breakId,
      breakEndedAt: breakId ? input.breakEndAt ?? null : null,
      fullyRelieved: breakId ? input.fullyRelieved : undefined,
    })
      .then((res) => {
        if (epochRef.current !== epoch) return;
        stoppedEarlierKeyRef.current = null;
        stoppedEarlierUncertainRef.current = null;
        send({
          type: 'STOPPED_EARLIER_OK',
          token: s.session.token,
          saved: {
            stoppedAt: res.stopped_earlier?.clocked_out_at ?? res.shift.clocked_out_at ?? input.stopAt,
            breakEndedAt: res.stopped_earlier?.break_ended_at ?? null,
          },
        });
      })
      .catch((err: unknown) => {
        if (epochRef.current !== epoch || handleDeviceError(err)) return;
        const code = err instanceof KioskApiError ? err.code : null;
        if (code && isSessionInvalidCode(code)) {
          timeOut(false);
          return;
        }
        // Only a dropped connection keeps the key: the stop may have saved. Until a save succeeds,
        // leaving says "We don't know", not "Nothing was changed"; a later refusal doesn't settle it,
        // since the dropped save may be why a changed time is refused.
        if (err instanceof KioskNetworkError) stoppedEarlierUncertainRef.current = s.session.token;
        else stoppedEarlierKeyRef.current = null;
        send({ type: 'NOTICE', notice: stoppedEarlierNotice(code, err instanceof KioskNetworkError) });
      })
      .finally(() => {
        stoppedEarlierInFlightRef.current = false;
        setStoppedEarlierBusy(false);
      });
  }, [handleDeviceError, send, timeOut]);

  // ----- Extend (4.13, 7.1, 8.5) -----
  const extendSession = useCallback((reason: 'stillHere' | 'background' | 'cover'): Promise<void> => {
    const token = tokenRef.current;
    const session = sessionOf(modelRef.current.state);
    if (!token || !session) return Promise.resolve();
    const pendingExtend = extendInFlightRef.current;
    if (pendingExtend && pendingExtend.token === session.token) return pendingExtend.promise;
    const epoch = epochRef.current;
    const requestStartedAt = monotonicNow();
    const run = kioskApi.extendSession(token, session.token)
      .then((res) => {
        const deadline = deadlineFromServer({ serverNow: res.server_now, target: res.expires_at, requestStartedAt });
        if (deadline === null) return;
        const maxDeadline = deadlineFromServer({ serverNow: res.server_now, target: res.session_max_expires_at, requestStartedAt });
        queue.extendSession(session.token, deadline);
        send({ type: 'SESSION_EXTENDED', token: session.token, deadline, maxDeadline });
      })
      .catch((err: unknown) => {
        const classified = classifyKioskError(err);
        if (classified.type === 'retryable') return;
        if (handleDeviceError(err)) return;
        if (classified.code === 'session_extension_limit') {
          send({ type: 'SESSION_AT_CAP', token: session.token });
          // At the 15-minute cap: one sentence and one OK button (4.13).
          if (reason === 'stillHere' && epochRef.current === epoch) {
            send({ type: 'STILL_HERE_OPEN', until: limitUntil(sessionOf(modelRef.current.state), monotonicNow()), limit: true });
          }
          return;
        }
        if (epochRef.current !== epoch) return;
        if (isSessionInvalidCode(classified.code)) {
          const kindNow = modelRef.current.state.kind;
          // A count with no session left: drop it and send nothing (4.10). A save already on the wire
          // keeps going: the queue falls back to the commit grant once the session token is refused.
          if (kindNow === 'countdown') dropCountdown(false);
          else if (kindNow === 'saveFailed') leaveFailed(false);
          else timeOut(false);
          return;
        }
        if (classified.code === 'worker_ineligible' || classified.code === 'site_access_denied') {
          clearToIdle({ kind: 'noAccess' }, false);
        }
      })
      .finally(() => {
        if (extendInFlightRef.current?.promise === run) extendInFlightRef.current = null;
      });
    extendInFlightRef.current = { token: session.token, promise: run };
    return run;
  }, [clearToIdle, dropCountdown, handleDeviceError, leaveFailed, queue, send, timeOut]);

  // ----- Worker actions: every one saves immediately and durably at tap time, with audited Undo on Success -----
  const beginImmediateSave = useCallback((kind: ActionKind, body: ActionBody, detail?: PendingDetail) => {
    const s = modelRef.current.state;
    if (s.kind !== 'worker' || s.stillHere) return;
    const now = monotonicNow();
    const session = s.session;
    const left = session.deadline - now;
    if (left < COVER_MS) {
      const canExtend = !session.atCap && (session.maxDeadline === null || session.deadline < session.maxDeadline - 1_000);
      if (canExtend) {
        void extendSession('cover');
      } else if (left < COVER_MIN_MS) {
        send({ type: 'STILL_HERE_OPEN', until: Math.max(now + 1_000, session.deadline - 2_000), limit: true });
        return;
      }
    }
    const atServerMs = sessionServerNow(session, modelRef.current.config.serverClock, now);
    const pending: PendingAction = {
      epoch: epochRef.current,
      kind,
      actionKey: generateKioskActionKey(KEY_PREFIX[kind]),
      body,
      countdownStartedAt: now,
      detail,
      atServerMs,
    };
    send({ type: 'BEGIN_SAVE', pending, now, atServerMs });
    // The intent notice: the server's record of the tap, so a punch lost with this tab still shows as
    // "didn't save" at the next sign-in and on the manager's list (4.15, 8.10). One that lands after its
    // punch, or races it, is a no-op. "I'm going home now" isn't an intent kind: it sends none.
    if (kind !== 'leaving') {
      queue.sendIntent({ actionKey: pending.actionKey, kind, sessionToken: session.token, sessionDeadline: session.deadline, countdownStartedAt: now });
    }
    // Sent at once, even with an extend in flight: a punch that hits the clock subject lock fails
    // retryably and the queue tries again, on the commit grant if the session token is refused.
    queue.start({
      actionKey: pending.actionKey,
      kind: pending.kind,
      body: pending.body,
      workerId: session.data.worker.id ?? null,
      sessionToken: session.token,
      sessionDeadline: session.deadline,
      grant: session.grant,
      committedAt: now,
      atServerMs,
    });
  }, [extendSession, queue, send]);

  const clockIn = useCallback((categoryId: string | null, categoryName: string | null = null) => {
    const w = workerNow(modelRef.current);
    if (!w || w.worker.status !== 'clocked_out') return;
    beginImmediateSave('clock_in', {
      workCategoryId: categoryId,
      assignmentVersion: w.worker.assignment_version,
    }, { categoryName });
  }, [beginImmediateSave]);

  const clockOutNow = useCallback(() => {
    const w = workerNow(modelRef.current);
    if (!w || w.worker.status !== 'working') return;
    beginImmediateSave('clock_out', { shiftId: w.worker.active_shift?.id ?? null, ...shiftCheckBody(w.s) });
  }, [beginImmediateSave]);

  const clockOut = useCallback(() => {
    const w = workerNow(modelRef.current);
    if (!w || w.worker.status !== 'working') return;
    // A shift under 1 paid hour gets its own step before saving (4.21); the server's times decide.
    // Only from `working`: clocking out from a break goes through endBreak and its meal question.
    const inMs = isoMs(w.worker.active_shift?.clocked_in_at);
    if (!w.s.shiftCheck && inMs !== null && w.serverMs !== null && activeShiftPaidSeconds(w.worker, w.serverMs) * 1000 < SHORT_SHIFT_MS) {
      send({ type: 'SHOW_VIEW', view: 'shortCheck' });
      return;
    }
    clockOutNow();
  }, [clockOutNow, send]);

  const chooseBreakType = useCallback((choice: KioskBreakType | KioskBreakOption) => {
    const w = workerNow(modelRef.current);
    if (!w || w.worker.status !== 'working') return;
    const option = typeof choice === 'string' ? null : choice;
    beginImmediateSave('break_start', {
      breakType: option ? option.kind : (choice as KioskBreakType),
      ...(option?.company_break_type_id ? { companyBreakTypeId: option.company_break_type_id } : {}),
      shiftId: w.worker.active_shift?.id ?? null,
      ...(w.s.shiftCheck === 'still_working' ? { shiftCheck: 'still_working' as const } : {}),
    });
  }, [beginImmediateSave]);

  const startBreak = useCallback(() => {
    const w = workerNow(modelRef.current);
    if (!w || w.worker.status !== 'working') return;
    const options = breakOptionsOf(w.worker, modelRef.current.config.breakTypes);
    if (options.length === 0) return;
    // One offered break (the lunch-only default) needs no "which break" step (4.8).
    if (options.length === 1) chooseBreakType(options[0]);
    else send({ type: 'SHOW_VIEW', view: 'breakType' });
  }, [chooseBreakType, send]);

  const endBreak = useCallback((withClockOut: boolean) => {
    const w = workerNow(modelRef.current);
    if (!w || w.worker.status !== 'on_break') return;
    const kind: ActionKind = withClockOut ? 'break_end_clock_out' : 'break_end';
    const brk = w.worker.active_break;
    const startedMs = isoMs(brk?.started_at);
    // The meal question: one minute before the recorded minimum, never after a long-break check answer (4.9, 4.19),
    // and only where the company asks it (W-B1, off by default). Otherwise the answer is left out and the server
    // applies the company's policy.
    const asks = w.worker.meal_relief_question === true
      && !w.s.breakCheck
      && brk?.break_type === 'unpaid_meal'
      && brk.open_check?.state !== 'long'
      && startedMs !== null && w.serverMs !== null && w.serverMs - startedMs >= mealQuestionMs(w.worker);
    if (asks) {
      send({ type: 'SHOW_VIEW', view: 'mealQuestion', mealKind: kind });
      return;
    }
    beginImmediateSave(kind, endBreakBody(w.s, w.worker));
  }, [beginImmediateSave, send]);

  const answerMeal = useCallback((fullyRelieved: boolean) => {
    const w = workerNow(modelRef.current);
    if (!w || w.s.view !== 'mealQuestion' || w.worker.status !== 'on_break') return;
    beginImmediateSave(w.s.mealKind ?? 'break_end', { ...endBreakBody(w.s, w.worker), fullyRelieved });
  }, [beginImmediateSave]);

  const answerCheck = useCallback((answer: 'still_working' | 'forgot_clock_out' | 'still_on_break' | 'forgot_break_end') => {
    const w = workerNow(modelRef.current);
    if (!w) return;
    if (answer !== 'forgot_clock_out') {
      send({ type: 'CHECK_ANSWER', answer });
      return;
    }
    if (w.s.view !== 'shiftCheck') return;
    // "No, I forgot to clock out": straight to one save, working or on a break (4.20). No meal question.
    if (w.worker.status === 'on_break') {
      beginImmediateSave('break_end_clock_out', {
        shiftId: w.worker.active_shift?.id ?? null,
        breakId: w.worker.active_break?.id ?? null,
        shiftCheck: 'forgot_clock_out',
      });
    } else if (w.worker.status === 'working') {
      beginImmediateSave('clock_out', { shiftId: w.worker.active_shift?.id ?? null, shiftCheck: 'forgot_clock_out' });
    }
  }, [beginImmediateSave, send]);

  const reportLeaving = useCallback(() => {
    const w = workerNow(modelRef.current);
    if (!w || !leavingOffered(w.worker)) return;
    beginImmediateSave('leaving', {}, { lostAt: w.worker.last_action_problem?.at ?? null });
  }, [beginImmediateSave]);

  const back = useCallback(() => send({ type: 'BACK' }), [send]);
  const page = useCallback((delta: 1 | -1) => send({ type: 'PAGE', delta }), [send]);

  // ----- Countdown (4.10) -----
  const cancelCountdown = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'countdown') return;
    if (s.pending.kind !== 'leaving') {
      queue.cancelIntent({
        actionKey: s.pending.actionKey,
        reason: 'canceled',
        sessionToken: s.session.token,
        sessionDeadline: s.session.deadline,
        grant: s.session.grant,
        sessionLive: true,
      });
    }
    lastActivityRef.current = monotonicNow();
    send({ type: 'CANCEL_COUNTDOWN', now: monotonicNow() });
  }, [queue, send]);

  const commit = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'countdown') return;
    const now = monotonicNow();
    const atServerMs = sessionServerNow(s.session, modelRef.current.config.serverClock, now);
    const { pending } = s;
    // The reducer leaves `countdown` in this dispatch, so a second "now" or the timer can't commit again.
    send({ type: 'COMMIT', now, atServerMs });
    const commitEpoch = epochRef.current;
    const startDelivery = () => {
      // The wait for an extend may outlast the session: if the screen was cleared, stopped or replaced meanwhile,
      // this action must not start against a session that is gone.
      const now2 = modelRef.current.state;
      if (epochRef.current !== commitEpoch || now2.kind !== 'saving' || now2.pending.actionKey !== pending.actionKey) return;
      const current = sessionOf(modelRef.current.state);
      const session = current?.token === s.session.token ? current : s.session;
      queue.start({
        actionKey: pending.actionKey,
        kind: pending.kind,
        body: pending.body,
        workerId: session.data.worker.id ?? null,
        sessionToken: session.token,
        sessionDeadline: session.deadline,
        grant: session.grant,
        committedAt: now,
        atServerMs,
      });
    };
    // An extend in flight finishes first, so the two never race on the clock subject lock (4.10).
    const waitFor = extendInFlightRef.current;
    if (waitFor && waitFor.token === s.session.token) void waitFor.promise.finally(startDelivery);
    else startDelivery();
  }, [queue, send]);

  const commitNow = commit;

  const commitAt = model.state.kind === 'countdown' ? model.state.commitAt : null;
  useEffect(() => {
    if (commitAt === null) return undefined;
    return scheduleAt(commitAt, () => {
      // A timer that fires long after its time means the tablet slept: never commit late (4.10).
      if (commitIsLate(monotonicNow(), commitAt, lastTickRef.current)) dropCountdown(true);
      else commit();
    });
  }, [commitAt, commit, dropCountdown]);

  // ----- "We don't know" and the final card (4.15) -----
  const retryNow = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'saveFailed' || s.inFlight) return;
    const now = monotonicNow();
    if (now - lastRetryAtRef.current < REPEAT_TAP_MS) return;
    lastRetryAtRef.current = now;
    queue.retryNow(s.pending.actionKey);
  }, [queue]);

  const failedExit = useCallback(() => leaveFailed(true), [leaveFailed]);

  const unconfirmedClearsAt = model.state.kind === 'unconfirmed' ? model.state.clearsAt : null;
  useEffect(() => {
    if (unconfirmedClearsAt === null) return undefined;
    return scheduleAt(unconfirmedClearsAt, () => send({ type: 'UNCONFIRMED_TIMEOUT', now: monotonicNow() }));
  }, [unconfirmedClearsAt, send]);

  // ----- Delivery results: they reach the screen only while that action's own screen shows (P11) -----
  const onScreen = (actionKey: string): boolean => {
    const s = modelRef.current.state;
    return (s.kind === 'saving' || s.kind === 'saveFailed' || s.kind === 'unconfirmed') && s.pending.actionKey === actionKey;
  };

  const handleDeliveryEvent = useCallback((event: DeliveryEvent) => {
    if (event.type === 'banners') {
      setBanners(queue.banners());
      return;
    }
    const { delivery } = event;
    const key = delivery.actionKey;
    switch (event.type) {
      case 'attempt':
        send({ type: 'DELIVERY_ATTEMPT', actionKey: key });
        return;
      case 'failed':
        if (onScreen(key)) send({ type: 'SAVE_FAILED', actionKey: key, nextAt: delivery.nextAt, now: monotonicNow() });
        return;
      case 'saved': {
        if (!onScreen(key)) {
          send({ type: 'DELIVERY_SAVED_LATE', actionKey: key, now: monotonicNow() });
          return;
        }
        const s = modelRef.current.state;
        const session = s.kind === 'saving' || s.kind === 'saveFailed' ? s.session : null;
        const pending = s.kind === 'saving' || s.kind === 'saveFailed' ? s.pending : null;
        const nextSession = session ? buildNextSession(event.result, session, event.sentAt) : null;
        const forgotFlow = pending?.body.shiftCheck === 'forgot_clock_out' || pending?.body.breakCheck === 'forgot_break_end';
        const hasReviewExceptions = 'review_exceptions' in event.result && (event.result.review_exceptions?.length ?? 0) > 0;
        const undoable = Boolean(
          session
          && !nextSession
          && !forgotFlow
          && pending?.body.breakCheck !== 'still_on_break'
          && !hasReviewExceptions
          && !('undo_available' in event.result && event.result.undo_available === false)
          && event.result.action !== 'leaving',
        );
        // Undo is offered only well inside the server's 15 s limit, counted from the time it recorded the punch.
        // The session has to be there to take it, so never past the session's end either.
        const undoUntil = pending && session
          ? Math.min(session.deadline, undoOfferEnds(event.result, sessionServerNow(session, modelRef.current.config.serverClock), monotonicNow(), pending.countdownStartedAt))
          : null;
        const canUndo = undoable && undoUntil !== null && monotonicNow() < undoUntil;
        // "Worked during lunch? Tell your manager" needs the live session, so it keeps it open too (W-B v2.1).
        const lunchReport = session && !nextSession ? reportableEndedLunch(event.result) : null;
        const keepOpen = canUndo || lunchReport !== null;
        epochRef.current += 1;
        // Keep the session open during the 5 s Undo window; close it on Done or auto-return.
        // A leaving report ended its session in the same transaction (8.10): nothing to send.
        if (session && !nextSession && !keepOpen && event.result.action !== 'leaving') endServerSession(session);
        else if (session && !keepOpen) queue.endSession(session.token);
        send({ type: 'SAVE_OK', actionKey: key, result: event.result, nextSession, canUndo, undoUntil, lunchReport, now: monotonicNow() });
        return;
      }
      case 'gaveUp':
        if (onScreen(key) && modelRef.current.state.kind !== 'unconfirmed') {
          const s = modelRef.current.state;
          // The final card ends the session at once (4.15, R2-NSF2).
          if (s.kind === 'saving' || s.kind === 'saveFailed') {
            epochRef.current += 1;
            endServerSession(s.session);
          }
          send({ type: 'GIVE_UP', actionKey: key, now: monotonicNow() });
        } else {
          send({ type: 'DELIVERY_ENDED_LATE', actionKey: key, now: monotonicNow() });
        }
        return;
      case 'refused': {
        const err = event.error;
        if (err instanceof KioskApiError && DeliveryQueue.isDeviceStop(err)) {
          handleDeviceError(err);
          return;
        }
        const code = err instanceof KioskApiError ? err.code : 'kiosk_error';
        const mapping = mapErrorCode(code, { kind: delivery.kind });
        if (mapping.logged) console.warn(`[kiosk] ${code} on ${delivery.kind}: the server saw this action key before with a different body`);
        if (!onScreen(key)) {
          send({ type: 'DELIVERY_ENDED_LATE', actionKey: key, now: monotonicNow() });
          return;
        }
        const details = err instanceof KioskApiError ? err.details ?? {} : {};
        const now = monotonicNow();
        switch (mapping.next) {
          case 'idleNoAccess':
            clearToIdle({ kind: 'noAccess' }, false);
            return;
          case 'mealQuestion':
            send({ type: 'SAVE_REFUSED', actionKey: key, bodyKey: 'notice.generic.b', view: 'mealQuestion', over30: true, now });
            return;
          case 'checkView':
            send({
              type: 'SAVE_REFUSED',
              actionKey: key,
              bodyKey: 'notice.generic.b',
              view: code === 'shift_check_required' ? 'shiftCheck' : 'breakCheck',
              now,
            });
            return;
          case 'workerNewTiles': {
            const fresh = details.worker as Partial<KioskWorker> | undefined;
            const workerPatch: Partial<KioskWorker> = {};
            if (fresh && Array.isArray(fresh.allowed_work_categories)) workerPatch.allowed_work_categories = fresh.allowed_work_categories;
            if (fresh && typeof fresh.assignment_version === 'number') workerPatch.assignment_version = fresh.assignment_version;
            send({ type: 'SAVE_REFUSED', actionKey: key, bodyKey: 'notice.workListChanged.b', tone: 'info', workerPatch, now });
            return;
          }
          case 'workerStatusCorrected': {
            const status = details.worker_status;
            const workerPatch: Partial<KioskWorker> = {};
            if (status === 'clocked_out' || status === 'working' || status === 'on_break') {
              workerPatch.status = status;
              workerPatch.active_shift = (details.active_shift as KioskWorker['active_shift']) ?? null;
              workerPatch.active_break = (details.active_break as KioskWorker['active_break']) ?? null;
            }
            send({ type: 'SAVE_REFUSED', actionKey: key, bodyKey: 'notice.statusChanged.b', workerPatch, now });
            return;
          }
          case 'workerRefresh': {
            const s = modelRef.current.state;
            const problem = s.kind === 'saving' || s.kind === 'saveFailed' ? s.session.data.worker.last_action_problem : null;
            const workerPatch: Partial<KioskWorker> = delivery.kind === 'leaving' && problem
              ? { last_action_problem: { ...problem, can_report_leaving: false } }
              : {};
            send({ type: 'SAVE_REFUSED', actionKey: key, bodyKey: 'notice.generic.b', workerPatch, now });
            return;
          }
          default:
            send({ type: 'SAVE_REFUSED', actionKey: key, bodyKey: mapping.bodyKey ?? 'notice.generic.b', now });
        }
        return;
      }
      default:
    }
  }, [clearToIdle, endServerSession, handleDeviceError, queue, send]);

  useEffect(() => queue.subscribe(handleDeliveryEvent), [queue, handleDeliveryEvent]);
  useEffect(() => () => queue.dispose(), [queue]);

  // ----- Still here and the session's end (4.13, 7.1) -----
  const kindNow = model.state.kind;
  const watched = kindNow === 'worker' || kindNow === 'saveFailed' ? model.state as Extract<KioskState, { kind: 'worker' | 'saveFailed' }> : null;
  const stillHereUntil = watched?.stillHere?.until ?? null;
  const watchedDeadline = watched?.session.deadline ?? null;
  const [activity, setActivity] = useState(0);

  // Every worker screen starts its own 45 s: a refusal or a check answer is a fresh screen to read.
  const screenSeq = model.screenSeq;
  useEffect(() => {
    if (kindNow === 'worker' || kindNow === 'saveFailed') lastActivityRef.current = monotonicNow();
  }, [kindNow, screenSeq]);

  // "Still here?" opens after 45 s without a tap, never later than 25 s before the server session ends.
  useEffect(() => {
    if (watchedDeadline === null || stillHereUntil !== null) return undefined;
    const due = Math.min(lastActivityRef.current + IDLE_WARN_MS, watchedDeadline - STILL_HERE_LEAD_MS);
    return scheduleAt(due, () => {
      const s = modelRef.current.state;
      if ((s.kind !== 'worker' && s.kind !== 'saveFailed') || s.stillHere) return;
      send({ type: 'STILL_HERE_OPEN', until: monotonicNow() + STILL_HERE_MS });
    });
  }, [watchedDeadline, stillHereUntil, activity, screenSeq, send]);

  const stillHereTimedOut = useCallback(() => {
    const kind = modelRef.current.state.kind;
    if (kind === 'saveFailed') leaveFailed(true);
    else timeOut(true);
  }, [leaveFailed, timeOut]);

  useEffect(() => {
    if (stillHereUntil === null) return undefined;
    return scheduleAt(stillHereUntil, stillHereTimedOut);
  }, [stillHereUntil, stillHereTimedOut]);

  // The server session's own end: a backstop if every timer above slept through it.
  useEffect(() => {
    if (watchedDeadline === null) return undefined;
    return scheduleAt(watchedDeadline, () => {
      const kind = modelRef.current.state.kind;
      if (kind === 'saveFailed') leaveFailed(false);
      else timeOut(false);
    });
  }, [watchedDeadline, leaveFailed, timeOut]);

  const stillHereYes = useCallback(() => {
    const s = modelRef.current.state;
    if ((s.kind !== 'worker' && s.kind !== 'saveFailed') || !s.stillHere || s.stillHere.limit) return;
    lastActivityRef.current = monotonicNow();
    // Already at the 15-minute cap: say so now, with no round trip and no flash of the ordinary dialog.
    if (sessionAtCap(s.session)) {
      send({ type: 'STILL_HERE_OPEN', until: limitUntil(s.session, monotonicNow()), limit: true });
      return;
    }
    send({ type: 'STILL_HERE_CLOSE' });
    setActivity((n) => n + 1);
    void extendSession('stillHere');
  }, [extendSession, send]);

  const stillHereExit = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind === 'saveFailed') {
      leaveFailed(true);
      return;
    }
    if (s.kind !== 'worker') return;
    // After a saved work switch or earlier stop, something was changed: say nothing on idle.
    // OK at the time limit, or Exit: nothing was changed.
    clearToIdle(exitMessage(s, s.view === 'mealQuestion' && !s.stillHere?.limit
      ? { kind: 'breakNotEnded' }
      : { kind: 'done', still: stillKeyFor(s.session.data.worker) }), true);
  }, [clearToIdle, exitMessage, leaveFailed]);

  // Any touch on a worker screen is activity; with under 60 s left it also extends in the background (7.1).
  // On the success screen a touch restarts the 15 s, but not during its first second (4.12, R3-N3).
  useEffect(() => {
    const onActivity = (event: Event) => {
      const s = modelRef.current.state;
      const now = monotonicNow();
      if (s.kind === 'success') {
        const target = event.target instanceof Element ? event.target : null;
        if (target?.closest('[data-kiosk-undo], [data-kiosk-done], [data-kiosk-new-shift]')) return;
        if (now - s.shownAt >= INPUT_LOCK_MS) send({ type: 'SUCCESS_TAP', now });
        return;
      }
      if ((s.kind !== 'worker' && s.kind !== 'saveFailed') || s.stillHere) return;
      lastActivityRef.current = now;
      setActivity((n) => n + 1);
      const session = s.session;
      if (session.deadline - now < EXTEND_BELOW_MS && !sessionAtCap(session)) void extendSession('background');
    };
    document.addEventListener('pointerdown', onActivity, true);
    document.addEventListener('keydown', onActivity, true);
    return () => {
      document.removeEventListener('pointerdown', onActivity, true);
      document.removeEventListener('keydown', onActivity, true);
    };
  }, [extendSession, send]);

  // Sleep and background tabs (4.10): a 250 ms tick that comes more than 2 s late.
  const sleepWatch = kindNow === 'countdown' || kindNow === 'worker' || kindNow === 'saveFailed' || kindNow === 'saving';
  useSleepGap(() => {
    const s = modelRef.current.state;
    if (s.kind === 'countdown' && monotonicNow() >= s.commitAt) dropCountdown(true);
    queue.tick();
  }, sleepWatch, SLEEP_GAP_MS, lastTickRef);

  // Undo is gone: nothing else needs the session, so end it on the server now, even if taps keep the
  // success screen up for a while (review 1, 4). Done and the auto-return then have nothing to end.
  const closeUndo = useCallback(() => {
    send({ type: 'UNDO_CLOSE', now: monotonicNow() });
    const s = modelRef.current.state;
    if (s.kind === 'success' && !s.canUndo && !s.keepSession && s.session) endServerSession(s.session);
  }, [send, endServerSession]);

  // A tablet that wakes on any screen resumes unattended deliveries at once, idle and the result screens included (9).
  // A success screen that was hidden (the tablet slept) closes when it's visible again: the next person
  // must never see the last worker's name, start their new shift or report their lunch, and its clock
  // may not have counted the sleep (final review, item 1). The punch is already saved. An Undo already
  // sent is marked at once: it settles, Undo never comes back, and then the screen closes too (after a long
  // sleep it closes without waiting).
  // Hidden for 15 s or more, whatever screen it wakes on ends, because an answer can land while it's hidden:
  // a worker screen as "Still here?" running out does, a sign-in unseen, a punch still sending left to the
  // queue. Only the wall clock counts a sleep on every tablet, so it measures how long this was; if someone
  // changes the tablet's time meanwhile, the worst case is signing in again.
  useEffect(() => {
    let hidden: { at: number; mono: number; onSuccess: boolean } | null = null;
    const onWake = () => {
      const s = modelRef.current.state;
      if (document.visibilityState !== 'visible') {
        // The first event counts: a repeat must not shorten the sleep.
        hidden ??= { at: Date.now(), mono: monotonicNow(), onSuccess: s.kind === 'success' };
        if (s.kind === 'success' && s.undoing) send({ type: 'SUCCESS_SLEPT' });
        return;
      }
      const slept = hidden;
      hidden = null;
      if (slept) {
        const long = Math.max(Date.now() - slept.at, monotonicNow() - slept.mono) >= HIDDEN_SIGN_OUT_MS;
        if (s.kind === 'success') {
          // A result that came in during a short cover was never seen, so it stays for its own worker.
          if (slept.onSuccess || long) leaveSuccessAfterSleep(long);
        } else if (long && s.kind === 'saving') {
          leaveFailed(true);
        } else if (long && s.kind === 'checking') {
          clearToIdle({ kind: 'signInAgain' }, false);
          // The old request's answer is closed unseen; it mustn't hold up the next person's sign-in.
          signInFlightRef.current = false;
        } else if (long && s.kind === 'unconfirmed') {
          unconfirmedExit();
        } else if (long) {
          stillHereTimedOut();
        }
      }
      queue.tick();
    };
    document.addEventListener('visibilitychange', onWake);
    return () => document.removeEventListener('visibilitychange', onWake);
  }, [clearToIdle, leaveFailed, queue, send, leaveSuccessAfterSleep, stillHereTimedOut, unconfirmedExit]);

  // ----- Success (4.12) -----
  const successClearsAt = model.state.kind === 'success' && !model.state.undoing ? model.state.clearsAt : null;
  useEffect(() => {
    if (successClearsAt === null) return undefined;
    return scheduleAt(successClearsAt, done);
  }, [successClearsAt, done]);

  // Undo's offer ends inside the server's limit, however long taps keep the screen up.
  const undoUntil = model.state.kind === 'success' && model.state.canUndo && !model.state.undoing ? model.state.undoUntil : null;
  useEffect(() => {
    if (undoUntil === null) return undefined;
    return scheduleAt(undoUntil, closeUndo);
  }, [undoUntil, closeUndo]);

  const undo = useCallback(() => {
    const s = modelRef.current.state;
    const token = tokenRef.current;
    if (s.kind !== 'success' || !s.canUndo || s.undoing || !s.session || !s.pending || !token) return;
    if (s.undoUntil !== null && monotonicNow() >= s.undoUntil) return;
    const actionKey = s.pending.actionKey;
    const undoneKind = s.pending.kind;
    const sessionToken = s.session.token;
    const undoEpoch = epochRef.current;
    const onUndoScreen = () => epochRef.current === undoEpoch && modelRef.current.state.kind === 'success';
    send({ type: 'UNDO_START' });
    // A failed Undo that leaves nothing to undo and nothing else needing the session ends it on the server
    // now, once, as Undo closing does; never when the server has already ended it (review 2, 3).
    const failed = (errorKey: StringKey, serverEnded: boolean) => {
      send({ type: 'UNDO_FAILED', errorKey, sessionEnded: serverEnded, now: monotonicNow() });
      const sNow = modelRef.current.state;
      if (sNow.kind !== 'success') return;
      // The tablet slept while this was sent: say what happened on idle, never on the last worker's screen.
      if (sNow.slept) {
        clearToIdle({ kind: 'undoAfterSleep', outcome: errorKey === 'success.undoUnknown' ? 'unknown' : 'expired', action: undoneKind }, !serverEnded);
        return;
      }
      if (!serverEnded && !sNow.canUndo && !sNow.keepSession && sNow.session) endServerSession(sNow.session);
    };
    // No answer may still mean it was undone. The server checks for a replay before its 15 s window,
    // so the same request is safe to send again while the session lives.
    const attempt = (resendsLeft: number) => {
      const sentAt = monotonicNow();
      kioskApi.undoAction(token, sessionToken, { actionKey })
        .then((res) => {
          if (!onUndoScreen()) return;
          const sNow = modelRef.current.state;
          if (sNow.kind === 'success' && sNow.slept) {
            clearToIdle({ kind: 'undoAfterSleep', outcome: 'undone', action: res.undone_action }, true);
            return;
          }
          lastActivityRef.current = monotonicNow();
          send({ type: 'UNDO_OK', undoneAction: res.undone_action, worker: res.worker, serverNow: res.server_now, sentAt, now: monotonicNow() });
        })
        .catch((err: unknown) => {
          if (!onUndoScreen()) return;
          if (handleDeviceError(err)) return;
          if (classifyKioskError(err).type === 'retryable') {
            const sNow = modelRef.current.state;
            const live = sNow.kind === 'success' && sNow.session !== null && monotonicNow() < sNow.session.deadline;
            if (resendsLeft > 0 && live) attempt(resendsLeft - 1);
            // Past its deadline the server has already ended the session.
            else failed('success.undoUnknown', !live);
            return;
          }
          const code = err instanceof KioskApiError ? err.code : '';
          const expired = code === 'undo_window_expired'
            || code === 'undo_not_available'
            || code === 'undo_not_latest'
            || code === 'action_not_found'
            || isSessionInvalidCode(code);
          failed(expired ? 'success.undoExpired' : 'success.undoFailed', isSessionInvalidCode(code));
        });
    };
    attempt(UNDO_RESENDS);
  }, [clearToIdle, endServerSession, handleDeviceError, send]);

  const newShift = useCallback(() => {
    const s = modelRef.current.state;
    if (s.kind !== 'success' || !s.nextSession) return;
    epochRef.current += 1;
    lastActivityRef.current = monotonicNow();
    send({ type: 'NEW_SHIFT', now: monotonicNow() });
  }, [send]);

  // ----- Keys (10): Escape is Exit on worker screens, Cancel on the countdown and Yes in Still here -----
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || event.defaultPrevented) return;
      const s = modelRef.current.state;
      if (s.kind === 'countdown') {
        event.preventDefault();
        cancelCountdown();
      } else if ((s.kind === 'worker' || s.kind === 'saveFailed') && s.stillHere) {
        event.preventDefault();
        if (s.stillHere.limit) stillHereExit();
        else stillHereYes();
      } else if (s.kind === 'worker') {
        event.preventDefault();
        exit();
      } else if (s.kind === 'saveFailed') {
        // The "we don't know" card's Exit keeps the retries going (4.15, 10).
        event.preventDefault();
        failedExit();
      }
    };
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, [cancelCountdown, exit, failedExit, stillHereExit, stillHereYes]);

  return {
    model,
    deviceToken,
    digit,
    deleteDigit,
    erase,
    changeCode,
    continueEntry,
    retryOffline,
    openSetup,
    pair: (code) => { void pair(code); },
    setupEdit,
    setupBack,
    startClock,
    exit,
    notMe,
    done,
    clockIn,
    clockOut,
    clockOutAnyway: clockOutNow,
    startBreak,
    chooseBreakType,
    endBreak,
    answerMeal,
    answerCheck,
    reportLeaving,
    back,
    page,
    requestPayStub,
    payStubBusy,
    openSwitchWork,
    switchWork,
    switchBusy,
    openStoppedEarlier,
    saveStoppedEarlier,
    stoppedEarlierBusy,
    cancelCountdown,
    commitNow,
    retryNow,
    failedExit,
    unconfirmedExit,
    stillHereYes,
    stillHereExit,
    newShift,
    undo,
    banners,
    serverNow,
  };
}
