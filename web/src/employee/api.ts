// Client for /api/v1/employee/*. Every call carries the Clerk session token
// (except sign-up's activation, made before any session); every call except
// links, claim, reactivate, workspaces and time entry also carries
// X-Employee-Link-Id. Time entry carries X-Time-Only-Grant-Id instead.
// The API answers every employee failure with a bare 404 so it never reveals
// whether a person or record exists. Recheck the link before using a scoped
// 404 to close the session. The client still never distinguishes inaccessible
// from missing records. Recognized 403s handle two-step sign-in and step-up.
// Response shapes live in contracts.ts.
import { parseEntryChangeRequest, parseEntryChanges, type EntryChangeRequest, type EntryChangesState } from './entry-changes-contracts';
import {
  parseW9Form, parseW9Preview, parseW9Receipt, w9ProblemFrom, type W9FormInfo, type W9Preview, type W9Receipt,
} from './w9-contracts';
import { W4ApiProblem, type W4Confirmation, type W4Draft, type W4DraftState, type W4Entries, type W4History,
  type W4PaperCopy, type W4Receipt, type W4Step } from './w4-contracts';
import { SUPPORT_HEADER } from '@/support/grant';
import { practiceOver } from '@/support/practice';
import {
  parseTimeOnlyEntryResult, parseTimeOnlyState, parseWorkspaces,
  type TimeOnlyEntry, type TimeOnlyState, type WorkspaceDestinations,
} from './time-only-contracts';
import { keepPhoneDeviceToken } from './phoneSignInDevice';
import { parseWorkLinesState, parseWorkLog, type SavedWorkLog, type WorkLinesState } from './work-lines-contracts';
import { parseWorkSummary, type WorkSummaryState } from './work-summary-contracts';
import { parseClockCategorySwitchResult, type ClockCategorySwitchResult } from './clock-rules-contracts';
import type { WorkLineInput } from '@/lib/work-lines';
import {
  parseWorkerScheduleState,
  type WorkerScheduleState,
} from './schedule-contracts';
import { parseWorkerLeaveRequest, parseWorkerLeaveState, type LeaveRequestInput, type WorkerLeaveRequest, type WorkerLeaveState } from './leave-contracts';
import {
  accessDay, addressBody, identityBody, isoDate, locationBody, parseActivation, parseClockActionResult, parseClockState, parseContext, parseDeliveryConsents, parseHelpContacts, parseJob, parseLunchReport,
  parseProfile, parseStatementDetail, parseStatementPage, parseTaxForms, parseW2GuAccessProof, verificationIdFrom,
  type ActivationOutcome, type Address, type ClockBreakType, type ClockExceptionType, type ClockLunchReport, type ClockLocationReading, type ClockRecoveryKind,
  type ClockRecoverySource, type DeliveryConsentKind, type DeliveryConsentsState, type EmployeeContextInfo,
  type EmployeeJob, type EmployeeProfile, type HelpContact, type IdentityCheck, type PhoneClockActionResult, type PhoneClockState,
  type StatementDetail, type StatementPage, type TaxForm, type W2GuAccessProofChallenge,
} from './contracts';

/**
 * - invalid: a 422 or 400. For sign-up it is the one generic "couldn't match" answer (claim's is a 404).
 * - conflict: 409, for example another change is already being reviewed.
 * - mfa_enrollment_required: 403, this login must set up two-step sign-in first (staff and client logins).
 * - mfa_required: 403, this session didn't finish two-step sign-in.
 * - employee_app_unavailable: 403, employee access is temporarily unavailable (retryable; never clears session or link).
 */
export const EMPLOYEE_APP_UNAVAILABLE_MESSAGE =
  'Employee access is temporarily unavailable. Please try again in a moment.';

export type EmployeeApiErrorKind =
  | 'not_found' | 'resource_not_found' | 'unauthorized' | 'rate_limited' | 'offline' | 'network' | 'server' | 'invalid' | 'conflict'
  | 'mfa_enrollment_required' | 'mfa_required' | 'employee_app_unavailable'
  | 'statement_email_unconfirmed'
  | 'practice_sign_in_change' | 'email_code_daily_limit' | 'emergency_contact_limit' | 'personal_email_required' | 'address_on_file_changed'
  | 'access_proof_invalid' | 'disclosure_outdated' | 'no_active_consent' | 'consent_active' | 'terms_updated' | 'terms_acceptance_required'
  | 'email_mismatch' | 'code_retired' | 'phone_sign_in_off' | 'phone_code_only' | 'phone_number_unsupported'
  | 'password_required' | 'password_rejected' | 'phone_sign_in_failed'
  | 'already_clocked_in' | 'not_clocked_in' | 'shift_on_break' | 'shift_mismatch' | 'overlapping_shift'
  | 'already_on_break' | 'not_on_break' | 'break_mismatch' | 'overlapping_break'
  | 'active_break_end_required' | 'no_active_break' | 'inconsistent_active_break' | 'invalid_break_time'
  | 'invalid_breaks' | 'invalid_break_type'
  | 'invalid_break_relief' | 'invalid_recovery_parameters'
  | 'shift_not_found' | 'shift_already_completed' | 'exception_already_recorded'
  | 'meal_waiver_ineligible_duration' | 'split_shift_required' | 'split_shift_not_completed' | 'ambiguous_split_shift_pair'
  | 'work_date_required' | 'work_date_not_covered_by_shift' | 'invalid_work_date'
  | 'mutual_consent_required' | 'extraordinary_emergency_required' | 'future_recovery_time' | 'invalid_recovery_interval'
  | 'clock_action_key_reused' | 'invalid_action_key'
  | 'assignment_changed' | 'site_not_assigned' | 'site_archived'
  | 'work_category_not_assigned' | 'work_category_archived' | 'no_active_assignment' | 'no_assignment_at_time'
  | 'incomplete_work_choice' | 'invalid_site' | 'invalid_work_category' | 'invalid_assignment_version'
  | 'clock_in_too_early' | 'scheduled_shift_ended'
  | 'leave_overlap' | 'leave_request_changed' | 'leave_request_not_cancellable' | 'undo_cancel_unavailable'
  | 'other_description_required' | 'leave_too_long' | 'employee_terminated'
  | 'work_choice_retired' | 'work_choice_merged' | 'work_choices_unavailable'
  | 'invalid_work_choice' | 'client_required' | 'category_required_for_task' | 'category_not_for_client'
  | 'invalid_minutes' | 'invalid_description' | 'time_entry_key_reused'
  | 'work_details_required' | 'invalid_service_period' | 'invalid_lines' | 'split_total_mismatch' | 'session_too_old'
  | 'session_too_short' | 'work_lines_unavailable' | 'shift_already_split' | 'shift_not_completed' | 'work_log_key_reused'
  | 'location_outside_site' | 'location_refused' | 'location_unavailable' | 'invalid_location' | 'location_rules_off'
  | 'schedule_required' | 'on_break' | 'segment_too_short' | 'same_work_category' | 'too_many_switches' | 'period_locked'
  | 'entry_not_withdrawable' | 'change_not_allowed' | 'change_request_open' | 'entry_change_key_reused' | 'invalid_change_times'
  | 'nothing_changed' | 'entry_in_saved_export' | 'overlapping_shift' | 'invalid_reason'
  | 'lunch_already_paid' | 'break_not_reportable' | 'break_not_found' | 'payroll_applied' | 'period_ownership_fence_blocked'
  | 'invalid_break_id' | 'invalid_note';

/**
 * Refusals of "I worked during lunch" (W-B), shown with the server's own plain
 * sentence ("Ask your manager to mark the lunch paid.").
 */
export const WORKED_LUNCH_CODES = new Set(['lunch_already_paid', 'break_not_reportable', 'break_not_found', 'payroll_applied',
  'period_ownership_fence_blocked', 'period_locked', 'entry_in_saved_export', 'invalid_break_id', 'invalid_note']);

/** Refusals of a worker's withdraw or change request (AP-6), shown with the server's own sentence. */
export const ENTRY_CHANGE_CODES = new Set(['entry_not_withdrawable', 'change_not_allowed', 'change_request_open', 'entry_change_key_reused',
  'invalid_change_times', 'nothing_changed', 'entry_in_saved_export', 'overlapping_shift', 'invalid_reason', 'period_locked']);

