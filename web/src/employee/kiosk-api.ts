import { API_BASE_URL } from './config';

export interface KioskDeviceInfo {
  id: string;
  name: string;
  company_name: string;
  site_id: string;
  site_name: string;
  timezone: string;
  paired_at: string | null;
  expires_at: string | null;
}

// Kiosk spec 8.2. The fields below are frozen contracts from PRs B1 and B2;
// they're optional here so the tablet keeps working against a server that
// hasn't shipped them yet (then it falls back to worker number + PIN).
export type KioskIdentification =
  // pin_min and pin_max come only while AIRE PINs (4 to 8 digits) can sign in;
  // then the PIN length varies and the worker taps Continue.
  | { mode: 'pin_only'; pin_length: number; pin_min?: number; pin_max?: number }
  | {
    mode: 'worker_code_and_pin';
    pin_min: number;
    pin_max: number;
    code_max: number;
    code_digits_only: boolean;
  };

export type KioskBreakType = 'paid_rest' | 'unpaid_meal' | 'on_duty_meal';

export type KioskLock =
  | { state: 'open' }
  | { state: 'delay'; retry_after_seconds: number }
  | {
    state: 'paused';
    scope: 'device' | 'company';
    paused_until: string | null;
    retry_after_seconds: number | null;
    requires_manager: boolean;
    /** manager_lock: a manager's Lock all (AP-2); otherwise a wrong-PIN pause. */
    trigger?: string | null;
  };

export interface KioskBreakLengths {
  rest_break_minutes?: number;
}

/** One break the worker can start (W-B1): a built-in, or a company type named by company_break_type_id. */
export interface KioskBreakOption {
  id: string;
  company_break_type_id: string | null;
  built_in_key?: KioskBreakType | null;
  name: string;
  kind: KioskBreakType;
  paid: boolean;
  expected_minutes?: number | null;
}

/** A finished unpaid lunch from the last 36 hours the worker can still report working through (W-B1). */
export interface KioskReportableLunch {
  break_id: string;
  shift_id: string;
  label: string;
  started_at: string;
  ended_at: string;
  duration_seconds?: number | null;
}

/** Break settings every worker payload carries (W-B1). */
export interface KioskBreakPolicy {
  break_options?: KioskBreakOption[];
  /** The after-lunch "did you do any work?" question is asked; off by default. */
  meal_relief_question?: boolean;
}

export interface KioskLunchReportResponse {
  lunch_report: {
    id: string;
    shift_id: string;
    break_id: string | null;
    recorded_at: string;
    capture_channel: string;
    status: 'waiting_for_manager';
  };
}

export interface KioskDeviceFields extends KioskBreakLengths {
  identification?: KioskIdentification;
  break_types?: KioskBreakType[];
  lock?: KioskLock;
  /** Equal to device.expires_at. */
  renew_by?: string | null;
  /** The company lets workers clock in on a phone (4.16). */
  phone_clock_allowed?: boolean;
}

export interface KioskPairResponse extends KioskDeviceFields {
  device_token: string;
  device: KioskDeviceInfo;
  timezone?: string;
  server_now?: string;
  local_date?: string;
}

export interface KioskStatusResponse extends KioskDeviceFields {
  device: KioskDeviceInfo;
  timezone: string;
  server_now: string;
  local_date: string;
}

export interface KioskWorkCategoryOption {
  id: string;
  name: string;
  code: string | null;
}

export type KioskShiftOpenCheck =
  | { state: 'ok' }
  | {
    state: 'stale';
    reason: 'schedule' | 'elapsed';
    open_seconds: number;
    occurrence: { start_at: string; end_at: string } | null;
  };

export interface KioskShiftSummary {
  id: string;
  status: 'working' | 'on_break' | 'completed';
  timezone: string;
  clocked_in_at: string;
  clocked_out_at: string | null;
  clock_in_work_date: string;
  clock_out_work_date: string | null;
  workweek_started_on: string;
  crosses_midnight: boolean;
  worked_seconds: number | null;
  open_check?: KioskShiftOpenCheck;
  /** Unpaid meals already ended on this open shift (clock-out's rule); missing means 0. */
  ended_unpaid_break_seconds?: number;
}

