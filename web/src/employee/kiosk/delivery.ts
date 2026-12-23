// The in-memory delivery list (kiosk spec 4.15, 8.10, 9). Every action that
// reaches commit becomes a Delivery: the same action key and body, resent on
// its own after 2, 4, 8, 15 and 30 seconds, then every 30 seconds, until the
// server answers or the session's commit grant expires. It keeps going after
// the worker leaves and after the next worker signs in; only the controller
// decides whether a result may touch the screen (P11).
//
// Nothing here touches browser storage: the list lives in memory and vanishes
// with the tab. The server's intent record is what makes a lost action visible.

import { kioskApi, KioskApiError, type KioskActionKind, type KioskBreakType, type KioskDeliveryAuth } from '../kiosk-api';
import { classifyKioskError, stopReasonForCode } from './errors';
import type { ActionResult } from './state';
import { monotonicNow } from './timers';

export const RETRY_STEPS_S = [2, 4, 8, 15, 30] as const;
export const NOTICE_RETRY_STEPS_S = [2, 4, 8, 15] as const;
export const SAVED_BANNER_MS = 10 * 60_000;
export const FAIL_BANNER_MS = 12 * 3_600_000;
/** At most 10 actions in memory [J]; an 11th gives up the oldest. */
export const MAX_DELIVERIES = 10;
/** The server accepts notices up to 24 h after a grant expires (8.10). */
export const NOTICE_TTL_MS = 24 * 3_600_000;
export const MAX_QUEUED_MS = 1_200_000;

/** Codes after which a delivery can never land: it stops and is reported as failed (spec 9). */
const STOP_AND_REPORT = new Set([
  'kiosk_session_expired', 'kiosk_session_unauthorized', 'commit_grant_used', 'commit_grant_expired', 'invalid_queued_ms',
]);
/** The session token stopped working: a punch with a live grant carries on with the grant (8.10). */
const SESSION_GONE = new Set(['kiosk_session_expired', 'kiosk_session_unauthorized']);

/** Exactly what a punch sends besides its auth (camelCase, as kioskApi takes it). */
export interface ActionBody {
  workCategoryId?: string | null;
  assignmentVersion?: number;
  shiftId?: string | null;
  breakId?: string | null;
  breakType?: KioskBreakType;
  /** A company-defined break (W-B1); absent for a built-in, which is started by kind. */
  companyBreakTypeId?: string | null;
  fullyRelieved?: boolean;
  breakCheck?: 'still_on_break' | 'forgot_break_end';
  shiftCheck?: 'still_working' | 'forgot_clock_out';
}

export interface DeliveryInit {
  actionKey: string;
  kind: KioskActionKind;
  body: ActionBody;
  /** The opaque worker id, for the next sign-in's notice only; the server's last_action_problem comes first. Never a name. */
  workerId: string | null;
  sessionToken: string;
  /** Monotonic ms when the server session ends. */
  sessionDeadline: number;
  grant: { token: string; expiresAt: number } | null;
  /** Monotonic ms when the count ended: queued_ms counts from here. */
  committedAt: number;
  /** The server's time at commit, for the banners' "from 7:00 AM". */
  atServerMs: number | null;
}

export interface Delivery extends DeliveryInit {
  attempts: number;
  nextAt: number;
  inFlight: boolean;
  /** False once the worker has left the screen (X-Kiosk-Attended: false). */
  attended: boolean;
  /** The session token works only while the worker is signed in; after that the grant does. */
  sessionLive: boolean;
  /** Retries stop here: the grant's expiry, or the session's end with no grant. */
  stopAt: number;
}

export type DeliveryEvent =
  | { type: 'attempt'; delivery: Delivery }
  | { type: 'saved'; delivery: Delivery; result: ActionResult; sentAt: number }
  | { type: 'failed'; delivery: Delivery }
  | { type: 'refused'; delivery: Delivery; error: KioskApiError }
  | { type: 'gaveUp'; delivery: Delivery }
  | { type: 'banners' };

export interface IdleBanners {
  fail: { atServerMs: number | null } | null;
  sending: { kind: KioskActionKind; atServerMs: number | null } | null;
  saved: { kind: KioskActionKind; atServerMs: number | null } | null;
}

