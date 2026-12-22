// API error code → what the worker reads and where the screen goes next
// (kiosk spec 9, "Error mapping"). The server's own message is never shown:
// every result here is a string key, and an unknown code gets generic copy.

import { KioskApiError, type KioskIdentification } from '../kiosk-api';
import type { ActionKind, SetupError, SignInFailure, StopReason, WorkerView } from './state';
import type { StringKey } from './strings.en';

export type ErrorNext =
  | 'idle'
  | 'idleWait'
  | 'idleNewMode'
  | 'idleExit'
  | 'idleNoAccess'
  | 'stopPaused'
  | 'stopTokenRemoved'
  | 'stopTokenKept'
  | 'stillHereLimit'
  | 'workerNewTiles'
  | 'workerStatusCorrected'
  | 'worker'
  | 'workerPendingCleared'
  | 'workerRefresh'
  | 'mealQuestion'
  | 'checkView'
  | 'deliveryStops'
  | 'reportLater'
  | 'dropNotice'
  | 'retry'
  | 'sameScreen';

export interface ErrorMapping {
  /** The panel title, or null when nothing is shown (a background delivery). */
  titleKey: StringKey | null;
  bodyKey: StringKey | null;
  /** An extra line, such as the wait warning on the 3rd wrong PIN. */
  extraKey?: StringKey;
  next: ErrorNext;
  stop?: StopReason;
  /** Only revoked, expired and switched off remove the device token (4.16). */
  removeToken?: boolean;
  /** A client bug worth logging (never shown). */
  logged?: boolean;
}

export interface ErrorContext {
  /** The action the error answered, for notSaved.{kind} and unconf.{kind}. */
  kind?: ActionKind;
  mode?: KioskIdentification['mode'];
  /** Wrong PINs in a row including this one (PIN only). */
  wrongInRow?: number;
  /** The worker view the session expired on, for its exit message (4.14). */
  view?: WorkerView;
  requiresManager?: boolean;
  /** True when the error answered a background delivery sent with a commit grant. */
  delivery?: boolean;
}

const STOP_CODES: Record<string, StopReason> = {
  kiosk_device_unauthorized: 'revoked',
  kiosk_device_expired: 'expired',
  module_switched_off: 'switchedOff',
  site_archived: 'siteClosed',
};

const STATUS_CODES = new Set([
  'already_clocked_in', 'not_clocked_in', 'shift_on_break', 'already_on_break', 'not_on_break', 'shift_mismatch', 'break_mismatch',
]);
const TIME_CODES = new Set(['overlapping_shift', 'overlapping_break', 'invalid_clock_out_time', 'invalid_break_time']);
/** Scheduled clocking refusals (p3.02): nothing was saved, and the body says why. */
const SCHEDULE_CODE_BODIES = {
  clock_in_too_early: 'notice.tooEarly.b',
  scheduled_shift_ended: 'notice.shiftEnded.b',
  schedule_required: 'notice.scheduleRequired.b',
} as const;
const ASSIGNMENT_CODES = new Set(['assignment_changed', 'work_category_archived', 'work_category_not_assigned']);
const DELIVERY_STOP_CODES = new Set(['commit_grant_used', 'commit_grant_expired', 'invalid_queued_ms']);

/** Every code the spec's table names. strings and errors tests walk this list. */
export const KNOWN_ERROR_CODES = [
  'invalid_credentials', 'invalid_credentials_format', 'pin_retry_delay', 'kiosk_paused', 'pin_attempts_limited',
  'identification_mode_changed', 'kiosk_session_expired', 'kiosk_session_unauthorized', 'session_extension_limit',
  ...ASSIGNMENT_CODES, ...STATUS_CODES, ...TIME_CODES, ...Object.keys(SCHEDULE_CODE_BODIES), 'clock_action_key_reused', 'meal_relief_required',
  'long_break_check_required', 'shift_check_required', ...DELIVERY_STOP_CODES, 'intent_not_found',
  'leaving_report_not_allowed', 'break_type_not_allowed', 'invalid_break_relief', 'worker_ineligible',
  'site_access_denied', 'shared_pin_needs_manager', 'kiosk_device_unauthorized', 'kiosk_device_expired', 'module_switched_off', 'site_archived',
  // The dated period ownership fence (p3.16, #889): native clock writes for this date are closed. Nothing was saved.
  'period_ownership_fence_blocked',
] as const;