export type KioskBreakOpenCheck =
  | { state: 'ok' }
  | { state: 'long'; open_seconds: number; threshold_seconds: number };

export interface KioskActiveBreak {
  id: string;
  break_type: KioskBreakType;
  /** The company's name for this break (W-B1), e.g. "Lunch" or a custom type's name. */
  break_type_label?: string | null;
  minimum_unpaid_meal_seconds?: number;
  started_at: string;
  open_check?: KioskBreakOpenCheck;
}

export type KioskActionKind = 'clock_in' | 'clock_out' | 'break_start' | 'break_end' | 'break_end_clock_out' | 'leaving';

/** 8.3 and 8.10: the worker's newest earlier action that didn't land cleanly. */
export interface KioskLastActionProblem {
  state: 'not_saved' | 'unknown' | 'saved_late';
  action_kind: KioskActionKind;
  at: string;
  can_report_leaving?: boolean;
}

export type KioskWorkerStatus = 'clocked_out' | 'working' | 'on_break';

export interface KioskWorkerHoursSummary {
  today_date: string;
  week_start_date: string;
  today_completed_seconds: number;
  week_completed_seconds: number;
}

export interface KioskWorker extends KioskBreakLengths, KioskBreakPolicy {
  /** Opaque worker id, when the server sends one. Two workers can share a display name; never match on it. */
  id?: string;
  display_name: string;
  status: KioskWorkerStatus;
  active_shift: KioskShiftSummary | null;
  active_break?: KioskActiveBreak | null;
  last_action_problem?: KioskLastActionProblem | null;
  assignment_version: number;
  allowed_work_categories: KioskWorkCategoryOption[];
  break_types?: KioskBreakType[];
  hours_summary?: KioskWorkerHoursSummary | null;
  /** "Send me my pay stub" is on for this company (#880). */
  pay_stub_requests?: boolean;
  /** Finished unpaid lunches the worker can say they worked through, offered at sign-in (W-B). */
  reportable_lunches?: KioskReportableLunch[];
  /** Switch work mid-shift (AP-2): only while working with two or more categories and clock rules on. */
  work_switch?: KioskWorkSwitch | null;
  /** "I stopped earlier" (AP-2b): the earliest times the server takes, while a shift is open. */
  stop_earlier?: KioskStopEarlierBounds | null;
}

/** The earliest stop (clock-in, last switch, last break end, open break start) and break end, exact ISO times. */
export interface KioskStopEarlierBounds {
  earliest_stop_at: string;
  earliest_break_end_at?: string;
}

/** "I stopped earlier" saved (AP-2b): a clock-out at the stated time, waiting for a supervisor. */
export interface KioskStoppedEarlierResponse {
  action: 'stopped_earlier';
  action_key: string;
  saved: true;
  status: 'completed';
  timezone: string;
  site: { id: string; name: string };
  shift: KioskShiftSummary;
  stopped_earlier: {
    clocked_out_at: string;
    reported_at: string;
    break_ended_at?: string;
    break?: KioskBreakSummary;
  };
  undo_available: false;
  review_exceptions?: KioskReviewException[];
}

/** What the tablet needs to offer "Switch work" (AP-2). */
export interface KioskWorkSwitch {
  current_work_category: { id: string; name: string } | null;
  /** When the current work started: clock-in or the last switch. */
  segment_started_at: string;
  /** The server refuses a switch less than this long after segment_started_at. */
  min_segment_seconds: number;
}

export interface KioskWorkSwitchRow {
  id: string;
  sequence_number: number;
  from_work_category_id: string | null;
  from_work_category_name: string;
  to_work_category_id: string;
  to_work_category_name: string;
  switched_at: string;
  capture_channel: 'kiosk';
}