interface Notice {
  run: () => Promise<'done' | 'retry'>;
  attempts: number;
  nextAt: number;
  inFlight: boolean;
  expiresAt: number;
  /** An intent notice carries its action key, so a cancel can never overtake it. */
  intentFor?: string;
  /** Runs once the in-flight try settles, whatever it answered; the notice is dropped first. */
  followUp?: () => void;
}

/** The punch for a delivery, with the auth it should use right now. */
export function sendAction(
  deviceToken: string,
  d: Pick<Delivery, 'kind' | 'actionKey' | 'body'>,
  auth: KioskDeliveryAuth & { queuedMs: number },
): Promise<ActionResult> {
  const sessionToken = auth.sessionToken ?? null;
  const common = { actionKey: d.actionKey, commitGrant: auth.commitGrant ?? null, attended: auth.attended, queuedMs: auth.queuedMs };
  const b = d.body;
  switch (d.kind) {
    case 'clock_in':
      return kioskApi.clockIn(deviceToken, sessionToken, { ...common, workCategoryId: b.workCategoryId ?? null, assignmentVersion: b.assignmentVersion });
    case 'clock_out':
      return kioskApi.clockOut(deviceToken, sessionToken, { ...common, shiftId: b.shiftId ?? null, shiftCheck: b.shiftCheck });
    case 'break_start':
      return kioskApi.startBreak(deviceToken, sessionToken, {
        ...common,
        breakType: b.breakType ?? 'paid_rest',
        ...(b.companyBreakTypeId ? { companyBreakTypeId: b.companyBreakTypeId } : {}),
        shiftId: b.shiftId ?? null,
        shiftCheck: b.shiftCheck === 'still_working' ? 'still_working' : undefined,
      });
    case 'break_end':
    case 'break_end_clock_out':
      return kioskApi.endBreak(deviceToken, sessionToken, {
        ...common,
        shiftId: b.shiftId ?? null,
        breakId: b.breakId ?? null,
        fullyRelieved: b.fullyRelieved,
        clockOut: d.kind === 'break_end_clock_out',
        breakCheck: b.breakCheck,
        shiftCheck: b.shiftCheck,
      });
    case 'leaving':
      // A leaving report needs the live session; it has no grant path (8.10).
      if (!sessionToken) return Promise.reject(new Error('leaving needs the live session'));
      return kioskApi.reportLeaving(deviceToken, sessionToken, { actionKey: d.actionKey })
        .then((res): ActionResult => ({ action: 'leaving', reported_at: res.reported_at }));
    default:
      return Promise.reject(new Error('unknown action'));
  }
}

export class DeliveryQueue {
  private deliveries: Delivery[] = [];
  private notices: Notice[] = [];
  private failBanner: { atServerMs: number | null; until: number } | null = null;
  private savedBanner: { kind: KioskActionKind; atServerMs: number | null; until: number } | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private generation = 0;
  private listeners = new Set<(event: DeliveryEvent) => void>();

  private readonly deviceToken: () => string | null;
  private readonly now: () => number;

  constructor(deviceToken: () => string | null, now: () => number = monotonicNow) {
    this.deviceToken = deviceToken;
    this.now = now;
  }