function exitKeyFor(view: WorkerView | undefined): StringKey {
  return view === 'mealQuestion' ? 'exit.breakNotEnded.t' : 'exit.privacy.t';
}

/** The table in spec 9. `code` is the server's machine code; its message is ignored. */
export function mapErrorCode(code: string, ctx: ErrorContext = {}): ErrorMapping {
  const kind = ctx.kind ?? 'clock_in';
  const notSaved = `notSaved.${kind}` as const;

  const stop = STOP_CODES[code];
  if (stop) {
    return {
      titleKey: 'stop.workerTitle',
      bodyKey: `stop.${stop}.reason`,
      next: stop === 'siteClosed' ? 'stopTokenKept' : 'stopTokenRemoved',
      stop,
      removeToken: stop !== 'siteClosed',
    };
  }

  switch (code) {
    case 'invalid_credentials':
    case 'invalid_credentials_format':
      if (ctx.mode === 'pin_only') {
        return {
          titleKey: 'error.wrongPin.t',
          bodyKey: 'error.wrongPin.b',
          next: 'idle',
          ...(ctx.wrongInRow === 3 ? { extraKey: 'error.nextWaits' as const } : {}),
        };
      }
      return { titleKey: 'error.wrongCodePin.t', bodyKey: 'error.wrongCodePin.b', next: 'idle' };
    case 'pin_retry_delay':
      return { titleKey: 'lock.waitTitle', bodyKey: 'lock.waitBody', next: 'idleWait' };
    case 'kiosk_paused':
      return {
        titleKey: 'stop.pausedTitle',
        bodyKey: ctx.requiresManager ? 'stop.pausedHold.reason' : 'stop.paused.reason',
        next: 'stopPaused',
        stop: 'paused',
      };
    case 'pin_attempts_limited':
      return { titleKey: 'lock.codeTitle', bodyKey: 'lock.codeBody', next: 'idle' };
    case 'identification_mode_changed':
      return { titleKey: 'error.modeChanged.t', bodyKey: 'error.modeChanged.b', next: 'idleNewMode' };
    case 'kiosk_session_expired':
    case 'kiosk_session_unauthorized':
      if (ctx.delivery) return { titleKey: null, bodyKey: null, next: 'deliveryStops' };
      return { titleKey: exitKeyFor(ctx.view), bodyKey: null, next: 'idleExit' };
    case 'session_extension_limit':
      return { titleKey: 'stillHere.limitTitle', bodyKey: 'stillHere.limit', next: 'stillHereLimit' };
    case 'clock_action_key_reused':
      return { titleKey: notSaved, bodyKey: 'notice.generic.b', next: 'workerPendingCleared', logged: true };
    case 'meal_relief_required':
      return { titleKey: 'meal.over30', bodyKey: null, next: 'mealQuestion' };
    case 'long_break_check_required':
    case 'shift_check_required':
      // No longer returned (revision 4); an older server's code opens the matching check.
      return { titleKey: null, bodyKey: null, next: 'checkView' };
    case 'intent_not_found':
      return { titleKey: null, bodyKey: null, next: 'dropNotice' };
    case 'leaving_report_not_allowed':
      return { titleKey: 'notice.generic.b', bodyKey: null, next: 'workerRefresh' };
    case 'break_type_not_allowed':
    case 'invalid_break_relief':
      return { titleKey: notSaved, bodyKey: 'notice.generic.b', next: 'workerRefresh' };
    // shared_pin_needs_manager: the PIN is also an AIRE worker's that hasn't moved yet, so neither
    // worker gets in until staff give the AIRE worker a Payroll PIN.
    case 'worker_ineligible':
    case 'site_access_denied':
    case 'shared_pin_needs_manager':
      return { titleKey: 'error.noAccess.t', bodyKey: 'error.noAccess.b', next: 'idleNoAccess' };
    default:
      break;
  }

  if (code in SCHEDULE_CODE_BODIES) {
    return { titleKey: notSaved, bodyKey: SCHEDULE_CODE_BODIES[code as keyof typeof SCHEDULE_CODE_BODIES], next: 'worker' };
  }
  if (ASSIGNMENT_CODES.has(code)) return { titleKey: 'notSaved.clock_in', bodyKey: 'notice.workListChanged.b', next: 'workerNewTiles' };
  if (STATUS_CODES.has(code)) return { titleKey: notSaved, bodyKey: 'notice.statusChanged.b', next: 'workerStatusCorrected' };
  if (TIME_CODES.has(code)) return { titleKey: notSaved, bodyKey: 'notice.generic.b', next: 'worker' };
  if (DELIVERY_STOP_CODES.has(code)) return { titleKey: null, bodyKey: null, next: 'deliveryStops' };

  // Any other 4xx: final, nothing saved, generic copy.
  return { titleKey: notSaved, bodyKey: 'notice.generic.b', next: 'sameScreen' };
}