export interface KioskSwitchWorkResponse {
  action: 'switch_work_category';
  action_key: string;
  saved: true;
  switch: KioskWorkSwitchRow;
  work_switch: KioskWorkSwitch | null;
}

export interface KioskUndoActionResponse {
  undone: boolean;
  undone_action: KioskActionKind;
  original_action_key: string;
  server_now: string;
  worker: KioskBreakLengths & KioskBreakPolicy & {
    status: KioskWorkerStatus;
    active_shift: KioskShiftSummary | null;
    active_break?: KioskActiveBreak | null;
    assignment_version: number;
    allowed_work_categories: KioskWorkCategoryOption[];
    break_types?: KioskBreakType[];
    hours_summary?: KioskWorkerHoursSummary | null;
    /** Switch work, as in the session payload (AP-2). */
    work_switch?: KioskWorkSwitch | null;
    stop_earlier?: KioskStopEarlierBounds | null;
  };
}

export interface KioskCommitGrant {
  token: string;
  expires_at: string;
}

/** The active cutoff notice (#879). Dates only; acknowledged holds across kiosks and the phone. */
export interface KioskCutoffNotice {
  notice_id: string;
  stage: '48h' | '24h' | '4h' | 'locked';
  cutoff_at: string;
  time_zone: string;
  period: { start_date: string; end_date: string };
  acknowledged: boolean;
}

/**
 * The worker's own finished shifts in this pay period that still need a manager's approval (W-D).
 * Sent at sign-in at any time, not only while a cutoff notice shows. Counts and dates only.
 */
export interface KioskWaitingForApproval {
  count: number;
  cutoff_at: string;
  cutoff_passed: boolean;
  time_zone: string;
  period: { start_date: string; end_date: string };
}

export interface KioskSessionResponse {
  session_token: string;
  expires_at: string;
  ttl_seconds: number;
  timezone: string;
  server_now: string;
  local_date: string;
  site: {
    id: string;
    name: string;
    timezone: string;
  };
  worker: KioskWorker;
  /** min(started_at + 15 min, device.expires_at) (8.3, PR B4a). */
  session_max_expires_at?: string;
  /** React memory only, like the session token (8.10, PR B4b). */
  commit_grant?: KioskCommitGrant;
  /** Only while the company's time cutoff is on and a notice is due (#879). */
  cutoff_notice?: KioskCutoffNotice;
  /** Only while the company's time cutoff is on and a pay period is open. */
  waiting_for_approval?: KioskWaitingForApproval;
}

export interface KioskNextSession {
  token: string;
  expires_at: string;
  session_max_expires_at: string;
  commit_grant: KioskCommitGrant;
}

export interface KioskReviewException {
  id: string;
  exception_type: string;
}

export interface KioskClockActionResponse {
  action: 'clock_in' | 'clock_out';
  action_key: string;
  saved: boolean;
  status: 'working' | 'on_break' | 'completed';
  timezone: string;
  site: { id: string; name: string };
  punch: {
    id: string;
    punch_type: 'clock_in' | 'clock_out';
    capture_channel: string;
    occurred_at: string;
    work_date: string;
    timezone: string;
  };
  shift: KioskShiftSummary;
  session_expires_at?: string;
  review_exceptions?: KioskReviewException[];
  /** False once an automatic approval recorded a review decision, which ends the worker's Undo window. */
  undo_available?: boolean;
  /** Only after a live-session "No, I forgot to clock out" (8.10). */
  next_session?: KioskNextSession;
}

export interface KioskBreakSummary {
  id: string;
  break_type: KioskBreakType;
  break_type_label?: string | null;
  company_break_type_id?: string | null;
  /** "company_policy" when the lunch counted as unpaid with no question asked (W-B1). */
  meal_relief_source?: string | null;
  minimum_unpaid_meal_seconds?: number;
  started_at: string;
  ended_at?: string | null;
  duration_seconds?: number | null;
  fully_relieved?: boolean | null;
  paid?: boolean;
  qualifying_unpaid_meal?: boolean;
}