/** Work line refusals whose body says which line and what it needs (p2.03). */
const WORK_LINE_DETAIL_CODES = new Set(['work_details_required', 'invalid_service_period', 'invalid_minutes', 'invalid_description',
  'invalid_work_choice', 'client_required', 'category_required_for_task', 'category_not_for_client', 'work_choice_retired', 'work_choice_merged',
  'split_total_mismatch']);

export class EmployeeApiError extends Error {
  readonly kind: EmployeeApiErrorKind;
  readonly status: number | null;
  readonly retryAfterSeconds: number | null;
  /** The client a merged client's work now belongs to, when the API names one (work_choice_merged). */
  readonly replacementName: string | null;
  /** For a work line refusal: the response body (the line, what it misses, the expected minutes). */
  readonly details: Record<string, unknown> | null;

  constructor(
    kind: EmployeeApiErrorKind,
    status: number | null = null,
    retryAfterSeconds: number | null = null,
    replacementName: string | null = null,
    details: Record<string, unknown> | null = null,
  ) {
    super(`Employee API ${kind}${status ? ` (${status})` : ''}`);
    this.name = 'EmployeeApiError';
    this.kind = kind;
    this.status = status;
    this.retryAfterSeconds = retryAfterSeconds;
    this.replacementName = replacementName;
    this.details = details;
  }
}

/** Clerk's reverification hint, as RecentVerification#require_recent_verification! sends it. */
export interface ReverificationHint {
  type: string;
  reason: string;
  metadata?: { reverification?: { level?: string; afterMinutes?: number } };
}

/** The API wants a fresh sign-in check before this change. The auth provider prompts and retries. */
export class StepUpRequiredError extends Error {
  readonly hint: ReverificationHint;

  constructor(hint: ReverificationHint) {
    super('Step-up verification required');
    this.name = 'StepUpRequiredError';
    this.hint = hint;
  }
}

/** The person closed the "confirm it's you" prompt. Nothing was changed. */
export class StepUpCancelledError extends Error {
  constructor() {
    super('Step-up verification cancelled');
    this.name = 'StepUpCancelledError';
  }
}

function reverificationHint(body: unknown): ReverificationHint | null {
  const hint = record(record(body)?.clerk_error);
  return hint && hint.reason === 'reverification-error' && typeof hint.type === 'string' ? hint as unknown as ReverificationHint : null;
}

/** M4-2 "Finding links": GET /api/v1/employee/links, the signed-in user's eligible links. */
export interface EmployeeLink {
  id: string;
  companyName: string;
  subdomainSlug: string | null;
  demo?: boolean;
  status: string;
  formerAccessUntil: string | null;
  latestPayDate: string | null;
}

export interface EmployeeApiOptions {
  baseUrl: string;
  /** `fresh` skips Clerk's token cache, so a just-finished reverification counts. */
  getToken: (options?: { fresh?: boolean }) => Promise<string | null>;
  grantToken?: string;
  fetchImpl?: typeof fetch;
  isOnline?: () => boolean;
}

interface RequestOptions {
  linkId?: string;
  /** A time-only contributor's grant (p2.01), sent in place of a link. */
  timeOnlyGrantId?: string;
  method?: 'GET' | 'POST' | 'PATCH' | 'DELETE';
  body?: unknown;
  signal?: AbortSignal;
  /** A change behind step-up: a reverification 403 throws StepUpRequiredError, and the token is fresh. */
  stepUp?: boolean;
  /** Before sign-in (sign-up checks): no Authorization header. */
  anonymous?: boolean;
}

// Same bounds the API checks before it looks anything up (base_controller.rb).
const LINK_ID = /^[1-9]\d{0,18}$/;

export function isLinkId(value: string): boolean {
  return LINK_ID.test(value) && BigInt(value) <= 2n ** 63n - 1n;
}

function retryAfter(header: string | null): number | null {
  if (!header) return null;
  const seconds = Number(header);
  return Number.isFinite(seconds) && seconds >= 0 ? seconds : null;
}

/** Only known codes affect the user-facing error. */
export function errorForStatus(
  status: number,
  retryAfterHeader: string | null = null,
  code: unknown = null,
  body: unknown = null,
): EmployeeApiError {
  if (status === 401) return new EmployeeApiError('unauthorized', status);
  if (status === 403 && code === 'practice_sign_in_change') return new EmployeeApiError(code, status);
  if (status === 403 && code === 'mfa_enrollment_required') return new EmployeeApiError('mfa_enrollment_required', status);
  if (status === 403 && code === 'mfa_required') return new EmployeeApiError('mfa_required', status);
  if (status === 403 && code === 'employee_app_unavailable') return new EmployeeApiError('employee_app_unavailable', status);
  // Sign-up and claim name these only after the invite check passed
  // (EmployeeLinks::EMAIL_MISMATCH, CODE_RETIRED), so they reveal nothing.
  if ((status === 403 || status === 422) && (code === 'email_mismatch' || code === 'code_retired' || code === 'phone_sign_in_off'
    || code === 'phone_code_only')) {
    return new EmployeeApiError(code, status);
  }
  // About the typed number alone, answered before any invite check; names the allowed places.
  if (status === 422 && code === 'phone_number_unsupported') {
    return new EmployeeApiError('phone_number_unsupported', status, null, null, record(body));
  }
  // The chosen password: missing, or refused by Clerk with its own reason (after the invite check passed).
  if (status === 422 && (code === 'password_required' || code === 'password_rejected')) {
    return new EmployeeApiError(code, status, null, null, record(body));
  }
  // The one answer for a phone sign-in's wrong number, wrong password, or no such login.
  if (status === 422 && code === 'phone_sign_in_failed') return new EmployeeApiError('phone_sign_in_failed', status);
  if ((status === 409 || status === 422) && typeof code === 'string' && WORKED_LUNCH_CODES.has(code)) {
    return new EmployeeApiError(code as EmployeeApiErrorKind, status, null, null, record(body));
  }
  if ((status === 409 || status === 422) && typeof code === 'string' && ENTRY_CHANGE_CODES.has(code)) {
    return new EmployeeApiError(code as EmployeeApiErrorKind, status, null, null, record(body));
  }
  // Any other 403 is treated like 404 so nothing leaks.
  if (status === 403 || status === 404) return new EmployeeApiError('not_found', status);
  if (status === 429 && code === 'email_code_daily_limit') return new EmployeeApiError(code, status);
  if (status === 422 && (
    code === 'statement_email_unconfirmed'
    || code === 'emergency_contact_limit'
    || code === 'personal_email_required'
    || code === 'access_proof_invalid'
    || code === 'disclosure_outdated'
    || code === 'no_active_consent'
    || code === 'consent_active'
    || code === 'invalid_action_key'
    || code === 'mutual_consent_required'
    || code === 'extraordinary_emergency_required'
    || code === 'future_recovery_time'
    || code === 'invalid_recovery_interval'
    || code === 'invalid_break_relief'
    || code === 'invalid_break_time'
    || code === 'invalid_breaks'
    || code === 'invalid_break_type'
    || code === 'overlapping_break'
    || code === 'invalid_recovery_parameters'
    || code === 'invalid_work_date'
    || code === 'site_not_assigned'
    || code === 'site_archived'
    || code === 'work_category_not_assigned'
    || code === 'work_category_archived'
    || code === 'no_active_assignment'
    || code === 'no_assignment_at_time'
    || code === 'incomplete_work_choice'
    || code === 'invalid_site'
    || code === 'invalid_work_category'
    || code === 'invalid_assignment_version'
    || code === 'undo_cancel_unavailable'
    || code === 'other_description_required'
    || code === 'leave_too_long'
    || code === 'employee_terminated'
    || code === 'invalid_work_choice'
    || code === 'client_required'
    || code === 'category_required_for_task'
    || code === 'category_not_for_client'
    || code === 'invalid_minutes'
    || code === 'invalid_description'
    || code === 'work_details_required'
    || code === 'invalid_service_period'
    || code === 'invalid_lines'
    || code === 'split_total_mismatch'
    || code === 'session_too_old'
    || code === 'session_too_short'
    || code === 'invalid_location'
    || code === 'location_rules_off'
    || code === 'segment_too_short'
    || code === 'same_work_category'
    || code === 'too_many_switches'
  )) {
    return new EmployeeApiError(code, status, null, null, WORK_LINE_DETAIL_CODES.has(code) ? record(body) : null);
  }
  if (status === 429) return new EmployeeApiError('rate_limited', status, retryAfter(retryAfterHeader));
  if (status === 409 && (
    code === 'terms_updated'
    || code === 'terms_acceptance_required'
    || code === 'address_on_file_changed'
    || code === 'already_clocked_in'
    || code === 'not_clocked_in'
    || code === 'shift_on_break'
    || code === 'shift_mismatch'
    || code === 'overlapping_shift'
    || code === 'already_on_break'
    || code === 'not_on_break'
    || code === 'break_mismatch'
    || code === 'overlapping_break'
    || code === 'active_break_end_required'
    || code === 'no_active_break'
    || code === 'inconsistent_active_break'
    || code === 'invalid_break_time'
    || code === 'shift_not_found'
    || code === 'shift_already_completed'
    || code === 'exception_already_recorded'
    || code === 'meal_waiver_ineligible_duration'
    || code === 'split_shift_required'
    || code === 'split_shift_not_completed'
    || code === 'ambiguous_split_shift_pair'
    || code === 'work_date_required'
    || code === 'work_date_not_covered_by_shift'
    || code === 'clock_action_key_reused'
    || code === 'assignment_changed'
    || code === 'clock_in_too_early'
    || code === 'scheduled_shift_ended'
    || code === 'leave_overlap'
    || code === 'leave_request_changed'
    || code === 'leave_request_not_cancellable'
    || code === 'work_choice_retired'
    || code === 'work_choice_merged'
    || code === 'work_choices_unavailable'
    || code === 'time_entry_key_reused'
    || code === 'work_lines_unavailable'
    || code === 'shift_already_split'
    || code === 'shift_not_completed'
    || code === 'work_log_key_reused'
    || code === 'location_outside_site'
    || code === 'location_refused'
    || code === 'location_unavailable'
    || code === 'schedule_required'
    || code === 'on_break'
    || code === 'period_locked'
  )) {
    return new EmployeeApiError(code, status, null, code === 'work_choice_merged' ? replacementName(body) : null,
      WORK_LINE_DETAIL_CODES.has(code) ? record(body) : null);
  }
  if (status === 409) return new EmployeeApiError('conflict', status);
  if (status === 422 || status === 400) return new EmployeeApiError('invalid', status);
  return new EmployeeApiError('server', status);
}