  subscribe(listener: (event: DeliveryEvent) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private emit(event: DeliveryEvent): void {
    for (const listener of [...this.listeners]) listener(event);
  }

  list(): readonly Delivery[] {
    return this.deliveries;
  }

  find(actionKey: string): Delivery | undefined {
    return this.deliveries.find((d) => d.actionKey === actionKey);
  }

  /**
   * The newest delivery still in memory for a worker who just signed in (blue notice, 4.15). It
   * matches on the opaque worker id or on the shift a shift-scoped action belongs to; never on a
   * display name, which two workers can share. With neither, the server's own news speaks.
   */
  forWorker(who: { workerId: string | null; shiftId: string | null }): Delivery | undefined {
    return [...this.deliveries].reverse().find((d) => (
      (who.workerId !== null && d.workerId === who.workerId)
      || (who.shiftId !== null && d.body.shiftId === who.shiftId)
    ));
  }

  // ----- Commit and retries -----

  /** The count ended (or "now"): send at once, and keep resending the same key on failure. */
  start(init: DeliveryInit): Delivery {
    const now = this.now();
    // "I'm going home now" has no grant path: it lives and dies with its session (8.10).
    const grant = init.kind === 'leaving' ? null : init.grant;
    const delivery: Delivery = {
      ...init,
      grant,
      attempts: 0,
      nextAt: now,
      inFlight: false,
      attended: true,
      sessionLive: true,
      stopAt: grant ? grant.expiresAt : init.sessionDeadline,
    };
    this.deliveries.push(delivery);
    while (this.deliveries.length > MAX_DELIVERIES) {
      const oldest = this.deliveries.find((d) => !d.inFlight && d !== delivery);
      if (!oldest) break;
      this.giveUp(oldest);
    }
    this.attempt(delivery);
    return delivery;
  }

  /** Try now (4.15): the same key, at once, unless a try is already in flight. */
  retryNow(actionKey: string): boolean {
    const d = this.find(actionKey);
    if (!d || d.inFlight) return false;
    this.attempt(d);
    return true;
  }

  /** The worker left the "we don't know" screen: retries continue, unattended, on the grant. */
  leave(actionKey: string): void {
    const d = this.find(actionKey);
    if (!d) return;
    d.attended = false;
    d.sessionLive = false;
    this.emit({ type: 'banners' });
  }

  /** The server session ended (Done, Exit, a clear): punches use the grant from now on; a leaving report just stops. */
  endSession(sessionToken: string): void {
    for (const d of [...this.deliveries]) {
      if (d.sessionToken !== sessionToken) continue;
      d.sessionLive = false;
      if (d.kind === 'leaving' && !d.inFlight) this.abandon(d.actionKey);
    }
  }

  /** An extend moved the session's end. */
  extendSession(sessionToken: string, deadline: number): void {
    for (const d of this.deliveries) {
      if (d.sessionToken !== sessionToken) continue;
      d.sessionDeadline = deadline;
      if (!d.grant) d.stopAt = deadline;
    }
  }

  /** Stops resending without a failure report or banner: for a leaving report whose session is over. */
  abandon(actionKey: string): void {
    const d = this.find(actionKey);
    if (d) this.remove(d);
  }

  private authFor(d: Delivery, now: number): KioskDeliveryAuth {
    const live = d.sessionLive && now < d.sessionDeadline;
    if (live || !d.grant) return { sessionToken: d.sessionToken, commitGrant: null, attended: d.attended };
    return { sessionToken: null, commitGrant: d.grant.token, attended: d.attended };
  }

  private attempt(d: Delivery): void {
    const token = this.deviceToken();
    if (!token || d.inFlight) return;
    const now = this.now();
    d.inFlight = true;
    d.attempts += 1;
    // queued_ms: the tablet's monotonic time since the count ended, 0 on the first try (8.10).
    const queuedMs = d.attempts === 1 ? 0 : Math.min(MAX_QUEUED_MS, Math.max(0, Math.round(now - d.committedAt)));
    const sentAt = now;
    const gen = this.generation;
    const auth = this.authFor(d, now);
    const usedGrant = auth.commitGrant != null;
    this.emit({ type: 'attempt', delivery: d });
    sendAction(token, d, { ...auth, queuedMs })
      .then((result) => {
        d.inFlight = false;
        if (this.generation !== gen) return;
        this.remove(d);
        if (!d.attended) {
          this.savedBanner = { kind: d.kind, atServerMs: d.atServerMs, until: this.now() + SAVED_BANNER_MS };
        }
        this.emit({ type: 'saved', delivery: d, result, sentAt });
        this.emit({ type: 'banners' });
      })
      .catch((err: unknown) => {
        d.inFlight = false;
        if (this.generation !== gen || !this.deliveries.includes(d)) return;
        const classified = classifyKioskError(err);
        // A leaving report whose session ended has nothing left to retry with.
        if (d.kind === 'leaving' && !d.sessionLive) {
          this.remove(d);
          return;
        }
        if (classified.type === 'retryable') {
          const step = RETRY_STEPS_S[Math.min(d.attempts - 1, RETRY_STEPS_S.length - 1)];
          d.nextAt = this.now() + step * 1000;
          if (d.nextAt >= d.stopAt) d.nextAt = d.stopAt;
          this.emit({ type: 'failed', delivery: d });
          this.schedule();
          return;
        }
        // The session token was refused but the grant is live: carry on with the grant right away (8.10).
        if (!usedGrant && SESSION_GONE.has(classified.code) && d.kind !== 'leaving' && d.grant && this.now() < d.grant.expiresAt) {
          d.sessionLive = false;
          d.nextAt = this.now();
          this.attempt(d);
          return;
        }
        if (STOP_AND_REPORT.has(classified.code)) {
          this.giveUp(d);
          return;
        }
        // A final refusal: the key is dropped and the server already recorded it (8.10).
        this.remove(d);
        this.emit({ type: 'refused', delivery: d, error: err as KioskApiError });
        if (!d.attended) this.emit({ type: 'banners' });
      });
  }

  /** The grant ran out with no answer: the no-name banner, and a failure report as soon as the server is reachable. */
  private giveUp(d: Delivery): void {
    this.remove(d);
    this.failBanner = { atServerMs: d.atServerMs, until: this.now() + FAIL_BANNER_MS };
    // /failed isn't a leaving report's endpoint: leaving isn't an intent kind (8.10).
    if (d.kind !== 'leaving') this.reportFailed(d);
    this.emit({ type: 'gaveUp', delivery: d });
    this.emit({ type: 'banners' });
  }

  private remove(d: Delivery): void {
    this.deliveries = this.deliveries.filter((x) => x !== d);
    this.schedule();
  }

  // ----- Notices: intent, cancel, failure report (8.10). Fire and forget, retried in memory. -----

  private queueNotice(run: Notice['run'], expiresAt: number, intentFor?: string): void {
    const notice: Notice = { run, attempts: 0, nextAt: this.now(), inFlight: false, expiresAt, intentFor };
    this.notices.push(notice);
    this.runNotice(notice);
  }

  private runNotice(notice: Notice): void {
    notice.inFlight = true;
    notice.attempts += 1;
    const gen = this.generation;
    notice.run()
      .catch((): 'retry' => 'retry')
      .then((outcome) => {
        notice.inFlight = false;
        if (this.generation !== gen) return;
        if (notice.followUp) {
          // A cancel was waiting behind this try: the intent is settled either way, so it never retries.
          this.notices = this.notices.filter((n) => n !== notice);
          notice.followUp();
          this.schedule();
          return;
        }
        if (outcome === 'done') {
          this.notices = this.notices.filter((n) => n !== notice);
        } else {
          const step = NOTICE_RETRY_STEPS_S[Math.min(notice.attempts - 1, NOTICE_RETRY_STEPS_S.length - 1)];
          notice.nextAt = this.now() + step * 1000;
        }
        this.schedule();
      });
  }

  /** Network errors and 5xx retry; any 4xx (intent_not_found included) drops the notice. */
  private static outcome(err: unknown): 'done' | 'retry' {
    return classifyKioskError(err).type === 'retryable' ? 'retry' : 'done';
  }

  /** The countdown started (4.15 step 1). Needs the live session, so it stops with it. */
  sendIntent(p: { actionKey: string; kind: KioskActionKind; sessionToken: string; sessionDeadline: number; countdownStartedAt: number }): void {
    this.queueNotice(async () => {
      const token = this.deviceToken();
      if (!token) return 'done';
      try {
        await kioskApi.sendIntent(token, p.sessionToken, { actionKey: p.actionKey, kind: p.kind, elapsedMs: this.now() - p.countdownStartedAt });
        return 'done';
      } catch (err) {
        return DeliveryQueue.outcome(err);
      }
    }, p.sessionDeadline, p.actionKey);
  }

  /** Cancel, a sleep or a clear during the count closes the server's intent (`canceled` or `dropped`). */
  cancelIntent(p: {
    actionKey: string;
    reason: 'canceled' | 'slept' | 'closed_mid_count';
    sessionToken: string;
    sessionDeadline: number;
    grant: { token: string; expiresAt: number } | null;
    sessionLive: boolean;
  }): void {
    const expiresAt = (p.grant ? p.grant.expiresAt : p.sessionDeadline) + NOTICE_TTL_MS;
    const sendCancel = () => this.queueNotice(async () => {
      const token = this.deviceToken();
      if (!token) return 'done';
      const live = p.sessionLive && this.now() < p.sessionDeadline;
      const auth: KioskDeliveryAuth = live || !p.grant ? { sessionToken: p.sessionToken } : { commitGrant: p.grant.token };
      try {
        await kioskApi.cancelIntent(token, auth, { actionKey: p.actionKey, reason: p.reason });
        return 'done';
      } catch (err) {
        return DeliveryQueue.outcome(err);
      }
    }, expiresAt);
    // A cancel must never reach the server before its own intent: that would leave the intent open for good.
    const intent = this.notices.find((n) => n.intentFor === p.actionKey);
    if (intent?.inFlight) {
      intent.followUp = sendCancel;
      return;
    }
    if (intent) {
      // Still waiting to be resent: it never went through, so drop it instead of cancelling what the server never saw.
      this.notices = this.notices.filter((n) => n !== intent);
      this.schedule();
      return;
    }
    sendCancel();
  }

  private reportFailed(d: Delivery): void {
    const expiresAt = this.now() + NOTICE_TTL_MS;
    this.queueNotice(async () => {
      const token = this.deviceToken();
      if (!token) return 'done';
      const auth: KioskDeliveryAuth = d.grant ? { commitGrant: d.grant.token } : { sessionToken: d.sessionToken };
      try {
        const res = await kioskApi.reportFailed(token, auth, {
          actionKey: d.actionKey,
          kind: d.kind,
          queuedMs: Math.min(MAX_QUEUED_MS, Math.max(0, this.now() - d.committedAt)),
        });
        // The server ignores a report while the grant is live; send it again after it expires (8.10).
        return res?.state === 'grant_live' ? 'retry' : 'done';
      } catch (err) {
        return DeliveryQueue.outcome(err);
      }
    }, expiresAt);
  }

  // ----- Banners on idle (4.2): they name no one -----

  banners(now: number = this.now()): IdleBanners {
    const sending = [...this.deliveries].reverse().find((d) => !d.attended) ?? null;
    return {
      fail: this.failBanner && now < this.failBanner.until ? { atServerMs: this.failBanner.atServerMs } : null,
      sending: sending ? { kind: sending.kind, atServerMs: sending.atServerMs } : null,
      saved: this.savedBanner && now < this.savedBanner.until ? { kind: this.savedBanner.kind, atServerMs: this.savedBanner.atServerMs } : null,
    };
  }

  // ----- One timer for everything that's due -----

  private schedule(): void {
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = null;
    const due: number[] = [];
    for (const d of this.deliveries) if (!d.inFlight) due.push(Math.min(d.nextAt, d.stopAt));
    for (const n of this.notices) if (!n.inFlight) due.push(n.nextAt);
    if (this.failBanner) due.push(this.failBanner.until);
    if (this.savedBanner) due.push(this.savedBanner.until);
    if (due.length === 0) return;
    const wait = Math.max(0, Math.ceil(Math.min(...due) - this.now()));
    this.timer = setTimeout(() => {
      this.timer = null;
      this.tick();
    }, wait);
  }

  /** Runs whatever is due. Public so a wake from sleep can catch up at once. */
  tick(): void {
    const now = this.now();
    for (const d of [...this.deliveries]) {
      if (d.inFlight) continue;
      if (now >= d.stopAt) this.giveUp(d);
      else if (now >= d.nextAt) this.attempt(d);
    }
    for (const n of [...this.notices]) {
      if (n.inFlight) continue;
      if (now >= n.expiresAt) this.notices = this.notices.filter((x) => x !== n);
      else if (now >= n.nextAt) this.runNotice(n);
    }
    let bannerChanged = false;
    if (this.failBanner && now >= this.failBanner.until) { this.failBanner = null; bannerChanged = true; }
    if (this.savedBanner && now >= this.savedBanner.until) { this.savedBanner = null; bannerChanged = true; }
    if (bannerChanged) this.emit({ type: 'banners' });
    this.schedule();
  }

  /** A device stop code on a delivery means the stop screen, not a retry. */
  static isDeviceStop(err: KioskApiError): boolean {
    return stopReasonForCode(err.code) !== null;
  }

  /** Drops queued deliveries, notices and banners when this browser switches to a different device. */
  reset(): void {
    this.generation += 1;
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = null;
    this.deliveries = [];
    this.notices = [];
    this.failBanner = null;
    this.savedBanner = null;
    this.emit({ type: 'banners' });
  }

  dispose(): void {
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = null;
    this.listeners.clear();
  }
}