export interface KioskBreakStartResponse {
  action: 'break_start';
  action_key: string;
  saved: boolean;
  status: 'on_break';
  timezone: string;
  site: { id: string; name: string };
  break: KioskBreakSummary;
  shift: KioskShiftSummary;
}

export interface KioskBreakEndResponse {
  action: 'break_end' | 'break_end_clock_out';
  action_key: string;
  saved: boolean;
  status: 'working' | 'completed';
  timezone: string;
  site: { id: string; name: string };
  break: KioskBreakSummary;
  shift: KioskShiftSummary;
  review_exceptions?: KioskReviewException[];
  /** Go home only: false once an automatic approval recorded a review decision, which ends the worker's Undo window. */
  undo_available?: boolean;
  next_session?: KioskNextSession;
}

export interface KioskExtendResponse {
  expires_at: string;
  server_now: string;
  ttl_seconds: number;
  session_max_expires_at: string;
}

export type KioskCancelReason = 'canceled' | 'slept' | 'closed_mid_count';

/** What a punch sends besides the session: a grant once the session is gone (8.10). */
export interface KioskDeliveryAuth {
  sessionToken?: string | null;
  commitGrant?: string | null;
  /** false once the worker has left the screen; omitted means true. */
  attended?: boolean;
}

export class KioskApiError extends Error {
  status: number;
  code: string;
  retryAfterSeconds?: number;
  /** The parsed body minus `code` and `error` (spec 9). Never shown on screen. */
  details: Record<string, unknown>;

  constructor(
    message: string,
    status: number,
    code: string,
    retryAfterSeconds?: number,
    details: Record<string, unknown> = {},
  ) {
    super(message);
    this.name = 'KioskApiError';
    this.status = status;
    this.code = code;
    this.retryAfterSeconds = retryAfterSeconds;
    this.details = details;
  }
}

/** No answer from the server: offline, a dropped connection or the request timeout. */
export class KioskNetworkError extends Error {
  timedOut: boolean;

  constructor(message: string, timedOut: boolean) {
    super(message);
    this.name = 'KioskNetworkError';
    this.timedOut = timedOut;
  }
}

export const KIOSK_DEVICE_TOKEN_STORAGE_KEY = 'cornerstone_kiosk_device_token';

/** Actions and extend give up after 10 s (7.1). */
export const KIOSK_REQUEST_TIMEOUT_MS = 10_000;
/**
 * PIN sign-in waits longer: on a slow network the tablet keeps the PIN and says
 * "Still checking" instead of clearing the keypad at 10 s. The session's own
 * lifetime still counts from when the request left (deadlineFromServer).
 */
export const KIOSK_SIGN_IN_TIMEOUT_MS = 30_000;

export function isDeviceRevokedOrExpiredCode(code: string): boolean {
  return code === 'kiosk_device_unauthorized' || code === 'kiosk_device_expired' || code === 'module_switched_off';
}

export function isSessionInvalidCode(code: string): boolean {
  return code === 'kiosk_session_unauthorized' || code === 'kiosk_session_expired';
}

function retryAfterFrom(payload: Record<string, unknown>, response: Response): number | undefined {
  if (typeof payload.retry_after_seconds === 'number' && Number.isFinite(payload.retry_after_seconds)) {
    return payload.retry_after_seconds;
  }
  const header = response.headers?.get?.('Retry-After');
  if (header && /^\d+$/.test(header.trim())) return Number(header.trim());
  return undefined;
}

