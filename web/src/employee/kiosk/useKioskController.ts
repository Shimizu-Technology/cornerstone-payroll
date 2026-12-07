// Side effects for the time clock: API calls, epoch fencing, the status
// heartbeat, session lifetime and the timers the reducer can't own (kiosk
// spec 7.1, 9). Every screen change goes through kioskReducer.
//
// The device token is the only value kept in browser storage, and kiosk.tsx
// owns that storage: it passes readToken/persistToken in. The worker session
// stays in React memory.

import { useCallback, useEffect, useRef, useState } from 'react';
import {
  generateKioskActionKey,
  isSessionInvalidCode,
  kioskApi,
  KioskNetworkError,
  type KioskPairResponse,
  type KioskSessionResponse,
} from '../kiosk-api';
import { classifyKioskError, mapErrorCode, setupErrorFrom, signInFailureFrom, stopReasonForCode } from './errors';
import {
  entryReady,
  initialModel,
  kioskReducer,
  PARTIAL_CLEAR_MS,
  SLOW_NOTE_MS,
  stillKeyFor,
  type ActionKind,
  type DeviceSnapshot,
  type IdleMessage,
  type KioskEvent,
  type KioskModel,
  type Session,
  type StopReason,
} from './state';
import { deadlineFromServer, monotonicNow, serverNowMs } from './timers';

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