/** A network error, a timeout, a 5xx, or a 429 from Rack::Attack: the retry path. */
export function mapRetryable(ctx: ErrorContext & { at: 'signIn' | 'action' | 'status' }): ErrorMapping {
  if (ctx.at === 'signIn') return { titleKey: 'error.signInOffline.t', bodyKey: 'error.signInOffline.b', next: 'retry' };
  if (ctx.at === 'status') return { titleKey: 'stop.workerTitle', bodyKey: 'stop.offline.reason', next: 'retry', stop: 'offline' };
  return { titleKey: `unconf.${ctx.kind ?? 'clock_in'}`, bodyKey: null, next: 'retry' };
}

const FINAL_429_CODES = new Set(['pin_retry_delay', 'kiosk_paused', 'pin_attempts_limited']);

export type ClassifiedError =
  | { type: 'api'; code: string; status: number; details: Record<string, unknown>; retryAfterSeconds?: number }
  | { type: 'retryable' };

/** Splits final refusals (4xx) from the retry path (network, timeout, 5xx, throttled). */
export function classifyKioskError(err: unknown): ClassifiedError {
  if (!(err instanceof KioskApiError)) return { type: 'retryable' };
  if (err.status >= 500) return { type: 'retryable' };
  if (err.status === 429 && !FINAL_429_CODES.has(err.code)) return { type: 'retryable' };
  return { type: 'api', code: err.code, status: err.status, details: err.details ?? {}, retryAfterSeconds: err.retryAfterSeconds };
}

export function stopReasonForCode(code: string): StopReason | null {
  return STOP_CODES[code] ?? null;
}

function stringOrNull(value: unknown): string | null {
  return typeof value === 'string' && value.length > 0 ? value : null;
}

function identificationFrom(value: unknown): KioskIdentification | null {
  if (!value || typeof value !== 'object') return null;
  const mode = (value as { mode?: unknown }).mode;
  if (mode === 'pin_only' || mode === 'worker_code_and_pin') return value as KioskIdentification;
  return null;
}

/** What a failed sign-in does to the idle screen (4.3, 4.4, 4.15, 6.1). */
export function signInFailureFrom(err: unknown): SignInFailure {
  const classified = classifyKioskError(err);
  if (classified.type === 'retryable') return { kind: 'offline' };
  const { code, details, retryAfterSeconds } = classified;
  const stop = stopReasonForCode(code);
  if (stop) return { kind: 'stop', reason: stop };
  switch (code) {
    case 'invalid_credentials':
    case 'invalid_credentials_format':
      return { kind: 'wrong' };
    case 'pin_retry_delay':
      return { kind: 'wait', seconds: retryAfterSeconds ?? 5 };
    case 'kiosk_paused':
      return {
        kind: 'paused',
        until: stringOrNull(details.paused_until),
        requiresManager: details.requires_manager === true,
        managerLock: details.trigger === 'manager_lock',
      };
    case 'pin_attempts_limited':
      return { kind: 'codeLocked', until: stringOrNull(details.locked_until), retryAfterSeconds: retryAfterSeconds ?? null };
    case 'identification_mode_changed':
      return { kind: 'modeChanged', identification: identificationFrom(details.identification) };
    case 'worker_ineligible':
    case 'site_access_denied':
    case 'shared_pin_needs_manager':
      return { kind: 'noAccess' };
    default:
      // Any other refusal says nothing about the PIN: ask for a fresh sign-in.
      return { kind: 'again' };
  }
}

/** Which red banner a failed pairing shows (4.17). Only the two code errors are named in the spec;
 *  a closed site or a dropped connection gets its own words, never "That code didn't work". */
export function setupErrorFrom(err: unknown): SetupError {
  const classified = classifyKioskError(err);
  if (classified.type === 'retryable') return 'offline';
  if (classified.code === 'pairing_code_expired') return 'codeExpired';
  if (classified.code === 'site_archived') return 'siteClosed';
  if (classified.code === 'module_switched_off') return 'switchedOff';
  return 'codeInvalid';
}