async function kioskRequest<T>(
  path: string,
  options: {
    method: 'GET' | 'POST';
    deviceToken?: string;
    sessionToken?: string | null;
    commitGrant?: string | null;
    attended?: boolean;
    idempotencyKey?: string;
    body?: Record<string, unknown>;
    baseUrl?: string;
    timeoutMs?: number;
    keepalive?: boolean;
  },
): Promise<T> {
  const base = (options.baseUrl ?? API_BASE_URL).replace(/\/+$/, '');
  const headers: Record<string, string> = {
    Accept: 'application/json',
  };
  if (options.body) {
    headers['Content-Type'] = 'application/json';
  }
  if (options.deviceToken) {
    headers['X-Kiosk-Device-Token'] = options.deviceToken;
  }
  if (options.sessionToken) {
    headers['X-Kiosk-Session-Token'] = options.sessionToken;
  }
  if (options.commitGrant) {
    headers['X-Kiosk-Commit-Grant'] = options.commitGrant;
  }
  if (options.attended === false) {
    headers['X-Kiosk-Attended'] = 'false';
  }
  if (options.idempotencyKey) {
    headers['Idempotency-Key'] = options.idempotencyKey;
  }

  const controller = typeof AbortController === 'function' ? new AbortController() : null;
  let timedOut = false;
  const timer = controller
    ? globalThis.setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, options.timeoutMs ?? KIOSK_REQUEST_TIMEOUT_MS)
    : null;

  try {
    let response: Response;
    try {
      response = await fetch(`${base}/kiosk${path}`, {
        method: options.method,
        headers,
        body: options.body ? JSON.stringify(options.body) : undefined,
        credentials: 'omit',
        cache: 'no-store',
        ...(options.keepalive ? { keepalive: true } : {}),
        ...(controller ? { signal: controller.signal } : {}),
      });
    } catch (err) {
      throw new KioskNetworkError(err instanceof Error ? err.message : 'Network request failed', timedOut);
    }

    let rawPayload: unknown;
    try {
      rawPayload = await response.json();
    } catch (err) {
      if (response.ok) {
        throw new KioskNetworkError(err instanceof Error ? err.message : 'Invalid response from server', timedOut);
      }
      rawPayload = {};
    }
    const payload = rawPayload !== null && typeof rawPayload === 'object' && !Array.isArray(rawPayload)
      ? rawPayload as Record<string, unknown>
      : {};
    if (!response.ok) {
      const code = typeof payload.code === 'string' ? payload.code : 'kiosk_error';
      const message = typeof payload.error === 'string' ? payload.error : 'Kiosk request failed.';
      const details = Object.fromEntries(Object.entries(payload).filter(([key]) => key !== 'code' && key !== 'error'));
      throw new KioskApiError(message, response.status, code, retryAfterFrom(payload, response), details);
    }

    return rawPayload as T;
  } finally {
    if (timer !== null) globalThis.clearTimeout(timer);
  }
}

/** "Send me my pay stub" (#880): only that the office got it, never a date or amount. */
export interface KioskStatementRequestResponse {
  status: 'requested' | 'already_requested';
  message: string;
}

export type KioskActionKeyPrefix =
  | 'kiosk-in'
  | 'kiosk-out'
  | 'kiosk-break-start'
  | 'kiosk-break-end'
  | 'kiosk-break-end-out'
  | 'kiosk-leaving'
  | 'kiosk-switch'
  | 'kiosk-stopped-earlier'
  | 'kiosk-worked-lunch';

export function generateKioskActionKey(prefix: KioskActionKeyPrefix): string {
  const random = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
  return `${prefix}-${random}`;
}