/** The exact request a worker submitted, kept only for a retry in the same session. */
interface PendingPunch {
  epoch: number;
  kind: 'clock_in' | 'clock_out';
  actionKey: string;
  workCategoryId: string | null;
  assignmentVersion: number;
  shiftId: string | null;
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
  return {
    token: res.session_token,
    data: res,
    deadline,
    maxDeadline,
    grant: res.commit_grant && grantDeadline !== null ? { token: res.commit_grant.token, expiresAt: grantDeadline } : null,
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
  punch: (kind: 'clock_in' | 'clock_out', choice: { workCategoryId: string | null }) => void;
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
  const sessionTimerRef = useRef<number | null>(null);
  const pendingRef = useRef<PendingPunch | null>(null);
  const heartbeatFailuresRef = useRef(0);
  const statusInFlightRef = useRef(false);
  const signInFlightRef = useRef(false);

  const send = useCallback((event: KioskEvent) => {
    const next = kioskReducer(modelRef.current, event);
    if (next === modelRef.current) return;
    modelRef.current = next;
    setModel(next);
  }, []);

  const cancelSessionTimer = useCallback(() => {
    if (sessionTimerRef.current !== null) {
      window.clearTimeout(sessionTimerRef.current);
      sessionTimerRef.current = null;
    }
  }, []);

  const currentSession = (): Session | null => {
    const s = modelRef.current.state;
    return s.kind === 'worker' || s.kind === 'countdown' || s.kind === 'saving' || s.kind === 'saveFailed' || s.kind === 'success'
      ? s.session
      : null;
  };

  const stop = useCallback((reason: StopReason, extra: { until?: string | null; requiresManager?: boolean } = {}) => {
    epochRef.current += 1;
    cancelSessionTimer();
    pendingRef.current = null;
    // Only revoked, expired and switched off remove the device token (4.16).
    if (reason === 'revoked' || reason === 'expired' || reason === 'switchedOff') {
      persistToken(null);
      tokenRef.current = null;
      setDeviceToken(null);
    }
    send({ type: 'STOP', reason, ...extra });
  }, [cancelSessionTimer, persistToken, send]);

  /** A final device error from any call: the stop screen. Returns true when handled. */
  const handleDeviceError = useCallback((err: unknown): boolean => {
    const classified = classifyKioskError(err);
    if (classified.type !== 'api') return false;
    const reason = stopReasonForCode(classified.code);
    if (!reason) return false;
    stop(reason);
    return true;
  }, [stop]);

  const clearToIdle = useCallback((message: IdleMessage | null, endServerSession: boolean) => {
    const session = currentSession();
    const token = tokenRef.current;
    epochRef.current += 1;
    cancelSessionTimer();
    pendingRef.current = null;
    send({ type: 'CLEAR', message, now: monotonicNow() });
    if (!endServerSession || !token || !session) return;
    const clearedEpoch = epochRef.current;
    kioskApi.endSession(token, session.token).catch((err: unknown) => {
      // Another worker may have signed in since; leave their screen alone.
      if (epochRef.current !== clearedEpoch) return;
      handleDeviceError(err);
    });
  }, [cancelSessionTimer, handleDeviceError, send]);

  // ----- Boot -----
  const boot = useCallback((token: string | null) => {
    const seq = ++bootSeqRef.current;
    if (!token) {
      send({ type: 'NO_DEVICE' });
      return;
    }
    send({ type: 'BOOT' });
    kioskApi.status(token)
      .then((res) => {
        if (bootSeqRef.current !== seq) return;
        heartbeatFailuresRef.current = 0;
        send({ type: 'DEVICE_READY', snapshot: res, now: monotonicNow() });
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
      persistToken(res.device_token);
      tokenRef.current = res.device_token;
      setDeviceToken(res.device_token);
      bootSeqRef.current += 1;
      heartbeatFailuresRef.current = 0;
      send({ type: 'PAIRED', snapshot, now: monotonicNow() });
    } catch (err) {
      send({ type: 'SETUP_FAILED', error: setupErrorFrom(err) });
    }
  }, [persistToken, send]);

  const setupEdit = useCallback(() => send({ type: 'SETUP_EDIT' }), [send]);
  const setupBack = useCallback(() => send({ type: 'SETUP_BACK', now: monotonicNow() }), [send]);
  const startClock = useCallback(() => send({ type: 'START_CLOCK' }), [send]);

  // ----- Status: heartbeat, offline retries, paused re-checks -----
  /** One status call. `onRetryable` decides what a network failure means for the caller. */
  const checkStatus = useCallback((onRetryable: () => void, onOk?: () => void) => {
    const token = tokenRef.current;
    if (!token || statusInFlightRef.current) return;
    statusInFlightRef.current = true;
    kioskApi.status(token)
      .then((res) => {
        heartbeatFailuresRef.current = 0;
        send({ type: 'STATUS_OK', snapshot: res, now: monotonicNow() });
        onOk?.();
      })
      .catch((err: unknown) => {
        if (handleDeviceError(err)) return;
        onRetryable();
      })
      .finally(() => { statusInFlightRef.current = false; });
  }, [handleDeviceError, send]);

  const kind = model.state.kind;
  const onIdleScreen = kind === 'idle' || kind === 'checking';
  const [heartbeatTick, setHeartbeatTick] = useState(0);

  // The idle heartbeat: every 5 minutes and when the tab becomes visible; one
  // failure retries after 10 s, and two in a row show the offline screen (7.1).
  useEffect(() => {
    if (!onIdleScreen) return undefined;
    const delay = heartbeatFailuresRef.current === 1 ? HEARTBEAT_RETRY_MS : HEARTBEAT_MS;
    const run = () => checkStatus(() => {
      heartbeatFailuresRef.current += 1;
      if (heartbeatFailuresRef.current >= 2) {
        heartbeatFailuresRef.current = 0;
        epochRef.current += 1;
        send({ type: 'OFFLINE', now: monotonicNow() });
      } else {
        setHeartbeatTick((n) => n + 1);
      }
    }, () => setHeartbeatTick((n) => n + 1));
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
      const session = buildSession(res, requestStartedAt);
      if (!session) {
        // Unusable or expired on arrival: never render this worker's data.
        closeUnseen();
        send({ type: 'SIGN_IN_FAILED', failure: { kind: 'again' }, now: monotonicNow() });
        return;
      }
      epochRef.current += 1;
      const sessionEpoch = epochRef.current;
      cancelSessionTimer();
      send({ type: 'SIGN_IN_OK', session, now: monotonicNow() });
      sessionTimerRef.current = window.setTimeout(() => {
        if (epochRef.current !== sessionEpoch) return;
        clearToIdle({ kind: 'privacy', still: stillKeyFor(session.data.worker) }, false);
      }, session.deadline - monotonicNow());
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
  }, [cancelSessionTimer, clearToIdle, send, stop]);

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

  // ----- Exits -----
  const exit = useCallback(() => {
    const session = currentSession();
    clearToIdle(session ? { kind: 'done', still: stillKeyFor(session.data.worker) } : null, true);
  }, [clearToIdle]);
  const notMe = useCallback(() => clearToIdle({ kind: 'notMe' }, true), [clearToIdle]);
  const done = useCallback(() => clearToIdle(null, true), [clearToIdle]);

  const openSetup = useCallback(() => send({ type: 'OPEN_SETUP' }), [send]);

  // The success screen clears itself (4.12).
  const successClearsAt = model.state.kind === 'success' ? model.state.clearsAt : null;
  useEffect(() => {
    if (successClearsAt === null) return undefined;
    const id = window.setTimeout(done, Math.max(0, successClearsAt - monotonicNow()));
    return () => window.clearTimeout(id);
  }, [successClearsAt, done]);

  // ----- Punches (today's flow, until W2's countdown replaces it) -----
  const punch = useCallback(async (kindToSend: 'clock_in' | 'clock_out', choice: { workCategoryId: string | null }) => {
    const s = modelRef.current.state;
    const token = tokenRef.current;
    if (s.kind !== 'worker' || s.busy || !token) return;
    const epoch = epochRef.current;
    const session = s.session;

    let pending = pendingRef.current;
    if (!pending || pending.epoch !== epoch || pending.kind !== kindToSend) {
      pending = {
        epoch,
        kind: kindToSend,
        actionKey: generateKioskActionKey(kindToSend === 'clock_in' ? 'kiosk-in' : 'kiosk-out'),
        workCategoryId: choice.workCategoryId,
        assignmentVersion: session.data.worker.assignment_version,
        shiftId: session.data.worker.active_shift?.id ?? null,
      };
      pendingRef.current = pending;
    }
    const submitted = pending;
    send({ type: 'PUNCH_SENT' });
    try {
      const result = submitted.kind === 'clock_in'
        ? await kioskApi.clockIn(token, session.token, {
          actionKey: submitted.actionKey,
          workCategoryId: submitted.workCategoryId,
          assignmentVersion: submitted.assignmentVersion,
        })
        : await kioskApi.clockOut(token, session.token, {
          actionKey: submitted.actionKey,
          shiftId: submitted.shiftId,
        });
      if (epochRef.current !== epoch) return;
      pendingRef.current = null;
      send({ type: 'SAVE_OK', result, now: monotonicNow() });
    } catch (err) {
      if (epochRef.current !== epoch) return;
      const classified = classifyKioskError(err);
      if (classified.type === 'retryable') {
        // The outcome is unknown; a retry resends the same key and body.
        send({ type: 'PUNCH_RETRYABLE', kind: submitted.kind });
        return;
      }
      if (handleDeviceError(err)) return;
      if (isSessionInvalidCode(classified.code)) {
        clearToIdle({ kind: 'privacy', still: stillKeyFor(session.data.worker) }, false);
        return;
      }
      // A final refusal: a new attempt gets a new key.
      pendingRef.current = null;
      const mapping = mapErrorCode(classified.code, { kind: submitted.kind as ActionKind });
      send({ type: 'PUNCH_REFUSED', kind: submitted.kind, bodyKey: mapping.bodyKey ?? 'notice.generic.b' });
    }
  }, [clearToIdle, handleDeviceError, send]);

  useEffect(() => () => cancelSessionTimer(), [cancelSessionTimer]);

  const serverNow = useCallback(() => serverNowMs(modelRef.current.config.serverClock), []);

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
    punch: (k, c) => { void punch(k, c); },
    serverNow,
  };
}