/** The name of the client a merged one now belongs to, only if it is plain, short text. */
function replacementName(body: unknown): string | null {
  const replacement = record(record(body)?.replacement);
  const name = replacement?.name;
  return typeof name === 'string' && name.trim() !== '' && name.length <= 240 ? name.trim() : null;
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function text(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value : null;
}

/**
 * A JSON number above 2^53 has already been rounded by the time it's parsed,
 * so it may name a different link. Numbers count only while they're safe
 * integers; larger ids must arrive as decimal strings.
 */
function linkIdFrom(value: unknown): string {
  if (typeof value === 'number') return Number.isSafeInteger(value) ? String(value) : '';
  return typeof value === 'string' ? value : '';
}

/**
 * GET /employee/links (AccountController#links, served):
 * { links: [{ id, company_name, subdomain_slug, status, former_access_until, latest_pay_date }] }.
 * Also accepts a bare array, and drops entries without a usable id.
 */
export function parseLinks(data: unknown): EmployeeLink[] {
  const list = Array.isArray(data) ? data : record(data)?.links;
  if (!Array.isArray(list)) return [];
  return list.flatMap((item) => {
    const entry = record(item);
    const id = entry ? linkIdFrom(entry.id) : '';
    if (!entry || !isLinkId(id)) return [];
    return [{
      id,
      companyName: text(entry.company_name) ?? '',
      subdomainSlug: text(entry.subdomain_slug),
      demo: entry.demo === true,
      status: text(entry.status) ?? 'active',
      // An instant at the end of the last Guam day; kept as that day.
      formerAccessUntil: accessDay(entry.former_access_until),
      latestPayDate: isoDate(entry.latest_pay_date),
    }];
  });
}

/** The API base, parsed once: its origin and its path without a trailing slash. */
export interface EmployeeApiBase {
  origin: string;
  path: string;
}

export function parseApiBase(baseUrl: string, pageOrigin: string = globalThis.location?.origin ?? 'http://localhost'): EmployeeApiBase {
  const base = new URL(baseUrl, pageOrigin);
  return { origin: base.origin, path: base.pathname.replace(/\/+$/, '') };
}

// `..` and `.` segments (also percent-encoded) and backslashes could walk the
// URL out of /employee/, so they're refused before the URL is built.
const UNSAFE_PATH = /\\|%5c|(?:^|\/)(?:\.|%2e){1,2}(?:\/|$)/i;

/** Resolves an /employee/ path against the API base, or throws if it would leave it. */
export function employeeUrl(base: EmployeeApiBase, path: string): URL {
  const [pathname] = path.split('?');
  if (UNSAFE_PATH.test(pathname)) throw new Error('The employee API client refuses unsafe paths');
  const url = new URL(`${base.path}${path}`, base.origin);
  if (url.origin !== base.origin || !url.pathname.startsWith(`${base.path}/employee/`)) {
    throw new Error('The employee API client only calls /employee/ routes on the API origin');
  }
  return url;
}

/** The one route outside /employee/ this client calls: /auth/me, which binds a new sign-up (M4-2). */
export function authMeUrl(base: EmployeeApiBase): URL {
  return new URL(`${base.path}/auth/me`, base.origin);
}

function statementsQuery(year: number | null, page: number): string {
  const query = new URLSearchParams({ page: String(page) });
  if (year) query.set('year', String(year));
  return query.toString();
}

function leaveResult(data: unknown): WorkerLeaveRequest {
  const parsed = parseWorkerLeaveRequest(record(data)?.leave_request);
  if (!parsed) throw new EmployeeApiError('server');
  return parsed;
}

function pathId(value: string): string {
  if (!/^[A-Za-z0-9_-]{1,64}$/.test(value)) throw new EmployeeApiError('resource_not_found');
  return value;
}

export function createEmployeeApi({ baseUrl, getToken, grantToken, fetchImpl = (...args) => fetch(...args), isOnline = () => navigator.onLine }: EmployeeApiOptions) {
  const base = parseApiBase(baseUrl);
  const contextUrl = employeeUrl(base, '/employee/context');

  function isTokenNetworkError(error: unknown): boolean {
    if (error instanceof TypeError) return true;
    return error instanceof Error && /offline|network|failed to fetch/i.test(`${error.name} ${error.message}`);
  }

  async function sessionToken(fresh = false): Promise<string> {
    let token: string | null;
    try {
      token = await getToken(fresh ? { fresh } : undefined);
    } catch (error) {
      // Clerk rejects (ClerkOfflineError) when the connection drops mid-refresh.
      if (!isOnline()) throw new EmployeeApiError('offline');
      throw new EmployeeApiError(isTokenNetworkError(error) ? 'network' : 'server');
    }
    if (!token) throw new EmployeeApiError('unauthorized');
    return token;
  }

  async function send(url: URL, { linkId, timeOnlyGrantId, method = 'GET', body, signal, stepUp = false, anonymous = false }: RequestOptions, accept: string): Promise<Response> {
    if (linkId !== undefined && !isLinkId(linkId)) throw new EmployeeApiError('not_found');
    if (timeOnlyGrantId !== undefined && !isLinkId(timeOnlyGrantId)) throw new EmployeeApiError('not_found');
    if (!isOnline()) throw new EmployeeApiError('offline');

    const headers: Record<string, string> = { Accept: accept };
    if (!anonymous) headers.Authorization = `Bearer ${await sessionToken(stepUp)}`;
    if (grantToken) headers[SUPPORT_HEADER] = grantToken;
    else if (linkId !== undefined) headers['X-Employee-Link-Id'] = linkId;
    else if (timeOnlyGrantId !== undefined) headers['X-Time-Only-Grant-Id'] = timeOnlyGrantId;
    if (body !== undefined) headers['Content-Type'] = 'application/json';

    let response: Response;
    try {
      signal?.throwIfAborted();
      response = await fetchImpl(url.toString(), {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
        signal,
        credentials: 'omit',
        // Pay data never goes into the HTTP cache, and a redirect never carries the token elsewhere.
        cache: 'no-store',
        redirect: 'error',
      });
    } catch (error) {
      if (signal?.aborted) throw error;
      if (!isOnline()) throw new EmployeeApiError('offline');
      throw new EmployeeApiError(error instanceof TypeError ? 'network' : 'server');
    }

    if (!response.ok) {
      // Every employee screen is the practice person's own, so a refused pass is over.
      if (response.status === 401 && !anonymous) practiceOver(true);
      let code: unknown = null;
      let errorBody: unknown = null;
      let formProblem: Error | undefined;
      const isW4 = url.pathname.startsWith(`${base.path}/employee/w4`);
      // A W-9 refusal in its own words: a field's plain reason, a stale review, Form W-8 guidance.
      const isW9Write = method === 'POST' && url.pathname.startsWith(`${base.path}/employee/w9/`);
      if ((isW4 && [403, 404, 409, 422, 503].includes(response.status)) || (isW9Write && [409, 422, 503].includes(response.status))
        || response.status === 403 || ((stepUp || method !== 'GET') && [409, 422, 429].includes(response.status))) {
        const body: unknown = await response.json().catch(() => null);
        const hint = stepUp && response.status === 403 ? reverificationHint(body) : null;
        if (hint) throw new StepUpRequiredError(hint);
        code = record(body)?.code ?? null;
        errorBody = body;
        const message = record(body)?.error;
        if (isW4 && typeof code === 'string' && code.startsWith('w4_') && typeof message === 'string') {
          formProblem = new W4ApiProblem(code, message);
        }
        if (isW9Write && [409, 422, 503].includes(response.status)) formProblem = w9ProblemFrom(response.status, body) ?? undefined;
      }
      const error = errorForStatus(response.status, response.headers.get('Retry-After'), code, errorBody);
      if (error.kind === 'not_found' && linkId && url.pathname !== contextUrl.pathname && !signal?.aborted) {
        // A missing record and a closed link have the same response. Only the
        // separate context check can confirm that the link itself stopped working.
        await send(contextUrl, { linkId, signal }, 'application/json');
        throw formProblem ?? new EmployeeApiError('resource_not_found', response.status);
      }
      throw formProblem ?? error;
    }
    return response;
  }

  async function readJson<T>(response: Response): Promise<T | null> {
    if (response.status === 204) return null;
    const contentType = response.headers.get('Content-Type') ?? '';
    return contentType.includes('application/json') ? await response.json() as T : null;
  }

  async function request<T>(path: string, options: RequestOptions = {}): Promise<T | null> {
    return readJson<T>(await send(employeeUrl(base, path), options, 'application/json'));
  }

  async function w4Data<T>(path: string, options: RequestOptions): Promise<T> {
    const data = await request<T>(path, options);
    if (!data || typeof data !== 'object') throw new EmployeeApiError('server');
    return data;
  }

  /** The pay-period work summary path, with the chosen period (or none for the current one). */
  function summaryPath(path: string, period: string | null): string {
    return period ? `${path}?${new URLSearchParams({ period }).toString()}` : path;
  }

  async function summary(path: string, options: RequestOptions): Promise<WorkSummaryState> {
    const parsed = parseWorkSummary(await request<unknown>(path, options));
    if (!parsed) throw new EmployeeApiError('server');
    return parsed;
  }

  /** A work summary CSV or PDF, held only in memory as a Blob. */
  async function summaryFile(path: string, format: WorkSummaryFormat, options: RequestOptions): Promise<Blob> {
    const response = await send(employeeUrl(base, path), options, format === 'csv' ? 'text/csv' : 'application/pdf');
    return response.blob();
  }

  /** A PDF, held only in memory as a Blob. */
  async function pdf(path: string, linkId: string): Promise<Blob> {
    const response = await send(employeeUrl(base, path), { linkId }, 'application/pdf');
    return response.blob();
  }

  return {
    request,
    async links(signal?: AbortSignal): Promise<EmployeeLink[]> {
      const body = await request<unknown>('/employee/links', { signal });
      keepPhoneDeviceToken(record(body)?.phone_device_token);
      return parseLinks(body);
    },
    /** Other destinations for this login (staff console, time entry). Never stops the employee app from opening. */
    async workspaces(signal?: AbortSignal): Promise<WorkspaceDestinations> {
      return parseWorkspaces(await request<unknown>('/employee/workspaces', { signal }));
    },
    async timeOnly(grantId: string, signal?: AbortSignal): Promise<TimeOnlyState> {
      const parsed = parseTimeOnlyState(await request<unknown>('/employee/time_only', { timeOnlyGrantId: grantId, signal }));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async submitTimeOnlyEntry(
      grantId: string,
      actionKey: string,
      entry: { workDate: string; minutes: number; description: string },
    ): Promise<{ entry: TimeOnlyEntry; replayed: boolean }> {
      const response = await send(
        employeeUrl(base, '/employee/time_only/entries'),
        {
          timeOnlyGrantId: grantId,
          method: 'POST',
          body: { action_key: actionKey, work_date: entry.workDate, minutes: entry.minutes, description: entry.description },
        },
        'application/json',
      );
      const parsed = parseTimeOnlyEntryResult(await readJson<unknown>(response));
      if (!parsed) throw new EmployeeApiError('server');
      return { entry: parsed, replayed: response.headers.get('X-Idempotent-Replay') === 'true' };
    },
    async context(linkId: string, signal?: AbortSignal): Promise<EmployeeContextInfo> {
      return parseContext(await request<unknown>('/employee/context', { linkId, signal }));
    },
    async statements(linkId: string, { year = null, page = 1 }: { year?: number | null; page?: number } = {}, signal?: AbortSignal): Promise<StatementPage> {
      return parseStatementPage(await request<unknown>(`/employee/statements?${statementsQuery(year, page)}`, { linkId, signal }));
    },
    async statement(linkId: string, statementId: string, signal?: AbortSignal): Promise<StatementDetail> {
      const detail = parseStatementDetail(await request<unknown>(`/employee/statements/${pathId(statementId)}`, { linkId, signal }));
      if (!detail) throw new EmployeeApiError('server');
      return detail;
    },
    statementPdf(linkId: string, statementId: string): Promise<Blob> {
      return pdf(`/employee/statements/${pathId(statementId)}/pdf`, linkId);
    },
    async taxForms(linkId: string, signal?: AbortSignal): Promise<TaxForm[]> {
      return parseTaxForms(await request<unknown>('/employee/tax_forms', { linkId, signal }));
    },
    taxFormPdf(linkId: string, formId: string): Promise<Blob> {
      return pdf(`/employee/tax_forms/${pathId(formId)}/pdf`, linkId);
    },
    w4History(linkId: string, signal: AbortSignal): Promise<W4History> {
      return w4Data('/employee/w4', { linkId, signal });
    },
    w4Pdf(linkId: string, id: string): Promise<Blob> {
      return pdf(`/employee/w4/${pathId(id)}/pdf`, linkId);
    },
    async w4PaperCopies(linkId: string, signal: AbortSignal): Promise<W4PaperCopy[]> {
      const data = await w4Data<{ w4_uploads: W4PaperCopy[] }>('/employee/w4_uploads', { linkId, signal });
      return data.w4_uploads;
    },
    async w4PaperDownload(linkId: string, id: string): Promise<Blob> {
      const response = await send(employeeUrl(base, `/employee/w4_uploads/${pathId(id)}/download`), { linkId }, '*/*');
      return response.blob();
    },
    w4Draft(linkId: string, signal: AbortSignal): Promise<W4DraftState> {
      return w4Data('/employee/w4/draft', { linkId, signal });
    },
    saveW4Step(linkId: string, body: { year: number; step: W4Step; draft_id?: string; w4_entries: W4Entries; ssn?: string; payload_sha256?: string }): Promise<W4Draft> {
      return w4Data('/employee/w4/draft', { linkId, method: 'PATCH', body });
    },
    async discardW4Draft(linkId: string, signal?: AbortSignal): Promise<void> {
      await request('/employee/w4/draft', { linkId, method: 'DELETE', signal });
    },
    confirmW4(linkId: string, body: { draft_id: string; payload_sha256: string }): Promise<W4Confirmation> {
      return w4Data('/employee/w4/confirm', { linkId, method: 'POST', body, stepUp: true });
    },
    signW4(linkId: string, body: { draft_id: string; payload_sha256: string; ceremony_version_id: string; ceremony_digest: string;
      w4_entries: W4Entries; typed_name: string }): Promise<W4Receipt> {
      // Request a fresh token. Stale MFA returns to the confirmation step.
      return w4Data('/employee/w4/sign', { linkId, method: 'POST', body, stepUp: true });
    },
    /** The W-9 form's wording and whether this contractor can sign it. Opened only when they open the form: it can add a draft signing version. */
    async w9Form(linkId: string, signal: AbortSignal): Promise<W9FormInfo> {
      const form = parseW9Form(await request<unknown>('/employee/w9', { linkId, signal }));
      if (!form) throw new EmployeeApiError('server');
      return form;
    },
    /** The tax number step: the server's rules, with a plain reason. The number goes only in the body. */
    async checkW9Tin(linkId: string, body: { tin_type: string; tin: string; line3a_tax_classification: string }): Promise<void> {
      await request('/employee/w9/check_tin', { linkId, method: 'POST', body: { w9: body } });
    },
    async previewW9(linkId: string, entries: Record<string, unknown>): Promise<W9Preview> {
      const preview = parseW9Preview(await request<unknown>('/employee/w9/preview', { linkId, method: 'POST', body: { w9: entries }, stepUp: true }));
      if (!preview) throw new EmployeeApiError('server');
      return preview;
    },
    async signW9(linkId: string, body: { w9: Record<string, unknown>; payload_sha256: string; preview_token: string; typed_name: string;
      signer_title?: string; ceremony_version_id: string }): Promise<W9Receipt> {
      const receipt = parseW9Receipt(await request<unknown>('/employee/w9/sign', { linkId, method: 'POST', body, stepUp: true }));
      if (!receipt) throw new EmployeeApiError('server');
      return receipt;
    },
    async helpContacts(linkId: string, signal?: AbortSignal): Promise<HelpContact[]> {
      return parseHelpContacts(await request<unknown>('/employee/help', { linkId, signal }));
    },
    /** "My job", or null for a former job. A 404 here (an API without the route yet) shows nothing, not "access ended". */
    async job(linkId: string, signal?: AbortSignal): Promise<EmployeeJob | null> {
      try {
        return parseJob(await request<unknown>('/employee/job', { linkId, signal }));
      } catch (error) {
        if (error instanceof EmployeeApiError && error.kind === 'resource_not_found') return null;
        throw error;
      }
    },
    async profile(linkId: string, signal?: AbortSignal): Promise<EmployeeProfile> {
      return parseProfile(await request<unknown>('/employee/profile', { linkId, signal }));
    },
    async updatePhone(linkId: string, phone: string): Promise<EmployeeProfile> {
      return parseProfile(await request<unknown>('/employee/profile/phone', { linkId, method: 'PATCH', body: { phone }, stepUp: true }));
    },
    /** Emails a code to the new address. Returns the id to confirm it with. */
    async startEmailChange(linkId: string, email: string): Promise<string> {
      const verificationId = verificationIdFrom(await request<unknown>('/employee/profile/email', { linkId, method: 'POST', body: { email }, stepUp: true }));
      if (!verificationId) throw new EmployeeApiError('server');
      return verificationId;
    },
    async confirmEmailChange(linkId: string, verificationId: string, code: string): Promise<EmployeeProfile> {
      return parseProfile(await request<unknown>('/employee/profile/email/confirm', {
        linkId, method: 'POST', body: { verification_id: verificationId, code }, stepUp: true,
      }));
    },
    async saveEmergencyContact(linkId: string, contact: { id?: string; name: string; relationship: string; phone: string }): Promise<EmployeeProfile> {
      const body = { name: contact.name.trim(), relationship: contact.relationship.trim(), phone: contact.phone.trim() };
      const path = contact.id ? `/employee/emergency_contacts/${pathId(contact.id)}` : '/employee/emergency_contacts';
      return parseProfile(await request<unknown>(path, { linkId, method: contact.id ? 'PATCH' : 'POST', body, stepUp: true }));
    },
    async removeEmergencyContact(linkId: string, contactId: string): Promise<EmployeeProfile> {
      return parseProfile(await request<unknown>(`/employee/emergency_contacts/${pathId(contactId)}`, { linkId, method: 'DELETE', stepUp: true }));
    },
    async requestAddressChange(linkId: string, address: Address, requestId?: string): Promise<EmployeeProfile> {
      const path = requestId ? `/employee/address_requests/${pathId(requestId)}` : '/employee/address_requests';
      return parseProfile(await request<unknown>(path, { linkId, method: requestId ? 'PATCH' : 'POST', body: { address: addressBody(address) }, stepUp: true }));
    },
    async cancelAddressRequest(linkId: string, requestId: string): Promise<EmployeeProfile> {
      return parseProfile(await request<unknown>(`/employee/address_requests/${pathId(requestId)}`, { linkId, method: 'DELETE', stepUp: true }));
    },
    async deliveryConsents(linkId: string, signal?: AbortSignal): Promise<DeliveryConsentsState> {
      return parseDeliveryConsents(await request<unknown>('/employee/delivery_consents', { linkId, signal }));
    },
    /** AP-6: what each recent shift allows (withdraw, request a change) and the entries you withdrew. */
    async entryChanges(linkId: string, signal?: AbortSignal): Promise<EntryChangesState> {
      const parsed = parseEntryChanges(await request<unknown>('/employee/clock/entry_changes', { linkId, signal }));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async withdrawEntry(linkId: string, actionKey: string, input: { shiftId: string; reason: string }): Promise<EntryChangeRequest> {
      const body = await request<unknown>('/employee/clock/entry_changes/withdrawals', {
        linkId, method: 'POST', body: { action_key: actionKey, shift_id: input.shiftId, reason: input.reason },
      });
      const parsed = parseEntryChangeRequest(record(body)?.withdrawal);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async requestShiftChange(linkId: string, actionKey: string, input: {
      shiftId: string; clockedInAt: string; clockedOutAt: string; unpaidBreakMinutes: number | null; reason: string;
    }): Promise<EntryChangeRequest> {
      const body = await request<unknown>('/employee/clock/entry_changes/change_requests', {
        linkId,
        method: 'POST',
        body: {
          action_key: actionKey, shift_id: input.shiftId, clocked_in_at: input.clockedInAt, clocked_out_at: input.clockedOutAt,
          unpaid_break_minutes: input.unpaidBreakMinutes, reason: input.reason,
        },
      });
      const parsed = parseEntryChangeRequest(record(body)?.change_request);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    /** Practice work lines (p2.03): what Log my day and splitting a session need. */
    async workLines(linkId: string, signal?: AbortSignal): Promise<WorkLinesState> {
      const parsed = parseWorkLinesState(await request<unknown>('/employee/work_lines', { linkId, signal }));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async submitDayLog(linkId: string, actionKey: string, log: { workDate: string; lines: WorkLineInput[] }): Promise<{ workLog: SavedWorkLog; replayed: boolean }> {
      const response = await send(
        employeeUrl(base, '/employee/work_lines/day_logs'),
        { linkId, method: 'POST', body: { action_key: actionKey, work_date: log.workDate, lines: log.lines } },
        'application/json',
      );
      const parsed = parseWorkLog(record(await readJson<unknown>(response))?.work_log);
      if (!parsed) throw new EmployeeApiError('server');
      return { workLog: parsed, replayed: response.headers.get('X-Idempotent-Replay') === 'true' };
    },
    async splitSession(linkId: string, actionKey: string, split: { shiftId: string; lines: WorkLineInput[] }): Promise<{ workLog: SavedWorkLog; replayed: boolean }> {
      const response = await send(
        employeeUrl(base, '/employee/work_lines/splits'),
        { linkId, method: 'POST', body: { action_key: actionKey, shift_id: split.shiftId, lines: split.lines } },
        'application/json',
      );
      const parsed = parseWorkLog(record(await readJson<unknown>(response))?.work_log);
      if (!parsed) throw new EmployeeApiError('server');
      return { workLog: parsed, replayed: response.headers.get('X-Idempotent-Replay') === 'true' };
    },
    /** The worker's own hours for a pay period by client, category and task (p2.04). */
    workSummary(linkId: string, period: string | null, signal?: AbortSignal): Promise<WorkSummaryState> {
      return summary(summaryPath('/employee/work_summary', period), { linkId, signal });
    },
    workSummaryFile(linkId: string, period: string, format: WorkSummaryFormat): Promise<Blob> {
      return summaryFile(summaryPath(`/employee/work_summary/${format}`, period), format, { linkId });
    },
    /** A time-only contributor's own entries on this grant for a pay period (p2.04). */
    timeOnlySummary(grantId: string, period: string | null, signal?: AbortSignal): Promise<WorkSummaryState> {
      return summary(summaryPath('/employee/time_only/summary', period), { timeOnlyGrantId: grantId, signal });
    },
    timeOnlySummaryFile(grantId: string, period: string, format: WorkSummaryFormat): Promise<Blob> {
      return summaryFile(summaryPath(`/employee/time_only/summary/${format}`, period), format, { timeOnlyGrantId: grantId });
    },
    /** #879: the notice is null until one is due; the waiting count is null without an open pay period. */
    async cutoffNotice(linkId: string, signal?: AbortSignal): Promise<PhoneCutoffState> {
      const data = await request<{ cutoff_notice?: unknown; waiting_for_approval?: unknown }>('/employee/clock/cutoff_notice', { linkId, signal });
      return { notice: parseCutoffNotice(data?.cutoff_notice), waitingForApproval: parseWaitingForApproval(data?.waiting_for_approval) };
    },
    async acknowledgeCutoffNotice(linkId: string, notice: Pick<PhoneCutoffNotice, 'noticeId' | 'stage'>): Promise<PhoneCutoffNotice | null> {
      const data = await request<{ cutoff_notice?: unknown }>('/employee/clock/cutoff_notice/acknowledge', {
        linkId, method: 'POST', body: { notice_id: notice.noticeId, stage: notice.stage },
      });
      return parseCutoffNotice(data?.cutoff_notice);
    },
    async clockStatus(linkId: string, signal?: AbortSignal): Promise<PhoneClockState> {
      const parsed = parseClockState(await request<unknown>('/employee/clock', { linkId, signal }));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async clockIn(
      linkId: string,
      actionKey: string,
      workChoice?: { siteId?: string | null; workCategoryId?: string | null; assignmentVersion?: number | null },
      practiceChoice?: { clientId: string; categoryId?: string | null; taskId?: string | null },
      location?: ClockLocationReading | null,
    ): Promise<PhoneClockActionResult> {
      const body: Record<string, unknown> = { action_key: actionKey };
      if (practiceChoice?.clientId) {
        body.practice_choice = {
          client_id: practiceChoice.clientId,
          ...(practiceChoice.categoryId ? { category_id: practiceChoice.categoryId } : {}),
          ...(practiceChoice.taskId ? { task_id: practiceChoice.taskId } : {}),
        };
      }
      if (location) body.location = locationBody(location);
      if (workChoice?.siteId) body.site_id = workChoice.siteId;
      if (workChoice?.workCategoryId) body.work_category_id = workChoice.workCategoryId;
      if (workChoice?.assignmentVersion !== undefined && workChoice?.assignmentVersion !== null) {
        body.assignment_version = workChoice.assignmentVersion;
      }
      const response = await send(
        employeeUrl(base, '/employee/clock/in'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const replayed = response.headers.get('X-Idempotent-Replay') === 'true';
      const parsed = parseClockActionResult(await readJson<unknown>(response), replayed);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    /** Switch work category without clocking out (p3.02); replaying the same key answers with the first result. */
    async switchWorkCategory(linkId: string, actionKey: string, workCategoryId: string): Promise<ClockCategorySwitchResult> {
      const response = await send(
        employeeUrl(base, '/employee/clock/category_switches'),
        { linkId, method: 'POST', body: { action_key: actionKey, work_category_id: workCategoryId } },
        'application/json',
      );
      const parsed = parseClockCategorySwitchResult(await readJson<unknown>(response));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    /**
     * With endActiveBreak the open break ends at the clock-out time in the same
     * request ("End break & clock out"); fullyRelieved answers the lunch question.
     */
    async clockOut(
      linkId: string,
      actionKey: string,
      shiftId?: string | null,
      endBreak?: { breakId?: string | null; fullyRelieved?: boolean | null },
    ): Promise<PhoneClockActionResult> {
      const body: Record<string, unknown> = { action_key: actionKey };
      if (shiftId) body.shift_id = shiftId;
      if (endBreak) {
        body.end_active_break = true;
        if (endBreak.breakId) body.break_id = endBreak.breakId;
        if (typeof endBreak.fullyRelieved === 'boolean') body.fully_relieved = endBreak.fullyRelieved;
      }
      const response = await send(
        employeeUrl(base, '/employee/clock/out'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const replayed = response.headers.get('X-Idempotent-Replay') === 'true';
      const parsed = parseClockActionResult(await readJson<unknown>(response), replayed);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async startBreak(
      linkId: string,
      actionKey: string,
      payload: { breakType: ClockBreakType; companyBreakTypeId?: string | null; shiftId?: string | null; notes?: string | null },
    ): Promise<PhoneClockActionResult> {
      const body: Record<string, unknown> = {
        action_key: actionKey,
        break_type: payload.breakType,
      };
      // A company-defined break (W-B) is named by its id; the kind stays as the older servers' fallback.
      if (payload.companyBreakTypeId) body.company_break_type_id = payload.companyBreakTypeId;
      if (payload.shiftId) body.shift_id = payload.shiftId;
      if (payload.notes?.trim()) body.notes = payload.notes.trim();
      const response = await send(
        employeeUrl(base, '/employee/clock/breaks/start'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const replayed = response.headers.get('X-Idempotent-Replay') === 'true';
      const parsed = parseClockActionResult(await readJson<unknown>(response), replayed);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async endBreak(
      linkId: string,
      actionKey: string,
      payload: { shiftId?: string | null; breakId?: string | null; fullyRelieved?: boolean | null; undo?: boolean } = {},
    ): Promise<PhoneClockActionResult> {
      const body: Record<string, unknown> = { action_key: actionKey };
      if (payload.shiftId) body.shift_id = payload.shiftId;
      if (payload.breakId) body.break_id = payload.breakId;
      if (typeof payload.fullyRelieved === 'boolean') body.fully_relieved = payload.fullyRelieved;
      // Undo right after a break start: the server voids the break instead of ending it.
      if (payload.undo) body.undo = true;
      const response = await send(
        employeeUrl(base, '/employee/clock/breaks/end'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const replayed = response.headers.get('X-Idempotent-Replay') === 'true';
      const parsed = parseClockActionResult(await readJson<unknown>(response), replayed);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    /**
     * "I worked during lunch" (W-B): an append-only report on a finished unpaid
     * lunch that puts the shift back in front of a manager. Replaying the same
     * key answers with the first report.
     */
    async reportWorkedLunch(
      linkId: string,
      actionKey: string,
      payload: { breakId: string; note?: string | null },
    ): Promise<ClockLunchReport> {
      const body: Record<string, unknown> = { action_key: actionKey, break_id: payload.breakId };
      if (payload.note?.trim()) body.note = payload.note.trim();
      const response = await send(
        employeeUrl(base, '/employee/clock/breaks/worked_lunch_reports'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const parsed = parseLunchReport(await readJson<unknown>(response));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async recordClockException(
      linkId: string,
      actionKey: string,
      payload: {
        shiftId: string;
        workDate?: string | null;
        relatedShiftId?: string | null;
        exceptionType: ClockExceptionType;
        reason: string;
        evidenceSummary: string;
        workerConsented?: boolean;
        employerConsented?: boolean;
        extraordinaryEmergency?: boolean;
      },
    ): Promise<PhoneClockActionResult> {
      const body: Record<string, unknown> = {
        action_key: actionKey,
        shift_id: payload.shiftId,
        exception_type: payload.exceptionType,
        reason: payload.reason.trim(),
        evidence_summary: payload.evidenceSummary.trim(),
        worker_consented: Boolean(payload.workerConsented),
        employer_consented: Boolean(payload.employerConsented),
        extraordinary_emergency: Boolean(payload.extraordinaryEmergency),
      };
      if (payload.workDate) body.work_date = payload.workDate;
      if (payload.relatedShiftId) body.related_shift_id = payload.relatedShiftId;
      const response = await send(
        employeeUrl(base, '/employee/clock/exceptions'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const replayed = response.headers.get('X-Idempotent-Replay') === 'true';
      const parsed = parseClockActionResult(await readJson<unknown>(response), replayed);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async recoverClockTime(
      linkId: string,
      actionKey: string,
      payload: {
        /** completed_work is the routine "Log completed work" entry; it has no incident source. */
        recoveryKind: ClockRecoveryKind | 'completed_work';
        recoverySource?: ClockRecoverySource | null;
        reason: string;
        shiftId?: string | null;
        clockedInAt?: string | null;
        clockedOutAt: string;
        activeBreakId?: string | null;
        activeBreakEndedAt?: string | null;
        activeBreakFullyRelieved?: boolean | null;
        siteId?: string | null;
        workCategoryId?: string | null;
        assignmentVersion?: number | null;
        breaks?: Array<{
          breakType: ClockBreakType;
          startedAt: string;
          endedAt: string;
          fullyRelieved?: boolean | null;
          notes?: string | null;
        }>;
        exceptions?: Array<{
          exceptionType: ClockExceptionType;
          workDate?: string | null;
          relatedShiftId?: string | null;
          reason: string;
          evidenceSummary: string;
          workerConsented?: boolean;
          employerConsented?: boolean;
          extraordinaryEmergency?: boolean;
        }>;
      },
    ): Promise<PhoneClockActionResult> {
      const body: Record<string, unknown> = {
        action_key: actionKey,
        recovery_kind: payload.recoveryKind,
        reason: payload.reason.trim(),
        clocked_out_at: payload.clockedOutAt,
      };
      if (payload.recoveryKind !== 'completed_work' && payload.recoverySource) body.recovery_source = payload.recoverySource;
      if (payload.shiftId) body.shift_id = payload.shiftId;
      if (payload.clockedInAt) body.clocked_in_at = payload.clockedInAt;
      if (payload.recoveryKind === 'outage_shift' || payload.recoveryKind === 'completed_work') {
        if (payload.siteId) body.site_id = payload.siteId;
        if (payload.workCategoryId) body.work_category_id = payload.workCategoryId;
        if (payload.assignmentVersion !== undefined && payload.assignmentVersion !== null) {
          body.assignment_version = payload.assignmentVersion;
        }
      }
      if (payload.recoveryKind === 'missed_clock_out') {
        if (payload.activeBreakId) body.active_break_id = payload.activeBreakId;
        if (payload.activeBreakEndedAt) body.active_break_ended_at = payload.activeBreakEndedAt;
        if (typeof payload.activeBreakFullyRelieved === 'boolean') {
          body.active_break_fully_relieved = payload.activeBreakFullyRelieved;
        }
      }
      if (payload.breaks && payload.breaks.length > 0) {
        body.breaks = payload.breaks.map((item) => ({
          break_type: item.breakType,
          started_at: item.startedAt,
          ended_at: item.endedAt,
          ...(typeof item.fullyRelieved === 'boolean' ? { fully_relieved: item.fullyRelieved } : {}),
          ...(item.notes?.trim() ? { notes: item.notes.trim() } : {}),
        }));
      }
      if (payload.exceptions && payload.exceptions.length > 0) {
        body.exceptions = payload.exceptions.map((item) => ({
          exception_type: item.exceptionType,
          ...(item.workDate ? { work_date: item.workDate } : {}),
          ...(item.relatedShiftId ? { related_shift_id: item.relatedShiftId } : {}),
          reason: item.reason.trim(),
          evidence_summary: item.evidenceSummary.trim(),
          worker_consented: Boolean(item.workerConsented),
          employer_consented: Boolean(item.employerConsented),
          extraordinary_emergency: Boolean(item.extraordinaryEmergency),
        }));
      }
      const response = await send(
        employeeUrl(base, '/employee/clock/recoveries'),
        { linkId, method: 'POST', body },
        'application/json',
      );
      const replayed = response.headers.get('X-Idempotent-Replay') === 'true';
      const parsed = parseClockActionResult(await readJson<unknown>(response), replayed);
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async schedule(
      linkId: string,
      optionsOrSignal?: AbortSignal | { page?: number; perPage?: number; weekStart?: string },
      maybeSignal?: AbortSignal,
    ): Promise<WorkerScheduleState> {
      const isSignal = optionsOrSignal instanceof AbortSignal;
      const signal = isSignal ? optionsOrSignal : maybeSignal;
      const options = isSignal ? undefined : optionsOrSignal;
      const query = new URLSearchParams();
      if (options?.page && options.page > 0) query.set('page', String(options.page));
      if (options?.perPage && options.perPage > 0) query.set('per_page', String(options.perPage));
      if (options?.weekStart && /^\d{4}-\d{2}-\d{2}$/.test(options.weekStart)) query.set('week_start', options.weekStart);
      const suffix = query.toString() ? `?${query.toString()}` : '';
      const parsed = parseWorkerScheduleState(await request<unknown>(`/employee/schedule${suffix}`, { linkId, signal }));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async leaveRequests(linkId: string, signal?: AbortSignal): Promise<WorkerLeaveState> {
      const parsed = parseWorkerLeaveState(await request<unknown>('/employee/leave_requests', { linkId, signal }));
      if (!parsed) throw new EmployeeApiError('server');
      return parsed;
    },
    async requestLeave(linkId: string, input: LeaveRequestInput): Promise<WorkerLeaveRequest> {
      const body: Record<string, unknown> = {
        leave_type: input.leaveType,
        start_date: input.startDate,
        end_date: input.endDate,
        partial_day: input.partialDay,
      };
      if (input.leaveType === 'other') body.other_description = input.otherDescription.trim();
      if (input.note.trim()) body.note = input.note.trim();
      if (input.partialDay) {
        body.start_time_minutes = input.startTimeMinutes;
        body.end_time_minutes = input.endTimeMinutes;
      }
      return leaveResult(await request<unknown>('/employee/leave_requests', { linkId, method: 'POST', body }));
    },
    async cancelLeave(linkId: string, requestId: string, expectedVersion: number): Promise<WorkerLeaveRequest> {
      return leaveResult(await request<unknown>('/employee/leave_requests/cancel', {
        linkId, method: 'POST', body: { id: pathId(requestId), expected_version: expectedVersion },
      }));
    },
    async undoCancelLeave(linkId: string, requestId: string, expectedVersion: number): Promise<WorkerLeaveRequest> {
      return leaveResult(await request<unknown>('/employee/leave_requests/undo_cancel', {
        linkId, method: 'POST', body: { id: pathId(requestId), expected_version: expectedVersion },
      }));
    },
    async startW2GuAccessProof(linkId: string): Promise<W2GuAccessProofChallenge> {
      const challenge = parseW2GuAccessProof(await request<unknown>('/employee/delivery_consents/w2gu_access_proof/pdf', { linkId, method: 'POST' }));
      if (!challenge) throw new EmployeeApiError('server');
      return challenge;
    },
    async giveDeliveryConsent(
      linkId: string,
      payload: {
        kind: DeliveryConsentKind;
        disclosureVersion: string;
        disclosureDigest: string;
        accessProofToken?: string;
        accessProofCode?: string;
      },
    ): Promise<DeliveryConsentsState> {
      const body: Record<string, unknown> = {
        kind: payload.kind,
        acknowledged: true,
        disclosure_version: payload.disclosureVersion,
        disclosure_digest: payload.disclosureDigest,
      };
      if (payload.accessProofToken) body.access_proof_token = payload.accessProofToken;
      if (payload.accessProofCode) body.access_proof_code = payload.accessProofCode.trim();
      return parseDeliveryConsents(await request<unknown>('/employee/delivery_consents', { linkId, method: 'POST', body, stepUp: true }));
    },
    async withdrawDeliveryConsent(linkId: string, kind: DeliveryConsentKind): Promise<DeliveryConsentsState> {
      return parseDeliveryConsents(await request<unknown>('/employee/delivery_consents/withdraw', { linkId, method: 'POST', body: { kind } }));
    },
    /** Records "keep paper" as the answer; delivery doesn't change. */
    /** Agree to the Terms and Privacy Notice now in effect. A 409 terms_updated means a newer version took effect. */
    async acceptTerms(linkId: string, termsVersion: string): Promise<void> {
      await request<unknown>('/employee/terms_acceptance', { linkId, method: 'POST', body: { terms_version: termsVersion } });
    },
    async keepPaperDelivery(linkId: string, kind: DeliveryConsentKind): Promise<DeliveryConsentsState> {
      return parseDeliveryConsents(await request<unknown>('/employee/delivery_consents/keep_paper', { linkId, method: 'POST', body: { kind } }));
    },
    /**
     * Sign-up, before any session: the invite check and the email (or phone)
     * in one call. `sign_up` opens Clerk's sign-up; `sign_in` means this email
     * or phone can't start a new account here (it may already have one);
     * `sign_in_phone` means sign in with a text code to finish.
     */
    async activate(
      check: IdentityCheck,
      account: { email: string; useForNotices: boolean; termsVersion: string | null } | { phone: string; password: string; termsVersion: string | null },
      pageOrigin: string,
    ): Promise<ActivationOutcome> {
      const body = {
        ...identityBody(check),
        // A phone sign-up sends the phone instead of the email (`sign_in_phone`).
        // A phone sign-up's password goes to Clerk only; Payroll never keeps it.
        ...('phone' in account ? { phone: account.phone.trim(), password: account.password } : { email: account.email.trim(), use_for_notices: account.useForNotices }),
        ...(account.termsVersion ? { terms_version: account.termsVersion } : {}),
      };
      const outcome = parseActivation(await request<unknown>('/employee/activation', { method: 'POST', body, anonymous: true }), pageOrigin);
      if (!outcome) throw new EmployeeApiError('server');
      return outcome;
    },
    /** A phone sign-in's first step, before any session: a one-use Clerk ticket, which then needs the texted code. */
    async startPhoneSignIn(phone: string, password: string, deviceToken: string | null): Promise<{ ticket: string }> {
      const body = record(await request<unknown>('/employee/phone_sign_in', {
        method: 'POST', body: { phone, password, ...(deviceToken ? { device_token: deviceToken } : {}) }, anonymous: true,
      }));
      if (typeof body?.ticket !== 'string' || !body.ticket) throw new EmployeeApiError('server');
      return { ticket: body.ticket };
    },
    /** Whether any employer offers phone sign-in; asked only on the shared address. */
    async phoneSignInAvailable(signal?: AbortSignal): Promise<boolean> {
      return record(await request<unknown>('/employee/phone_sign_in', { anonymous: true, signal }))?.available === true;
    },
    /** Adds employee access to the login the person is signed in with. Behind step-up. */
    async claimLink(check: IdentityCheck, termsVersion: string | null): Promise<EmployeeLink | null> {
      const body = { ...identityBody(check), ...(termsVersion ? { terms_version: termsVersion } : {}) };
      return parseLinks([record(await request<unknown>('/employee/links/claim', { method: 'POST', body, stepUp: true }))?.link])[0] ?? null;
    },
    /** A rehired employee's login, turned off when their last job ended, opened again for the new invite. Behind step-up. */
    async reactivate(check: IdentityCheck, termsVersion: string | null): Promise<EmployeeLink | null> {
      const body = { ...identityBody(check), ...(termsVersion ? { terms_version: termsVersion } : {}) };
      return parseLinks([record(await request<unknown>('/employee/links/reactivate', { method: 'POST', body, stepUp: true }))?.link])[0] ?? null;
    },
    /** After Clerk sign-up: /auth/me runs the invitation bind (M4-2 step 3). */
    async bindAccount(): Promise<void> {
      const me = record(await readJson<unknown>(await send(authMeUrl(base), {}, 'application/json')));
      // /auth/me answers 200 without binding while the session still needs
      // its second step (AuthController#render_mfa_required), so set it up first.
      if (me?.mfa_required === true && me.mfa_verified === false) {
        throw new EmployeeApiError(me.code === 'mfa_required' ? 'mfa_required' : 'mfa_enrollment_required', 403);
      }
    },
  };
}

export type EmployeeApi = ReturnType<typeof createEmployeeApi>;

export type WorkSummaryFormat = 'csv' | 'pdf';

/** What the signed-in shell shows when it can't open the employee's pay. */
export type EmployeeProblem = 'unavailable' | 'unlinked' | 'ended' | 'signed_out' | 'rate_limited' | 'offline' | 'network' | 'error' | 'mfa_setup' | 'mfa_required' | 'employee_app_unavailable';

/**
 * A failed link check means "isn't available" during setup and "access ended"
 * after the link has already opened. A resource failure stays on its screen.
 */
export function problemFor(error: unknown, { opened }: { opened: boolean }): EmployeeProblem {
  if (!(error instanceof EmployeeApiError)) return 'error';
  switch (error.kind) {
    case 'not_found': return opened ? 'ended' : 'unavailable';
    case 'unauthorized': return 'signed_out';
    case 'mfa_enrollment_required': return 'mfa_setup';
    case 'mfa_required': return 'mfa_required';
    case 'employee_app_unavailable': return 'employee_app_unavailable';
    case 'rate_limited': return 'rate_limited';
    case 'offline': return 'offline';
    case 'network': return 'network';
    default: return 'error';
  }
}

/**
 * The links this person can open here. On a client subdomain (`tenantSlug`)
 * only that client's links count, even if the API returns others, and with
 * none the signed-in login is "unlinked" here: it never opens another
 * company's pay under this company's branding. Former links stay usable until
 * their access date passes.
 */
export function usableLinks(links: EmployeeLink[], today: string, tenantSlug: string | null): EmployeeLink[] | EmployeeProblem {
  const here = tenantSlug ? links.filter((link) => link.subdomainSlug === tenantSlug) : links;
  if (here.length === 0) return 'unlinked';
  const usable = here.filter((link) => link.status !== 'former' || !link.formerAccessUntil || link.formerAccessUntil >= today);
  if (usable.length === 0) return 'ended';
  // Current jobs first, then former ones.
  return [...usable].sort((a, b) => Number(a.status === 'former') - Number(b.status === 'former'));
}

/**
 * Picks the link to open, or 'choose' when the person has more than one
 * employer on a shared host and should pick (the employer picker). A client
 * subdomain never shows the picker: it opens that client's link.
 */
export function chooseLink(links: EmployeeLink[], today: string, tenantSlug: string | null, chosenId: string | null = null): EmployeeLink | EmployeeProblem | 'choose' {
  const usable = usableLinks(links, today, tenantSlug);
  if (typeof usable === 'string') return usable;
  const chosen = chosenId ? usable.find((link) => link.id === chosenId) : undefined;
  if (chosen) return chosen;
  if (!tenantSlug && usable.length > 1) return 'choose';
  return usable[0];
}

/** The employer's active timekeeping cutoff notice (#879). Dates only. */
export interface PhoneCutoffNotice {
  noticeId: string;
  stage: '48h' | '24h' | '4h' | 'locked';
  cutoffAt: string;
  timeZone: string;
  period: { startDate: string; endDate: string };
  acknowledged: boolean;
}

/** The worker's own finished shifts in the open pay period that nobody has approved yet (W-D). */
export interface PhoneWaitingForApproval {
  count: number;
  cutoffAt: string;
  cutoffPassed: boolean;
  timeZone: string;
  period: { startDate: string; endDate: string };
}

export interface PhoneCutoffState {
  notice: PhoneCutoffNotice | null;
  waitingForApproval: PhoneWaitingForApproval | null;
}

export function parseWaitingForApproval(raw: unknown): PhoneWaitingForApproval | null {
  if (!raw || typeof raw !== 'object') return null;
  const value = raw as Record<string, unknown>;
  const period = value.period && typeof value.period === 'object' ? value.period as Record<string, unknown> : null;
  if (typeof value.count !== 'number' || !Number.isInteger(value.count) || value.count < 0) return null;
  if (typeof value.cutoff_at !== 'string' || typeof value.time_zone !== 'string') return null;
  if (!period || typeof period.start_date !== 'string' || typeof period.end_date !== 'string') return null;
  return {
    count: value.count,
    cutoffAt: value.cutoff_at,
    cutoffPassed: value.cutoff_passed === true,
    timeZone: value.time_zone,
    period: { startDate: period.start_date, endDate: period.end_date },
  };
}

export function parseCutoffNotice(raw: unknown): PhoneCutoffNotice | null {
  if (!raw || typeof raw !== 'object') return null;
  const value = raw as Record<string, unknown>;
  const period = value.period && typeof value.period === 'object' ? value.period as Record<string, unknown> : null;
  if (typeof value.notice_id !== 'string' || typeof value.cutoff_at !== 'string' || typeof value.time_zone !== 'string') return null;
  if (value.stage !== '48h' && value.stage !== '24h' && value.stage !== '4h' && value.stage !== 'locked') return null;
  if (!period || typeof period.start_date !== 'string' || typeof period.end_date !== 'string') return null;
  return {
    noticeId: value.notice_id,
    stage: value.stage,
    cutoffAt: value.cutoff_at,
    timeZone: value.time_zone,
    period: { startDate: period.start_date, endDate: period.end_date },
    acknowledged: value.acknowledged === true,
  };
}