export const kioskApi = {
  pair: (pairingCode: string, baseUrl?: string) =>
    kioskRequest<KioskPairResponse>('/pair', {
      method: 'POST',
      body: { pairing_code: pairingCode },
      baseUrl,
    }),

  status: (deviceToken: string, baseUrl?: string) =>
    kioskRequest<KioskStatusResponse>('/status', {
      method: 'GET',
      deviceToken,
      baseUrl,
    }),

  /** `{pin}` in PIN-only mode (workerCode null); `{worker_code, pin}` otherwise (8.3). */
  startSession: (deviceToken: string, workerCode: string | null, pin: string, baseUrl?: string) =>
    kioskRequest<KioskSessionResponse>('/sessions', {
      method: 'POST',
      deviceToken,
      body: workerCode === null ? { pin } : { worker_code: workerCode, pin },
      baseUrl,
      timeoutMs: KIOSK_SIGN_IN_TIMEOUT_MS,
    }),

  /** Switch work mid-shift (AP-2). The same key replays the saved switch rather than adding another. */
  switchWorkCategory: (
    deviceToken: string,
    sessionToken: string,
    input: { actionKey: string; shiftId: string; workCategoryId: string },
    baseUrl?: string,
  ) =>
    kioskRequest<KioskSwitchWorkResponse>(`/shifts/${encodeURIComponent(input.shiftId)}/category_switches`, {
      method: 'POST',
      deviceToken,
      sessionToken,
      idempotencyKey: input.actionKey,
      body: { action_key: input.actionKey, work_category_id: input.workCategoryId },
      baseUrl,
    }),

  /**
   * "I stopped earlier" (AP-2b): closes the open shift, and an open break, at the stated times.
   * Never auto-approved and never undone. The same key replays the saved answer.
   */
  stoppedEarlier: (
    deviceToken: string,
    sessionToken: string,
    input: {
      actionKey: string;
      shiftId: string;
      clockedOutAt: string;
      breakId?: string | null;
      breakEndedAt?: string | null;
      fullyRelieved?: boolean;
    },
    baseUrl?: string,
  ) =>
    kioskRequest<KioskStoppedEarlierResponse>(`/shifts/${encodeURIComponent(input.shiftId)}/stopped_earlier`, {
      method: 'POST',
      deviceToken,
      sessionToken,
      idempotencyKey: input.actionKey,
      body: {
        action_key: input.actionKey,
        clocked_out_at: input.clockedOutAt,
        ...(input.breakId ? { break_id: input.breakId } : {}),
        ...(input.breakEndedAt ? { break_ended_at: input.breakEndedAt } : {}),
        ...(input.fullyRelieved === undefined ? {} : { fully_relieved: input.fullyRelieved }),
      },
      baseUrl,
    }),

  requestStatement: (deviceToken: string, sessionToken: string, baseUrl?: string) =>
    kioskRequest<KioskStatementRequestResponse>('/statement_requests', {
      method: 'POST',
      deviceToken,
      sessionToken,
      baseUrl,
    }),

  /**
   * Fire and forget, so `keepalive`: a reload or page change right after a worker
   * finishes must not cancel it and leave the session open until it expires.
   */
  endSession: (deviceToken: string, sessionToken: string, baseUrl?: string) =>
    kioskRequest<{ ended: boolean }>('/sessions/end', {
      method: 'POST',
      deviceToken,
      sessionToken,
      baseUrl,
      keepalive: true,
    }),

  /** 8.5, PR B4a. */
  extendSession: (deviceToken: string, sessionToken: string, baseUrl?: string) =>
    kioskRequest<KioskExtendResponse>('/sessions/extend', {
      method: 'POST',
      deviceToken,
      sessionToken,
      baseUrl,
    }),

  clockIn: (
    deviceToken: string,
    sessionToken: string | null,
    params: {
      actionKey: string;
      workCategoryId?: string | null;
      assignmentVersion?: number;
      queuedMs?: number;
    } & Omit<KioskDeliveryAuth, 'sessionToken'>,
    baseUrl?: string,
  ) =>
    kioskRequest<KioskClockActionResponse>('/clock/in', {
      method: 'POST',
      deviceToken,
      sessionToken,
      commitGrant: params.commitGrant,
      attended: params.attended,
      idempotencyKey: params.actionKey,
      body: {
        action_key: params.actionKey,
        ...(params.workCategoryId
          ? { work_category_id: params.workCategoryId, assignment_version: params.assignmentVersion }
          : {}),
        ...(params.queuedMs !== undefined ? { queued_ms: params.queuedMs } : {}),
      },
      baseUrl,
    }),

  clockOut: (
    deviceToken: string,
    sessionToken: string | null,
    params: {
      actionKey: string;
      shiftId?: string | null;
      shiftCheck?: 'still_working' | 'forgot_clock_out';
      queuedMs?: number;
    } & Omit<KioskDeliveryAuth, 'sessionToken'>,
    baseUrl?: string,
  ) =>
    kioskRequest<KioskClockActionResponse>('/clock/out', {
      method: 'POST',
      deviceToken,
      sessionToken,
      commitGrant: params.commitGrant,
      attended: params.attended,
      idempotencyKey: params.actionKey,
      body: {
        action_key: params.actionKey,
        ...(params.shiftId ? { shift_id: params.shiftId } : {}),
        ...(params.shiftCheck ? { shift_check: params.shiftCheck } : {}),
        ...(params.queuedMs !== undefined ? { queued_ms: params.queuedMs } : {}),
      },
      baseUrl,
    }),

  /** 8.6, PR B3. */
  startBreak: (
    deviceToken: string,
    sessionToken: string | null,
    params: {
      actionKey: string;
      breakType: KioskBreakType;
      /** A company-defined break (W-B1); the kind stays as the fallback for a built-in. */
      companyBreakTypeId?: string | null;
      shiftId?: string | null;
      shiftCheck?: 'still_working';
      queuedMs?: number;
    } & Omit<KioskDeliveryAuth, 'sessionToken'>,
    baseUrl?: string,
  ) =>
    kioskRequest<KioskBreakStartResponse>('/breaks/start', {
      method: 'POST',
      deviceToken,
      sessionToken,
      commitGrant: params.commitGrant,
      attended: params.attended,
      idempotencyKey: params.actionKey,
      body: {
        action_key: params.actionKey,
        break_type: params.breakType,
        ...(params.companyBreakTypeId ? { company_break_type_id: params.companyBreakTypeId } : {}),
        ...(params.shiftId ? { shift_id: params.shiftId } : {}),
        ...(params.shiftCheck ? { shift_check: params.shiftCheck } : {}),
        ...(params.queuedMs !== undefined ? { queued_ms: params.queuedMs } : {}),
      },
      baseUrl,
    }),

  /**
   * "Worked during lunch? Tell your manager" (W-B1): an append-only report on one of the session
   * worker's recent unpaid lunches. The same key replays the first report.
   */
  reportWorkedLunch: (
    deviceToken: string,
    sessionToken: string,
    params: { actionKey: string; breakId: string },
    baseUrl?: string,
  ) =>
    kioskRequest<KioskLunchReportResponse>('/breaks/worked_lunch_reports', {
      method: 'POST',
      deviceToken,
      sessionToken,
      idempotencyKey: params.actionKey,
      body: { action_key: params.actionKey, break_id: params.breakId },
      baseUrl,
    }),

  /** 8.6, PR B3: `clockOut` ends the break and clocks out in one save (Go home). */
  endBreak: (
    deviceToken: string,
    sessionToken: string | null,
    params: {
      actionKey: string;
      shiftId?: string | null;
      breakId?: string | null;
      fullyRelieved?: boolean;
      clockOut?: boolean;
      breakCheck?: 'still_on_break' | 'forgot_break_end';
      shiftCheck?: 'still_working' | 'forgot_clock_out';
      queuedMs?: number;
    } & Omit<KioskDeliveryAuth, 'sessionToken'>,
    baseUrl?: string,
  ) =>
    kioskRequest<KioskBreakEndResponse>('/breaks/end', {
      method: 'POST',
      deviceToken,
      sessionToken,
      commitGrant: params.commitGrant,
      attended: params.attended,
      idempotencyKey: params.actionKey,
      body: {
        action_key: params.actionKey,
        ...(params.shiftId ? { shift_id: params.shiftId } : {}),
        ...(params.breakId ? { break_id: params.breakId } : {}),
        ...(params.fullyRelieved !== undefined ? { fully_relieved: params.fullyRelieved } : {}),
        ...(params.clockOut ? { clock_out: true } : {}),
        ...(params.breakCheck ? { break_check: params.breakCheck } : {}),
        ...(params.shiftCheck ? { shift_check: params.shiftCheck } : {}),
        ...(params.queuedMs !== undefined ? { queued_ms: params.queuedMs } : {}),
      },
      baseUrl,
    }),

  /** 8.10, PR B4b: the countdown started. Writes no timecard row. */
  sendIntent: (
    deviceToken: string,
    sessionToken: string,
    params: { actionKey: string; kind: KioskActionKind; elapsedMs: number },
    baseUrl?: string,
  ) =>
    kioskRequest<Record<string, never>>('/actions/intent', {
      method: 'POST',
      deviceToken,
      sessionToken,
      body: { action_key: params.actionKey, kind: params.kind, elapsed_ms: Math.max(0, Math.round(params.elapsedMs)) },
      baseUrl,
    }),

  /** 8.10: the countdown was canceled, slept through or closed. */
  cancelIntent: (
    deviceToken: string,
    auth: KioskDeliveryAuth,
    params: { actionKey: string; reason: KioskCancelReason },
    baseUrl?: string,
  ) =>
    kioskRequest<Record<string, never>>(`/actions/${encodeURIComponent(params.actionKey)}/cancel`, {
      method: 'POST',
      deviceToken,
      sessionToken: auth.sessionToken,
      commitGrant: auth.commitGrant,
      body: { reason: params.reason },
      baseUrl,
    }),

  /** 8.10: the tablet gave up. `{state: "grant_live"}` means send it again after the grant expires. */
  reportFailed: (
    deviceToken: string,
    auth: KioskDeliveryAuth,
    params: { actionKey: string; kind: KioskActionKind; queuedMs: number },
    baseUrl?: string,
  ) =>
    kioskRequest<{ state?: 'grant_live' }>(`/actions/${encodeURIComponent(params.actionKey)}/failed`, {
      method: 'POST',
      deviceToken,
      sessionToken: auth.sessionToken,
      commitGrant: auth.commitGrant,
      body: { kind: params.kind, queued_ms: Math.max(0, Math.round(params.queuedMs)) },
      baseUrl,
    }),

  /** #879: the worker saw the cutoff notice. Separate from every punch; a failure blocks nothing. */
  acknowledgeCutoffNotice: (
    deviceToken: string,
    sessionToken: string,
    notice: Pick<KioskCutoffNotice, 'notice_id' | 'stage'>,
    baseUrl?: string,
  ) =>
    kioskRequest<{ cutoff_notice: KioskCutoffNotice }>('/cutoff_notice/acknowledge', {
      method: 'POST',
      deviceToken,
      sessionToken,
      body: { notice_id: notice.notice_id, stage: notice.stage },
      baseUrl,
    }),

  /** 8.10, PR B4b: "I'm going home now" after a lost clock-in. No body. */
  reportLeaving: (
    deviceToken: string,
    sessionToken: string,
    params: { actionKey: string },
    baseUrl?: string,
  ) =>
    kioskRequest<{ reported_at: string }>('/sessions/leaving_report', {
      method: 'POST',
      deviceToken,
      sessionToken,
      idempotencyKey: params.actionKey,
      baseUrl,
    }),

  /** Immediate audited worker undo for a just-saved kiosk punch. */
  undoAction: (
    deviceToken: string,
    sessionToken: string,
    params: { actionKey: string },
    baseUrl?: string,
  ) =>
    kioskRequest<KioskUndoActionResponse>(`/actions/${encodeURIComponent(params.actionKey)}/undo`, {
      method: 'POST',
      deviceToken,
      sessionToken,
      baseUrl,
    }),
};
