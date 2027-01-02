const fieldNames: Record<string, string> = {
  effective_on: 'First pay date',
  plan_source_reference: 'Plan document or administrator reference',
  prior_year_fica_wages: 'Prior-year Social Security wages',
  prior_year_wage_source: 'Employer wage evidence reference',
  historical_retirement_review: 'Historical contribution review',
  source_reference: 'Evidence reference',
  reason: 'Review note',
  lock_version: 'Record version',
  received_on: 'Received date',
  w4_signed_on: 'Signed date',
  w4_original_holder: 'Signed original location',
  w4_original_location: 'Original storage note',
  exempt_tax_year: 'Exempt tax year',
  w4_corrects_election_id: 'Corrected W-4 election',
};

export function errorFieldLabel(field: string): string {
  return fieldNames[field] || field.replaceAll('_', ' ');
}

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? value as Record<string, unknown> : {};
}

function messages(value: unknown): string[] {
  if (typeof value === 'string') return value.trim() ? [value.trim()] : [];
  if (Array.isArray(value)) return value.flatMap(messages);
  if (value === null || typeof value !== 'object') return [];
  const entry = record(value);
  return messages(entry.error ?? entry.message);
}

/** Preserve the server's explanation and validation details in every API path. */
// "9:42 PM" for a Retry-After delay, so a 429 can say when to try again.
export function retryTimeLabel(retryAfterSeconds: number, now: Date = new Date()): string {
  return new Date(now.getTime() + retryAfterSeconds * 1000).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' });
}

export function apiErrorMessage(
  data: unknown,
  status: number,
  options: { readOnly?: boolean; retryAfterSeconds?: number; now?: Date } = {},
): string {
  const payload = record(data);
  if (status === 403 && payload.code === 'self_lifecycle_forbidden') {
    return 'Ask another manager or Cornerstone to make this change to your employee record.';
  }
  if (status === 403 && payload.code === 'client_lifecycle_disabled') {
    return 'Cornerstone handles this change for your company.';
  }
  const primary = messages(payload.error);
  const errors = Array.isArray(payload.errors) ? messages(payload.errors) : [];
  const fields = { ...record(payload.errors), ...record(payload.details) };
  const details = Object.entries(fields).flatMap(([field, value]) => {
    if (!Array.isArray(value)) return [];
    // Row errors arrive as objects ({ error: "Name: what to fix" }); keep their text.
    // Apply row errors: { name, error }. Lead with the employee unless the text already does.
    if (field === 'row_errors') return value.flatMap((item) => {
      const entry = record(item);
      const name = typeof entry.name === 'string' ? entry.name.trim() : '';
      return messages(entry.error ?? entry.message).map((text) => (name && !text.startsWith(name) ? `${name}: ${text}` : text));
    });
    if (!value.every((item) => typeof item === 'string')) return [];
    return value.map((message) => field === 'base' ? message : `${errorFieldLabel(field)}: ${message}`);
  });
  const explanations = [...new Set([...primary, ...errors, ...details])];
  const fallback: Record<number, string> = {
    400: 'The request could not be accepted. Check the entered values and try again.',
    401: 'Your session could not be authenticated. Sign in again, then retry.',
    403: 'You do not have permission for this action. Ask an administrator to check your access.',
    404: 'This record could not be found. Refresh the list and open it again.',
    409: 'This record has changed. Reload it and review the latest values before trying again.',
    413: 'This file is too large. Choose a smaller file and upload it again.',
    422: 'Some values could not be accepted. Check the form and try again.',
    429: 'Too many requests were sent. Wait a moment and try again.',
  };
  // When the server says how long to wait, say it once as a time instead of "wait a moment".
  const retryAt = status === 429 && options.retryAfterSeconds && options.retryAfterSeconds > 0
    ? `Try again after ${retryTimeLabel(options.retryAfterSeconds, options.now)}.`
    : null;
  if (retryAt) {
    const base = explanations.length ? explanations.join('; ') : 'Too many requests were sent.';
    return `${base} ${retryAt}`;
  }
  if (!explanations.length) return fallback[status] || (status >= 500
    ? (options.readOnly
      ? 'The server could not prepare this download. Nothing was changed. Try again; if it keeps failing, contact support with the page and action.'
      : 'The server could not complete this request. Check whether your changes were saved before retrying. If it keeps failing, contact support with the page and action.')
    : `The request could not be completed (HTTP ${status}). Refresh the page and try again.`);
  const message = explanations.join('; ');
  if (status === 403 && isMfaRequiredCode(payload.code)) return message;
  if (status === 403 && payload.code === 'contained_company_restricted') return message;
  if (status === 409 && payload.code === 'sign_up_accepted') return message;
  // Changed employee time (p2.10) and non-stale shift-review refusals carry their own
  // explanation; a reload would only show the same refusal again.
  if (
    status === 409
    && typeof payload.code === 'string'
    && (SOURCE_TIME_CODES.has(payload.code) || NON_STALE_REVIEW_CONFLICT_CODES.has(payload.code))
  ) {
    return message;
  }
  // These outcomes have a definite recovery step regardless of the endpoint.
  const recovery: Record<number, string> = {
    401: 'Sign in again, then retry.',
    403: 'Ask an administrator to check your access.',
    409: 'Reload the record and review the latest values before trying again.',
    429: 'Wait a moment before trying again.',
  };
  return recovery[status] && !message.toLowerCase().includes(recovery[status].toLowerCase())
    ? `${message} ${recovery[status]}` : message;
}

// ========================================
// API Client for Cornerstone Payroll
// ========================================

import type { ConnectorHealth } from '@/lib/connector-health';
import { WRITE_MAINTENANCE_EVENT } from './write-maintenance';
import { isPayrollReleaseRefusal, notifyPayrollSourceFreshness } from '@/lib/payroll-source-freshness-event';
import { requestHoursSourceChoice, type HoursSourceChoice, type HoursSourceConflict } from './hours-source-choice';
import { requestWorksheetDraftConfirmation, type WorksheetDraftOverlapRow, type WorksheetDraftState } from './worksheet-draft-prompt';

export const MFA_REQUIRED_EVENT = 'payroll:mfa-required';
const SOURCE_TIME_CODES = new Set([
  'payroll_time_changed', 'payroll_source_changed', 'payroll_source_unsealed', 'payroll_revision_changed',
  // Apply Payroll time (p2.11) refusals carry their own next step.
  'stale_manifest', 'already_on_another_run', 'projection_pending', 'payroll_approved', 'payroll_committed',
  'payroll_time_stale', 'payroll_time_not_authorized',
  // W-F codes exclusive to the new flow carry their own next step.
  'payroll_source_unconfirmed', 'payroll_source_missing_seal',
  'payroll_time_already_confirmed', 'payroll_source_time_after_approval',
]);
const NON_STALE_REVIEW_CONFLICT_CODES = new Set([
  'overlapping_shift', 'period_locked', 'shift_not_completed', 'self_review_forbidden',
  'uncorrected_auto_closure', 'unsettled_long_break', 'shift_not_pending', 'bulk_review_refused',
  // Starting a tax return: nothing was saved, or it already is. There is no record to reload.
  'tax_client_exists', 'start_already_saved',
]);
export const MFA_REQUIRED_CODES = new Set(['mfa_required', 'mfa_enrollment_required']);

export function isMfaRequiredCode(code: unknown): code is 'mfa_required' | 'mfa_enrollment_required' {
  return typeof code === 'string' && MFA_REQUIRED_CODES.has(code);
}

import { SUPPORT_HEADER, supportToken } from '@/support/grant';
import { practicePass, watchPracticeResponse } from '@/support/practice';
import { currentReadGeneration, invalidateReads, isReadRequest, trackedFetch, writeInFlight } from '@/lib/tracked-fetch';
import type { AuthEntitlements } from './platform-entitlements';
import type { W4EditionOption } from './w4-paper-entry';
import type { SendPost } from '@/lib/useStepUpPost';
import { currentFilePurpose, rememberFile, type FilePurpose } from '@/lib/file-purpose';

const API_BASE_URL = import.meta.env.VITE_API_URL || 'http://localhost:3000/api/v1';

export function resolveApiUrl(baseUrl: string, endpoint: string, origin = globalThis.location?.origin || 'http://localhost'): URL {
  return new URL(`${baseUrl}${endpoint}`, origin);
}

export type ConfirmHighHours = (question: { employeeId: number; name: string; message: string }) => Promise<boolean>;

interface RequestOptions extends RequestInit {
  confirmHighHours?: ConfirmHighHours;
  authToken?: string | null;
  /** This request's financial book, in place of the active one (for a screen that bills from a book it chose itself). */
  financeBookId?: number;
  params?: Record<string, string | number | boolean | undefined>;
  companyId?: number | null;
  notifyMaintenance?: boolean;
  /** False for a read whose refusal another request reports (the sign-in client list beside /auth/me). */
  notifyMfa?: boolean;
}

export interface TenantBranding {
  name: string;
  logo_url: string | null;
  primary_color: string | null;
  accent_color: string | null;
}

export interface BlobDownload {
  blob: Blob;
  filename?: string;
  generatedCount?: number;
  skippedCount?: number;
}

export function parseContentDispositionFilename(header: string | null): string | undefined {
  if (!header) return undefined;
  // RFC 5987: filename*=UTF-8''encoded_name
  const rfc5987 = header.match(/filename\*\s*=\s*(?:UTF-8|utf-8)''(.+?)(?:;|$)/i);
  if (rfc5987) return decodeURIComponent(rfc5987[1].trim());
  // Standard: filename="name" or filename=name
  const standard = header.match(/filename\s*=\s*"?([^";\n]+)"?/i);
  if (standard) return standard[1].trim();
  return undefined;
}

const isReadOnlyRequest = isReadRequest;

// Imports and item edits that overlap saved draft edits, and deleting a run
// that has them, prompt and retry. Other draft conflicts go to the caller.
function worksheetDraftPromptCode(payload: Record<string, unknown>, method?: string): boolean {
  return payload.code === 'worksheet_draft_overlap'
    || (payload.code === 'worksheet_draft_pending' && (method || '').toUpperCase() === 'DELETE');
}

// A prefetched read is handed to the first identical read that follows within
// this window. Each round trip to the API costs 100-200 ms from Guam, so a
// screen that knows what it will ask for next can ask at the same time.
export const PREFETCH_TTL_MS = 10_000;
interface PrefetchedRead { promise: Promise<unknown>; expiresAt: number; generation: number }
const prefetchedReads = new Map<string, PrefetchedRead>();

// What a skipped prefetch or a forget hands back: it never settles, so it never
// rejects, and a wrapper that chains .then (authApi.me does) never runs on a
// made-up answer.
function unanswered<T>(): Promise<T> {
  return new Promise<T>(() => {});
}

function servable(entry: PrefetchedRead, now = Date.now()): boolean {
  return entry.generation === currentReadGeneration() && entry.expiresAt > now;
}

/** Forgets every prefetched read: identity, scope or permissions changed. */
function forgetPrefetchedReads(): void {
  invalidateReads();
  prefetchedReads.clear();
}

// A step-up prompt means the server now wants more proof; nothing read before it is reused.
globalThis.window?.addEventListener?.(MFA_REQUIRED_EVENT, forgetPrefetchedReads);

// The selected company is the staff member's own, shared with their other tabs.
// A support view or practice tab neither reads it nor changes it.
const ownCompanyOnly = Boolean(supportToken || practicePass);

// A support view's or practice tab's credential goes only to the API.
function requireApiAddress(input: RequestInfo | URL, unavailable: string): void {
  const base = new URL(API_BASE_URL, globalThis.location.origin);
  const url = new URL(input instanceof Request ? input.url : String(input), base.origin);
  if (url.origin !== base.origin || !url.pathname.startsWith(base.pathname.replace(/\/$/, '') + '/')) {
    throw new ApiError(unavailable, 403);
  }
}

/** `trackedFetch` that refuses writes in a support view and turns a lost connection into an ApiError saying what to check. */
export async function fetchWithFeedback(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
  if (supportToken) {
    if (!isReadOnlyRequest(init)) throw new ApiError('This support session is view only.', 403);

    requireApiAddress(input, 'This request is unavailable in a support view.');
    const headers = new Headers(init?.headers);
    headers.set(SUPPORT_HEADER, supportToken);
    init = { ...init, headers, cache: 'no-store', redirect: 'error' };
  } else if (practicePass) {
    requireApiAddress(input, 'This request is unavailable while you’re practicing.');
    init = { ...init, cache: 'no-store', credentials: 'omit', redirect: 'error' };
  }
  try {
    const response = await trackedFetch(input, init);
    watchPracticeResponse(response);
    return response;
  } catch (error) {
    if (error instanceof Error && error.name === 'AbortError') throw error;
    // A read or download changes nothing, so don't ask the user to check for saved changes.
    throw new ApiError(
      isReadOnlyRequest(init)
        ? 'The server could not be reached. Check your internet connection and try again.'
        : 'The connection was interrupted. Check your internet connection and whether your changes were saved before trying again.',
      0,
    );
  }
}

export async function readApiError(response: Response, options?: { readOnly?: boolean; notifyMaintenance?: boolean; notifyMfa?: boolean }): Promise<ApiError> {
  const data: unknown = await response.json().catch(() => ({}));
  const payload = record(data);
  const headerSeconds = Number(response.headers.get('Retry-After'));
  const payloadSeconds = Number(payload.retry_after_seconds);
  const retryAfterSeconds = [headerSeconds, payloadSeconds].find((value) => Number.isSafeInteger(value) && value > 0);
  const message = apiErrorMessage(data, response.status, { ...options, retryAfterSeconds });
  const error = new ApiError(message, response.status, payload.details as ApiError['details'], data);
  if (response.status === 403 && isMfaRequiredCode(payload.code)) {
    forgetPrefetchedReads();
    // A silent read leaves the second-step prompt to the request that reports it.
    if (options?.notifyMfa !== false) globalThis.window?.dispatchEvent(new CustomEvent(MFA_REQUIRED_EVENT, { detail: { code: payload.code, message } }));
  }
  if (isPayrollReleaseRefusal(response.url, response.status)) notifyPayrollSourceFreshness();
  if (error.isWriteMaintenance) {
    const seconds = Number(response.headers.get('Retry-After'));
    error.retryAfterMs = Number.isSafeInteger(seconds) && seconds > 0 ? seconds * 1000 : 60_000;
    if (options?.notifyMaintenance !== false) {
      globalThis.window?.dispatchEvent(new CustomEvent(WRITE_MAINTENANCE_EVENT, { detail: message }));
    }
  }

  return error;
}

function withPurpose(params: RequestOptions['params'], purpose: FilePurpose | undefined): RequestOptions['params'] {
  return purpose ? { ...params, purpose } : params;
}

class ApiClient {
  private baseUrl: string;
  private authToken: string | null = null;
  private authTokenProvider: (() => Promise<string | null>) | null = null;
  private activeCompanyId: number | null = null;
  private activeOrganizationId: number | null = null;
  private activeFinanceBookId: number | null = null;
  private userId: number | null = null;
  private clientPortal = false;
  private prefetchDepth = 0;
  private forgetDepth = 0;

  constructor(baseUrl: string) {
    this.baseUrl = baseUrl;
  }

  setAuthToken(token: string | null) {
    if (token !== this.authToken) forgetPrefetchedReads();
    this.authToken = token;
  }

  /** The signed-in user /auth/me last answered with; part of every prefetch key. */
  setUserId(userId: number | null, clientPortal = false) {
    if (userId !== this.userId || clientPortal !== this.clientPortal) forgetPrefetchedReads();
    this.clientPortal = clientPortal;
    this.userId = userId;
  }

  get isClientPortal() {
    return this.clientPortal;
  }

  /**
   * Starts the GET reads that `reads` makes without waiting for them. The next
   * identical GET (same user, URL, client and finance scope) within
   * PREFETCH_TTL_MS receives that response once; any later read asks the
   * server again. A prefetched read is never served once a write has started
   * after it (see tracked-fetch.ts), and a failed one is dropped so the screen
   * asks again. While a write is in flight nothing is sent: the read inside
   * `reads` gets a promise that never settles, and the screen's own read
   * goes to the server.
   */
  prefetch(reads: () => unknown): void {
    this.prefetchDepth += 1;
    try {
      const pending = reads();
      if (pending instanceof Promise) pending.catch(() => {});
    } catch {
      // A prefetch is only a head start; the screen's own read reports errors.
    } finally {
      this.prefetchDepth -= 1;
    }
  }

  /**
   * Drops the prefetched reads that `reads` names without sending anything,
   * for a screen that learns a panel won't mount after all. Each read inside
   * gets a promise that never settles: it never rejects, and wrappers that
   * chain on it never run.
   */
  forgetPrefetch(reads: () => unknown): void {
    this.forgetDepth += 1;
    try {
      reads();
    } catch {
      // Nothing to drop.
    } finally {
      this.forgetDepth -= 1;
    }
  }

  private prefetchKey(endpoint: string, params: Record<string, string | number | boolean | undefined> | undefined, options: Pick<RequestOptions, 'companyId' | 'signal' | 'authToken' | 'financeBookId'>): string | null {
    if (options.signal || options.authToken !== undefined || options.financeBookId !== undefined) return null;
    const companyId = options.companyId === undefined ? this.activeCompanyId : options.companyId;
    return JSON.stringify([this.userId, supportToken, companyId, this.financeHeaders(endpoint), this.buildUrl(endpoint, params)]);
  }

  private takePrefetched<T>(key: string): Promise<T> | null {
    const entry = prefetchedReads.get(key);
    if (!entry) return null;
    prefetchedReads.delete(key);
    return servable(entry) ? entry.promise as Promise<T> : null;
  }

  private startPrefetch<T>(key: string, read: () => Promise<T>): Promise<T> {
    const existing = prefetchedReads.get(key);
    if (existing && servable(existing)) return existing.promise as Promise<T>;
    // A write in flight could change what this read returns: send nothing; the screen asks after it.
    if (writeInFlight()) return unanswered<T>();
    const promise = read();
    const now = Date.now();
    for (const [staleKey, stale] of prefetchedReads) if (!servable(stale, now)) prefetchedReads.delete(staleKey);
    const entry: PrefetchedRead = { promise, expiresAt: now + PREFETCH_TTL_MS, generation: currentReadGeneration() };
    prefetchedReads.set(key, entry);
    promise.catch(() => {
      if (prefetchedReads.get(key) === entry) prefetchedReads.delete(key);
    });
    return promise;
  }

  setAuthTokenProvider(provider: (() => Promise<string | null>) | null) {
    this.authTokenProvider = provider;
  }

  setActiveCompanyId(companyId: number | null) {
    if (companyId !== this.activeCompanyId) forgetPrefetchedReads();
    this.activeCompanyId = companyId;
  }

  getActiveCompanyId(): number | null {
    return this.activeCompanyId;
  }

  setActiveOrganizationId(organizationId: number | null) {
    if (this.activeOrganizationId !== organizationId) {
      this.activeFinanceBookId = null;
      forgetPrefetchedReads();
    }
    this.activeOrganizationId = organizationId;
  }

  setActiveFinanceBookId(financeBookId: number | null) {
    if (financeBookId !== this.activeFinanceBookId) forgetPrefetchedReads();
    this.activeFinanceBookId = financeBookId;
  }

  private financeHeaders(endpoint: string, financeBookId?: number): Record<string, string> {
    // Client profitability, admin release notes and Tax Practice are
    // organization-wide without a finance-book header, so they get only the
    // selected organization.
    if (/^(\/admin\/(client_profitability|release_notes)|\/tax_practice)(\/|$)/.test(endpoint)) {
      return this.activeOrganizationId ? { 'X-Organization-Id': String(this.activeOrganizationId) } : {};
    }
    if (!/^\/admin\/(invoice|expense|finance_)/.test(endpoint)) return {};
    return {
      ...(this.activeOrganizationId ? { 'X-Organization-Id': String(this.activeOrganizationId) } : {}),
      ...((financeBookId ?? this.activeFinanceBookId) ? { 'X-Finance-Book-Id': String(financeBookId ?? this.activeFinanceBookId) } : {}),
    };
  }

  getAuthToken(): string | null {
    return this.authToken;
  }

  async getResolvedAuthToken(): Promise<string | null> {
    return this.resolveAuthToken();
  }

  private async resolveAuthToken(): Promise<string | null> {
    if (!this.authTokenProvider) return this.authToken;

    try {
      const freshToken = await this.authTokenProvider();
      if (freshToken) {
        this.setAuthToken(freshToken);
      }
      return freshToken || this.authToken;
    } catch {
      return this.authToken;
    }
  }

  private buildUrl(endpoint: string, params?: Record<string, string | number | boolean | undefined>): string {
    const url = resolveApiUrl(this.baseUrl, endpoint);
    if (params) {
      Object.entries(params).forEach(([key, value]) => {
        if (value !== undefined) {
          url.searchParams.append(key, String(value));
        }
      });
    }
    return url.toString();
  }

  private async request<T>(endpoint: string, options: RequestOptions = {}): Promise<T> {
    const { params, companyId, notifyMaintenance, notifyMfa, authToken, financeBookId, confirmHighHours, ...fetchOptions } = options;
    const activeCompanyAtRequest = this.activeCompanyId;
    const initiatingCompanyId = companyId === undefined ? activeCompanyAtRequest : companyId;
    const financeHeaders = this.financeHeaders(endpoint, financeBookId);
    const url = this.buildUrl(endpoint, params);

    const headers: HeadersInit = {
      'Content-Type': 'application/json',
      ...options.headers,
      ...financeHeaders,
    };

    const token = authToken === undefined ? await this.resolveAuthToken() : authToken;
    if (token) {
      (headers as Record<string, string>)['Authorization'] = `Bearer ${token}`;
    }

    if (initiatingCompanyId) {
      (headers as Record<string, string>)['X-Company-Id'] = String(initiatingCompanyId);
    }

    const send = (body: RequestInit['body']) => fetchWithFeedback(url, {
      cache: 'no-store',
      ...fetchOptions,
      body,
      headers,
    });
    let response = await send(fetchOptions.body);
    const choices: Record<string, { token: string; choice: HoursSourceChoice }> = {};
    // Answers collected from prompts, resent with every retry of this request.
    const confirmations: Record<string, unknown> = {};
    const highHoursConfirmations: Record<string, unknown> = {};
    let worksheetDraftConfirmed = false;
    const resend = () => send(JSON.stringify({ ...JSON.parse(typeof fetchOptions.body === 'string' ? fetchOptions.body : '{}'), ...confirmations,
      ...(Object.keys(highHoursConfirmations).length ? { high_hours_confirmations: highHoursConfirmations } : {}),
      ...(Object.keys(choices).length ? { hours_source_choices: choices } : {}) }));
    while ((response.status === 409 || (response.status === 422 && confirmHighHours)) && (fetchOptions.body == null || typeof fetchOptions.body === 'string') && !isReadOnlyRequest(fetchOptions)) {
      const payload = record(await response.clone().json().catch(() => null));
      if (payload.code === 'high_hours_confirmation_required' && confirmHighHours) {
        const question = record(payload.high_hours_question);
        const { employee_id: employeeId, name, message, hours } = question;
        if (typeof employeeId !== 'number' || typeof name !== 'string' || typeof message !== 'string' || !hours
          || JSON.stringify(highHoursConfirmations[String(employeeId)]) === JSON.stringify(hours)) break;
        const confirmed = this.activeCompanyId === activeCompanyAtRequest && await confirmHighHours({ employeeId, name, message });
        if (!confirmed || this.activeCompanyId !== activeCompanyAtRequest) {
          throw new ApiError('Kept your entries. You can check the hours and try again.', 422, undefined, { code: 'high_hours_canceled' });
        }
        highHoursConfirmations[String(employeeId)] = hours;
      } else if (payload.code === 'hours_source_conflict') {
        const conflict = payload.hours_source_conflict as HoursSourceConflict;
        const choice = await (this.activeCompanyId === activeCompanyAtRequest ? requestHoursSourceChoice(conflict) : null);
        if (!choice || this.activeCompanyId !== activeCompanyAtRequest) throw new ApiError('Hours source selection canceled.', 409, undefined, { code: 'hours_source_canceled' });
        choices[conflict.employee_id] = { token: conflict.token, choice };
      } else if (worksheetDraftPromptCode(payload, fetchOptions.method) && !worksheetDraftConfirmed) {
        // B-06: confirm against the draft version the operator was shown.
        const state = payload as unknown as WorksheetDraftState;
        const confirmed = this.activeCompanyId === activeCompanyAtRequest && await requestWorksheetDraftConfirmation(payload.code === 'worksheet_draft_overlap'
          ? { ...state, kind: 'overlap', error: String(payload.error ?? ''), overlapping: (payload.overlapping as WorksheetDraftOverlapRow[]) ?? [] }
          : { ...state, kind: 'delete_run', error: String(payload.error ?? '') });
        if (!confirmed || this.activeCompanyId !== activeCompanyAtRequest) throw new ApiError('Kept the saved worksheet draft. Nothing was changed.', 409);
        worksheetDraftConfirmed = true;
        Object.assign(confirmations, payload.code === 'worksheet_draft_overlap' ? { confirm_worksheet_draft_overlap: true } : {},
          payload.code === 'worksheet_draft_overlap' ? { expected_draft_lock_version: state.current_lock_version } : { expected_lock_version: state.current_lock_version },
          { expected_worksheet_revision: state.current_worksheet_revision });
      } else {
        break;
      }
      response = await resend();
    }

    if (!response.ok) throw await readApiError(response, { notifyMaintenance, notifyMfa });

    // Handle 204 No Content
    if (response.status === 204) {
      return undefined as T;
    }

    return response.json();
  }

  async getTenantBranding(host: string, signal?: AbortSignal): Promise<TenantBranding | null> {
    const response = await fetchWithFeedback(this.buildUrl('/public/tenant_branding', { host }), {
      credentials: 'omit',
      cache: 'no-store',
      signal,
    });
    if (response.status === 404) return null;
    if (!response.ok) throw await readApiError(response, { readOnly: true, notifyMaintenance: false });

    return response.json();
  }

  /**
   * A branded Tax Client Portal host's firm name (#990), or null when the host
   * isn't an open portal. A simple GET with no token, cookies or Content-Type,
   * so it needs no CORS preflight and a closed host reads its 404.
   */
  async getTaxPortalBranding(host: string, signal?: AbortSignal): Promise<{ name: string; portal_host_label: string } | null> {
    const response = await fetchWithFeedback(this.buildUrl('/public/tax_portal_branding', { host }), {
      credentials: 'omit',
      cache: 'no-store',
      signal,
    });
    if (response.status === 404) return null;
    if (!response.ok) throw await readApiError(response, { readOnly: true, notifyMaintenance: false, notifyMfa: false });

    return response.json();
  }

  // Not async: a prefetch must hand back the very promise it stored, so the
  // caller's discarded copy carries the same catch handler.
  get<T>(
    endpoint: string,
    params?: Record<string, string | number | boolean | undefined>,
    options: Pick<RequestOptions, 'companyId' | 'signal' | 'notifyMaintenance' | 'notifyMfa' | 'authToken' | 'financeBookId'> = {},
  ): Promise<T> {
    let key: string | null = null;
    try {
      // A silent read never shares a prefetch: a later caller would lose its second-step prompt.
      if (options.notifyMfa !== false) key = this.prefetchKey(endpoint, params, options);
    } catch {
      // An unbuildable URL is reported by the read itself.
    }
    const read = () => this.request<T>(endpoint, { method: 'GET', params, ...options });
    if (this.forgetDepth > 0) {
      if (key) prefetchedReads.delete(key);
      return unanswered<T>();
    }
    if (key && this.prefetchDepth > 0) return this.startPrefetch(key, read);
    return (key && this.takePrefetched<T>(key)) || read();
  }

  async post<T>(endpoint: string, data?: unknown, options: Pick<RequestOptions, 'companyId' | 'notifyMaintenance' | 'signal' | 'confirmHighHours'> = {}): Promise<T> {
    return this.request<T>(endpoint, {
      method: 'POST',
      body: data ? JSON.stringify(data) : undefined,
      ...options,
    });
  }

  async postForm<T>(endpoint: string, formData: FormData, options: Pick<RequestOptions, 'companyId'> = {}): Promise<T> {
    const initiatingCompanyId = options.companyId !== undefined ? options.companyId : this.activeCompanyId;
    const financeHeaders = this.financeHeaders(endpoint);
    const token = await this.resolveAuthToken();
    const headers: HeadersInit = { ...financeHeaders };
    if (token) {
      (headers as Record<string, string>)['Authorization'] = `Bearer ${token}`;
    }
    if (initiatingCompanyId) {
      (headers as Record<string, string>)['X-Company-Id'] = String(initiatingCompanyId);
    }

    const response = await fetchWithFeedback(this.buildUrl(endpoint), {
      method: 'POST',
      headers,
      body: formData,
    });

    if (!response.ok) throw await readApiError(response);

    return response.json() as Promise<T>;
  }

  // POST multipart form data returning a Blob (for previews built from an unsaved upload)
  async postFormBlob(endpoint: string, formData: FormData, options: Pick<RequestOptions, 'companyId'> = {}): Promise<BlobDownload> {
    const initiatingCompanyId = options.companyId !== undefined ? options.companyId : this.activeCompanyId;
    // Scope headers are read before waiting for the token, so a switch made
    // while it resolves can't redirect this request to another organization.
    const headers: Record<string, string> = this.financeHeaders(endpoint);
    const token = await this.resolveAuthToken();
    if (token) headers['Authorization'] = `Bearer ${token}`;
    if (initiatingCompanyId) headers['X-Company-Id'] = String(initiatingCompanyId);

    const response = await fetchWithFeedback(this.buildUrl(endpoint), { method: 'POST', headers, body: formData });

    if (!response.ok) throw await readApiError(response);

    return {
      blob: await response.blob(),
      filename: parseContentDispositionFilename(response.headers.get('Content-Disposition')),
    };
  }

  // CPR-66: GET raw Blob (for authenticated PDF download)
  async getBlob(endpoint: string, params?: Record<string, string | number | boolean | undefined>): Promise<Blob> {
    const purpose = currentFilePurpose();
    const initiatingCompanyId = this.activeCompanyId;
    const headers: Record<string, string> = this.financeHeaders(endpoint);
    const token = await this.resolveAuthToken();
    if (token) headers['Authorization'] = `Bearer ${token}`;
    if (initiatingCompanyId) headers['X-Company-Id'] = String(initiatingCompanyId);

    const response = await fetchWithFeedback(this.buildUrl(endpoint, withPurpose(params, purpose)), {
      method: 'GET',
      headers,
    });

    if (!response.ok) throw await readApiError(response, { readOnly: true });

    return this.keepFileRecord(await response.blob(), response, initiatingCompanyId);
  }

  // POST with JSON body returning a Blob (for reports with complex params like arrays)
  async postBlob(endpoint: string, body?: Record<string, unknown>, options: Pick<RequestOptions, 'companyId'> = {}): Promise<BlobDownload> {
    const purpose = currentFilePurpose();
    const initiatingCompanyId = options.companyId === undefined ? this.activeCompanyId : options.companyId;
    const headers: Record<string, string> = { 'Content-Type': 'application/json', ...this.financeHeaders(endpoint) };
    const token = await this.resolveAuthToken();
    if (token) headers['Authorization'] = `Bearer ${token}`;
    if (initiatingCompanyId) headers['X-Company-Id'] = String(initiatingCompanyId);

    const response = await fetchWithFeedback(this.buildUrl(endpoint, withPurpose(undefined, purpose)), {
      method: 'POST',
      headers,
      body: body ? JSON.stringify(body) : undefined,
    });

    if (!response.ok) throw await readApiError(response);

    const filename = parseContentDispositionFilename(response.headers.get('Content-Disposition'));
    const generatedHeader = response.headers.get('X-Pay-Stubs-Generated');
    const skippedHeader = response.headers.get('X-Pay-Stubs-Skipped');
    const blob = this.keepFileRecord(await response.blob(), response, initiatingCompanyId);
    return {
      blob,
      filename,
      generatedCount: generatedHeader ? Number(generatedHeader) : undefined,
      skippedCount: skippedHeader ? Number(skippedHeader) : undefined,
    };
  }

  // GET raw Blob with query params (for authenticated file downloads with year/filters)
  async getBlobWithParams(
    endpoint: string,
    params?: Record<string, string | number | boolean | undefined>,
    options: Pick<RequestOptions, "companyId" | "notifyMaintenance"> = {},
  ): Promise<BlobDownload> {
    const purpose = currentFilePurpose();
    const initiatingCompanyId = options.companyId === undefined ? this.activeCompanyId : options.companyId;
    const headers: Record<string, string> = this.financeHeaders(endpoint);
    const token = await this.resolveAuthToken();
    if (token) headers['Authorization'] = `Bearer ${token}`;
    if (initiatingCompanyId) headers['X-Company-Id'] = String(initiatingCompanyId);

    const response = await fetchWithFeedback(this.buildUrl(endpoint, withPurpose(params, purpose)), {
      method: 'GET',
      headers,
      // Downloads (packets, exports, templates) can carry taxpayer or payroll data; never keep a copy in the HTTP cache.
      cache: 'no-store',
    });

    if (!response.ok) throw await readApiError(response, { readOnly: true, notifyMaintenance: options.notifyMaintenance });

    const filename = parseContentDispositionFilename(response.headers.get('content-disposition'));
    return { blob: this.keepFileRecord(await response.blob(), response, initiatingCompanyId), filename };
  }

  // The server names its record of handing out a staff file, so printing or
  // saving that file later from an open preview can be added to it.
  private keepFileRecord(blob: Blob, response: Response, companyId: number | null | undefined): Blob {
    const record = Number(response.headers.get('X-File-Record'));
    if (record > 0) {
      rememberFile(blob, (purpose) => this.request('/admin/print_history', {
        method: 'POST', body: JSON.stringify({ file_record: record, purpose }), companyId, notifyMaintenance: false, notifyMfa: false,
      }));
    }
    return blob;
  }

  // (postBlob is defined above - unified for all POST-to-Blob calls)

  async put<T>(endpoint: string, data?: unknown, options: Pick<RequestOptions, 'companyId'> = {}): Promise<T> {
    return this.request<T>(endpoint, {
      method: 'PUT',
      body: data ? JSON.stringify(data) : undefined,
      ...options,
    });
  }

  async patch<T>(endpoint: string, data?: unknown, options: Pick<RequestOptions, 'companyId' | 'headers' | 'confirmHighHours'> = {}): Promise<T> {
    return this.request<T>(endpoint, {
      method: 'PATCH',
      body: data ? JSON.stringify(data) : undefined,
      ...options,
    });
  }

  async delete<T>(endpoint: string, options?: { companyId?: number | null; data?: unknown }): Promise<T> {
    return this.request<T>(endpoint, {
      method: 'DELETE',
      body: options?.data ? JSON.stringify(options.data) : undefined,
      companyId: options?.companyId,
    });
  }
}

export type AcknowledgedVerificationItem = {
  id: number;
  updated_at: string;
};

export type PayrollCommitSnapshot = {
  acknowledged_outstanding_file_request_ids: number[];
  /** The state each request was shown in: a file marked wrong keeps its ID but not its state. */
  acknowledged_outstanding_file_request_states?: { id: number; status: string; version: number }[];
  expected_next_check_number?: number;
  expected_reused_check_numbers?: ReusedCheckNumber[];
  acknowledged_verification_items?: AcknowledgedVerificationItem[];
};

export class ApiError extends Error {
  status: number;
  retryAfterMs?: number;
  details?: Record<string, string[] | Record<string, unknown>[] | number>;
  data?: unknown;

  constructor(
    message: string,
    status: number,
    details?: Record<string, string[] | Record<string, unknown>[] | number>,
    data?: unknown,
  ) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
    this.details = details;
    this.data = data;
  }

  get isWriteMaintenance(): boolean {
    return this.status === 503 && record(this.data).code === 'write_maintenance';
  }

  get fieldErrors(): Record<string, string[]> {
    return Object.fromEntries(
      Object.entries(this.details || {}).filter(
        (entry): entry is [string, string[]] => Array.isArray(entry[1]) && entry[1].every((value) => typeof value === 'string'),
      ),
    );
  }
}

// Create singleton instance
const api = new ApiClient(API_BASE_URL);

export const timeTrackingSourceHealthApi = {
  read: (sourceId: number, companyId: number, signal?: AbortSignal): Promise<ConnectorHealth> =>
    api.get<ConnectorHealth>(`/admin/time_tracking_sources/${sourceId}/health`, undefined, { companyId, signal }),
};

export default api;
export { api as apiClient };
export const setAuthToken = (token: string | null) => api.setAuthToken(token);
export const setAuthTokenProvider = (provider: (() => Promise<string | null>) | null) =>
  api.setAuthTokenProvider(provider);
export const getAuthToken = () => api.getResolvedAuthToken();
export const getActiveCompanyId = () => api.getActiveCompanyId();
export const prefetchReads = (reads: () => unknown) => api.prefetch(reads);
/** Drops the prefetched reads `reads` names, without sending them. */
export const forgetPrefetch = (reads: () => unknown) => api.forgetPrefetch(reads);
export const setActiveFinanceBookId = (financeBookId: number | null) => api.setActiveFinanceBookId(financeBookId);
export const getApiBaseUrl = () => API_BASE_URL;

// ========================================
// API Endpoints
// ========================================

import type {
  Department,
  PayRunWorksheetDraftPayload,
  PayRunWorksheetDraftState,
  Employee,
  EmployeeClassificationTransition,
  EmployeeFormData,
  EmployeeWageRate,
  PayPeriod,
  AddBackResult,
  PayrollItem,
  PayrollItemWageRateHours,
  TimeEntry,
  DashboardStats,
  PaginationMeta,
  User,
  ClientAccessLevel,
  TaxStaffAccessGrantRecord,
  TaxStaffRole,
  CheckListResponse,
  CheckPrintQueueResponse,
  CheckPrintGeneration,
  CheckPrintRun,
  BankStopPaymentAnswer,
  CheckItem,
  CheckLayoutResponse,
  CheckSettings,
  NextCheckNumberAdvanceConfirmation,
  CheckRegister,
  CheckNumberRelease,
  CheckNumberReleaseReview,
  CheckRegisterSourceType,
  CheckStockType,
  W2GuReportResponse,
  W2GuPreflightResponse,
  W2GuFilingReadinessResponse,
  W2GuMarkReadyResponse,
  CorrectivePaycheckInputs,
  CorrectivePaycheckPreview,
  CorrectionIncomeTaxFigures,
  SupplementalPayPeriodSummary,
  ReplaceCheckPreview,
  ReplaceCheckResult,
  ReusedCheckNumber,
  PayPeriodComparisonResponse,
  PayrollFieldDefinition,
  EmployeePayrollField,
  PayPeriodPayrollFieldInputs,
  PayrollLiabilityReconciliation,
  PayrollFilingGateGroup,
  PayrollFilingResponsibilityResponse,
  PayrollFilingResponsibilityDecision,
  PayrollFilingResponsibilityUpdateResponse,
  PayrollFilingType,
} from '@/types';

// Employees (Admin API)
export type RevealableTaxId = 'ssn' | 'contractor_ein';

export const employeesApi = {
  hoursEvidence: (id: number, params: Record<string, string | number | undefined>) =>
    api.get<import('@/lib/employee-hours-evidence').EmployeeHoursEvidence>(`/admin/employees/${id}/hours_evidence`, params),
  list: (params?: {
    company_id?: number;
    eligible_pay_period_id?: number;
    rates_on?: string;
    status?: string;
    department_id?: number;
    employment_type?: string;
    configuration_review_status?: 'complete' | 'needs_review';
    intake_status?: 'incomplete';
    needs_contact_details?: boolean;
    contact_status?: 'needs_contact_details';
    search?: string;
    sort_by?: 'name' | 'department' | 'rate' | 'status' | 'last_paid';
    sort_direction?: 'asc' | 'desc';
    page?: number;
    per_page?: number;
    group_by?: string;
    /** "contact" returns contact-only records for the Contact details page. */
    view?: 'contact';
    /** Pre-engagement contractors are hidden unless asked for (onboarding slice 2). */
    w9_intake?: 'only' | 'include';
    /** Employees page only: each person's last paid date and how many weren't paid in 60 days. */
    include_last_paid?: true;
    /** Only active people not paid in 60 days, whatever the status filter says. */
    not_paid_recently?: true;
  }, signal?: AbortSignal): Promise<{ data: Employee[]; meta: PaginationMeta }> =>
    api.get<{ data: Employee[]; meta: PaginationMeta }>('/admin/employees', params, { signal }),
  // mask_tax_ids: answers carry only the last four of a tax ID. An API from before that
  // rule still needs to be asked, so a new page never gets a full number while a deploy finishes.
  get: (id: number, companyId?: number, statusEffectiveDate?: string): Promise<{ data: Employee & { ssn_last_four?: string; department?: { id: number; name: string } } }> =>
    api.get<{ data: Employee & { ssn_last_four?: string; department?: { id: number; name: string } } }>(`/admin/employees/${id}`, { status_effective_date: statusEffectiveDate, mask_tax_ids: true }, { companyId }),
  /** The full number. The server records who looked before it answers. */
  revealTaxId: (id: number, field: RevealableTaxId, companyId: number, signal?: AbortSignal) =>
    api.post<{ data: { field: RevealableTaxId; tax_id: string } }>(`/admin/employees/${id}/reveal_tax_id`, { field }, { companyId, signal }),
  create: (data: EmployeeFormData & { company_id: number }) =>
    api.post<{ data: Employee; contact_warnings?: import('@/types').EmployeeContactWarning[] }>('/admin/employees', { employee: data }),
  update: (id: number, data: Partial<EmployeeFormData>, companyId?: number) => {
    const { confirm_same_person_email, row_revision, baseline_values, response_view, ...employeePayload } = data;
    return api.patch<{
      data: Employee;
      payment_method_review?: { reapproval_pay_period_ids: number[] };
      compensation_warnings?: string[];
      w4_paper_status?: 'rejected';
      contact_warnings?: import('@/types').EmployeeContactWarning[];
    }>(
      `/admin/employees/${id}`,
      {
        employee: employeePayload,
        ...(confirm_same_person_email ? { confirm_same_person_email: true } : {}),
        ...(row_revision ? { row_revision } : {}),
        ...(baseline_values ? { baseline_values } : {}),
        ...(response_view ? { response_view } : {}),
        mask_tax_ids: true,
      },
      { companyId },
    );
  },
  cancelScheduledCompensation: (id: number, date: string, reason: string, revision: string, companyId?: number) =>
    api.post<{ data: Employee }>(`/admin/employees/${id}/cancel_scheduled_compensation`, {
      employee: { compensation_effective_on: date, compensation_change_reason: reason, compensation_revision: revision },
    }, { companyId }),
  deactivate: (id: number, deactivation: import('@/types').EmployeeTerminationInput) =>
    api.post<{ data: Employee }>(`/admin/employees/${id}/deactivate`, { deactivation }),
  terminate: (id: number, termination: import('@/types').EmployeeTerminationInput) =>
    api.post<{ data: Employee }>(`/admin/employees/${id}/terminate`, { termination }),
  reactivate: (id: number, reactivation: import('@/types').EmployeeReactivationInput) =>
    api.post<{ data: Employee }>(`/admin/employees/${id}/reactivate`, { reactivation }),
  workProfiles: (id: number) =>
    api.get<{ data: import('@/types').EmployeeWorkProfile[] }>(`/admin/employees/${id}/work_profiles`),
  createWorkProfile: (id: number, work_profile: import('@/types').EmployeeWorkProfileInput) =>
    api.post<{ data: import('@/types').EmployeeWorkProfile }>(`/admin/employees/${id}/work_profiles`, { work_profile }),
  // Confirms an existing profile where it stands, keeping its start date.
  confirmWorkProfile: (id: number, profileId: number, work_profile: Partial<import('@/types').EmployeeWorkProfileInput>, expectedCurrentProfileId: number | null): Promise<{ data: import('@/types').EmployeeWorkProfile }> =>
    api.post<{ data: import('@/types').EmployeeWorkProfile }>(`/admin/employees/${id}/work_profiles/${profileId}/confirm`, {
      work_profile, expected_current_profile_id: expectedCurrentProfileId,
    }),
  retirementElections: (id: number) =>
    api.get<{ data: import('@/types').EmployeeRetirementElection[] }>(`/admin/employees/${id}/retirement_elections`),
  createRetirementElection: (id: number, retirement_election: import('@/types').EmployeeRetirementElectionInput) =>
    api.post<{ data: import('@/types').EmployeeRetirementElection }>(`/admin/employees/${id}/retirement_elections`, { retirement_election }),
  retirementYearInputs: (id: number) =>
    api.get<{ data: import('@/types').EmployeeRetirementYearInput[]; historical_retirement_sources?: import('@/types').HistoricalRetirementSource[] }>(`/admin/employees/${id}/retirement_year_inputs`),
  createRetirementYearInput: (id: number, retirement_year_input: import('@/types').EmployeeRetirementYearInputDraft) =>
    api.post<{ data: import('@/types').EmployeeRetirementYearInput }>(`/admin/employees/${id}/retirement_year_inputs`, { retirement_year_input }),
  timeRecords: (id: number, params?: { start_date?: string; end_date?: string }) =>
    api.get<{ data: import('@/types').DailyTimeRecord[] }>(`/admin/employees/${id}/time_records`, params),
  createTimeRecord: (id: number, time_record: import('@/types').DailyTimeRecordInput) =>
    api.post<{ data: import('@/types').DailyTimeRecord }>(`/admin/employees/${id}/time_records`, { time_record }),
  updateTimeRecord: (employeeId: number, recordId: number, time_record: import('@/types').DailyTimeRecordInput) =>
    api.patch<{ data: import('@/types').DailyTimeRecord }>(`/admin/employees/${employeeId}/time_records/${recordId}`, { time_record }),
  transitionTaxClassification: (id: number, transition: EmployeeClassificationTransition) =>
    api.post<{ data: Employee; previous_employee: { id: number; name: string }; message: string; contact_notices?: string[] }>(
      `/admin/employees/${id}/transition_tax_classification`,
      { transition },
    ),
  resolveConfigurationReviewItem: (
    id: number,
    input: { code: string; resolution_note: string; source_reference?: string; effective_on?: string; acknowledgement: string },
  ) => api.post<{ data: Employee }>(`/admin/employees/${id}/resolve_configuration_review_item`, input),
};

// Employee Bulk Import
export interface BulkImportEmployeeData {
  first_name: string;
  last_name: string;
  middle_name: string | null;
  email: string | null;
  ssn: string | null;
  _ssn_token?: string | null;
  date_of_birth: string | null;
  hire_date: string | null;
  employment_type: string;
  salary_type?: string | null;
  pay_rate: string;
  pay_frequency: string | null;
  filing_status: string | null;
  allowances: string | null;
  additional_withholding: string | null;
  w4_dependent_credit: string | null;
  w4_step2_multiple_jobs: string | null;
  w4_step4a_other_income: string | null;
  w4_step4b_deductions: string | null;
  w4_form_version: string | null;
  w4_effective_on: string | null;
  retirement_rate: string | null;
  roth_retirement_rate: string | null;
  department: string | null;
  address_line1: string | null;
  address_line2: string | null;
  city: string | null;
  state: string | null;
  zip: string | null;
  phone: string | null;
  contractor_type: string | null;
  contractor_pay_type: string | null;
  business_name: string | null;
  contractor_ein: string | null;
  w9_on_file: string | null;
}

export interface BulkImportPreviewRow {
  row_number: number;
  data: BulkImportEmployeeData;
  valid: boolean;
  duplicate: boolean;
  new_department: boolean;
  errors: string[];
}

export interface BulkImportPreviewResult {
  preview_id: string;
  rows: BulkImportPreviewRow[];
  summary: {
    total: number;
    valid: number;
    invalid: number;
    duplicates: number;
    new_departments?: string[];
  };
}

export interface BulkImportApplyResult {
  created: number;
  failed: number;
  errors: { row: number; messages: string[] }[];
}

export const employeeBulkImportApi = {
  downloadTemplate: async (): Promise<void> => {
    const data = await api.getBlobWithParams('/admin/employee_bulk_imports/template');
    const url = URL.createObjectURL(data.blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = data.filename || 'employee_import_template.csv';
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
  },
  preview: (file: File): Promise<BulkImportPreviewResult> => {
    const formData = new FormData();
    formData.append('file', file);
    return api.postForm<BulkImportPreviewResult>('/admin/employee_bulk_imports/preview', formData);
  },
  applyJson: (employees: Record<string, unknown>[], previewId?: string): Promise<BulkImportApplyResult> =>
    api.post<BulkImportApplyResult>('/admin/employee_bulk_imports/apply_json', { employees, preview_id: previewId }),
  cancelPreview: (previewId: string): Promise<void> =>
    api.delete<void>(`/admin/employee_bulk_imports/preview/${encodeURIComponent(previewId)}`),
};

export const payrollFieldsApi = {
  list: (params?: { active?: boolean; employee_id?: number }, companyId?: number) =>
    api.get<{ payroll_fields: PayrollFieldDefinition[] }>('/admin/payroll_fields', params, { companyId }),
  create: (data: Partial<PayrollFieldDefinition>, companyId?: number) =>
    api.post<{ payroll_field: PayrollFieldDefinition }>('/admin/payroll_fields', { payroll_field: data }, { companyId }),
  update: (id: number, data: Partial<PayrollFieldDefinition>, companyId?: number) =>
    api.patch<{ payroll_field: PayrollFieldDefinition }>(`/admin/payroll_fields/${id}`, { payroll_field: data }, { companyId }),
  archive: (id: number, companyId?: number) =>
    api.delete<{ payroll_field: PayrollFieldDefinition }>(`/admin/payroll_fields/${id}`, { companyId }),
};

export const employeePayrollFieldsApi = {
  list: (employeeId: number, companyId?: number, includeInactive = false) =>
    api.get<{ employee_payroll_fields: EmployeePayrollField[] }>(`/admin/employees/${employeeId}/payroll_fields`, { include_inactive: includeInactive }, { companyId }),
  create: (employeeId: number, data: Partial<EmployeePayrollField>, companyId?: number) =>
    api.post<{ employee_payroll_field: EmployeePayrollField }>(`/admin/employees/${employeeId}/payroll_fields`, { employee_payroll_field: data }, { companyId }),
  createAndAssign: (employeeId: number, scope: 'employee_only' | 'client_wide', field: Partial<PayrollFieldDefinition>, assignment: Partial<EmployeePayrollField>, companyId?: number) =>
    api.post<{ payroll_field: PayrollFieldDefinition; employee_payroll_field: EmployeePayrollField }>(
      `/admin/employees/${employeeId}/payroll_fields/create_and_assign`,
      { scope, payroll_field: field, employee_payroll_field: assignment }, { companyId },
    ),
  updatePayItem: (employeeId: number, id: number, assignment: Partial<EmployeePayrollField>, field?: Partial<PayrollFieldDefinition>, companyId?: number) =>
    api.patch<{ payroll_field: PayrollFieldDefinition; employee_payroll_field: EmployeePayrollField }>(
      `/admin/employees/${employeeId}/payroll_fields/${id}/pay_item`,
      { employee_payroll_field: assignment, ...(field ? { payroll_field: field } : {}) }, { companyId },
    ),
  createPersonal: (employeeId: number, field: Partial<PayrollFieldDefinition>, assignment: Partial<EmployeePayrollField>, companyId?: number) =>
    api.post<{ payroll_field: PayrollFieldDefinition; employee_payroll_field: EmployeePayrollField }>(
      `/admin/employees/${employeeId}/payroll_fields/create_personal`,
      { payroll_field: field, employee_payroll_field: assignment },
      { companyId },
    ),
  convertLegacy: (
    employeeId: number,
    legacy: { kind: 'adjustment' | 'custom_earning'; label: string; amount: number; treatment?: string; notes?: string },
    field: Partial<PayrollFieldDefinition>,
    assignment: Partial<EmployeePayrollField>,
    companyId?: number,
  ) => api.post<{ payroll_field: PayrollFieldDefinition; employee_payroll_field: EmployeePayrollField; warning?: string | null }>(
    `/admin/employees/${employeeId}/payroll_fields/convert_legacy`,
    { legacy, payroll_field: field, employee_payroll_field: assignment },
    { companyId },
  ),
  update: (employeeId: number, id: number, data: Partial<EmployeePayrollField>, companyId?: number) =>
    api.patch<{ employee_payroll_field: EmployeePayrollField }>(`/admin/employees/${employeeId}/payroll_fields/${id}`, { employee_payroll_field: data }, { companyId }),
  archive: (employeeId: number, id: number, companyId?: number) =>
    api.delete<{ employee_payroll_field: EmployeePayrollField }>(`/admin/employees/${employeeId}/payroll_fields/${id}`, { companyId }),
  bulkUpdate: (employeeId: number, data: Partial<EmployeePayrollField>[], companyId?: number): Promise<{ employee_payroll_fields: EmployeePayrollField[] }> =>
    api.post<{ employee_payroll_fields: EmployeePayrollField[] }>(`/admin/employees/${employeeId}/payroll_fields/bulk_update`, { employee_payroll_fields: data }, { companyId }),
};

type WageRateRevision = { compensation_revision: string };
type WageRateWriteResponse = WageRateRevision & { wage_rate: EmployeeWageRate };

export const employeeWageRatesApi = {
  list: (employeeId: number, companyId?: number) =>
    api.get<WageRateRevision & { wage_rates: EmployeeWageRate[] }>('/admin/employee_wage_rates', { employee_id: employeeId }, { companyId }),
  create: (data: EmployeeWageRate & WageRateRevision & { employee_id: number }, companyId?: number) =>
    api.post<WageRateWriteResponse>('/admin/employee_wage_rates', { employee_wage_rate: data }, { companyId }),
  update: (id: number, data: Partial<EmployeeWageRate> & WageRateRevision, companyId?: number) =>
    api.patch<WageRateWriteResponse>(`/admin/employee_wage_rates/${id}`, { employee_wage_rate: data }, { companyId }),
  delete: (id: number, revision: string, companyId?: number) =>
    api.delete<WageRateRevision & { message: string }>(`/admin/employee_wage_rates/${id}`, {
      companyId, data: { employee_wage_rate: { compensation_revision: revision } },
    }),
};

// Departments (Admin API)
export const departmentsApi = {
  list: (params?: { company_id?: number; active?: boolean }) =>
    api.get<{ data: (Department & { employee_count: number })[] }>('/admin/departments', params),
  create: (data: { name: string; company_id: number }) =>
    api.post<{ data: Department }>('/admin/departments', { department: data }),
  update: (id: number, data: { name?: string; active?: boolean }) =>
    api.patch<{ data: Department }>(`/admin/departments/${id}`, { department: data }),
};

export const clientEmployeesApi = {
  list: (params?: {
    status?: string;
    needs_attention?: true;
    department_id?: number;
    employment_type?: string;
    needs_contact_details?: boolean;
    contact_status?: 'needs_contact_details';
    search?: string;
    sort_by?: 'name' | 'department' | 'rate' | 'status' | 'last_paid';
    sort_direction?: 'asc' | 'desc';
    page?: number;
    per_page?: number;
    group_by?: string;
    /** "contact" returns contact-only records for the Contact details page. */
    view?: 'contact';
    /** Pre-engagement contractors are hidden unless asked for (onboarding slice 2). */
    w9_intake?: 'only' | 'include';
    /** Employees page only: each person's last paid date and how many weren't paid in 60 days. */
    include_last_paid?: true;
    /** Only active people not paid in 60 days, whatever the status filter says. */
    not_paid_recently?: true;
    /**
     * Resolve compensation and saved wage rates as of the end date of a
     * currently open payroll submission period (YYYY-MM-DD). Not a general
     * historical lookup: other valid or out-of-range dates return 422, and
     * client viewers or companies without payroll submissions enabled receive 403.
     */
    rates_on?: string;
    /** With status "active": also list new hires waiting for (or not given) approval. Employees page only. */
    include_new_hires?: boolean;
  }) => api.get<{ data: Employee[]; meta: PaginationMeta }>('/client/employees', params),
  get: (id: number) =>
    api.get<{ data: Employee & { ssn_last_four?: string; department?: { id: number; name: string } } }>(`/client/employees/${id}`),
  create: (data: import('@/services/clientEmployeeLifecycle').ClientEmployeeCreateInput) => {
    const { confirm_same_person_email, ...employeePayload } = data;
    return api.post<ClientEmployeeUpdateResponse>('/client/employees', {
      employee: employeePayload,
      ...(confirm_same_person_email ? { confirm_same_person_email: true } : {}),
    });
  },
  update: (id: number, data: Partial<EmployeeFormData>) => {
    const { confirm_same_person_email, row_revision, baseline_values, response_view, ...employeePayload } = data;
    return api.patch<ClientEmployeeUpdateResponse>(`/client/employees/${id}`, {
      employee: employeePayload,
      ...(confirm_same_person_email ? { confirm_same_person_email: true } : {}),
      ...(row_revision ? { row_revision } : {}),
      ...(baseline_values ? { baseline_values } : {}),
      ...(response_view ? { response_view } : {}),
    });
  },
};

export const clientDepartmentsApi = {
  list: (params?: { active?: boolean }) =>
    api.get<{ data: (Department & { employee_count: number })[] }>('/client/departments', params),
  create: (data: { name: string }) =>
    api.post<{ data: Department }>('/client/departments', { department: data }),
  update: (id: number, data: { name?: string; active?: boolean }) =>
    api.patch<{ data: Department }>(`/client/departments/${id}`, { department: data }),
};

// Users (Admin API)
export interface InvitationDeliveryResponse {
  invitation_delivery_status: 'queued' | 'captured' | 'submitted' | 'failed' | 'skipped' | 'not_requested';
  invitation_sent: boolean;
  invitation_error?: string | null;
}

interface UserCreateResponse extends InvitationDeliveryResponse {
  data: User;
}

export interface ClerkRecoveryAccount {
  id: string;
  name: string | null;
  verified_emails: string[];
}

export interface UserCreatePayload {
  email: string;
  name: string;
  role: User['role'];
  client_access_level?: ClientAccessLevel;
  tax_role?: 'admin' | 'employee';
  tax_user_id?: number | null;
  company_ids?: number[];
}

export type UserUpdatePayload = Partial<Pick<User, 'name' | 'role' | 'active'>> & {
  client_access_level?: ClientAccessLevel;
  expected_client_access_level?: ClientAccessLevel;
  company_ids?: number[];
  tax_staff_access_grant?: {
    tax_role?: TaxStaffRole;
    tax_user_id?: number | null;
    expected_updated_at?: string | null;
  };
};

function sendUserWriteWithToken(
  token: string,
  path: string,
  method: 'POST' | 'PATCH' | 'DELETE',
  body?: object
): Promise<Response> {
  // A support view is read only, and this raw request skips the app's request wrapper.
  if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));
  const headers: Record<string, string> = {
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
  };
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json';
  }
  return trackedFetch(`${getApiBaseUrl()}${path}`, {
    method,
    cache: 'no-store',
    redirect: 'error',
    headers,
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  });
}

/** "Invite someone" on a client's overview: the server makes it a client login for this one client. */
export type ClientInviteAccess = 'manager' | 'viewer';
export const clientInvitesApi = {
  create: (companyId: number, invite: { name: string; email: string; access: ClientInviteAccess }) =>
    api.post<UserCreateResponse>('/admin/client_invites', { company_id: companyId, invite }),
};

export const usersApi = {
  list: (params?: { search?: string }) =>
    api.get<{ data: User[] }>('/admin/users', params),
  get: (id: number) =>
    api.get<{ data: User }>(`/admin/users/${id}`),
  create: (data: UserCreatePayload) =>
    api.post<UserCreateResponse>('/admin/users', { user: data }),
  update: (id: number, data: UserUpdatePayload) =>
    api.patch<{ data: User }>(`/admin/users/${id}`, { user: data }),
  /**
   * Tax-only invites and Tax staff grant edits need the admin's own fresh
   * second factor (#970), so they go out as raw requests useStepUpRequest can
   * retry after Clerk's prompt.
   */
  createWithToken: (token: string, data: UserCreatePayload): Promise<Response> =>
    sendUserWriteWithToken(token, '/admin/users', 'POST', { user: data }),
  updateWithToken: (token: string, id: number, data: UserUpdatePayload): Promise<Response> =>
    sendUserWriteWithToken(token, `/admin/users/${id}`, 'PATCH', { user: data }),
  activate: (id: number) =>
    api.post<{ data: User }>(`/admin/users/${id}/activate`),
  deactivate: (id: number) =>
    api.post<{ data: User }>(`/admin/users/${id}/deactivate`),
  resendInvitation: (id: number) =>
    api.post<UserCreateResponse>(`/admin/users/${id}/resend_invitation`),
  lookupClerkId: (id: number, clerkId: string) =>
    api.post<{ data: ClerkRecoveryAccount }>(`/admin/users/${id}/lookup_clerk_id`, { clerk_id: clerkId }),
  bindClerkId: (id: number, data: { clerk_id: string; confirm_email: string }) =>
    api.post<{ data: User }>(`/admin/users/${id}/bind_clerk_id`, data),
  movePracticeCopy: (id: number, data: { company_id: number; activate: boolean }) =>
    api.post<Partial<UserCreateResponse> & { data: User; moved_from: { id: number; name: string } }>(`/admin/users/${id}/move_practice_copy`, data),
  delete: (id: number) =>
    api.delete(`/admin/users/${id}`),
};

export const taxStaffAccessGrantsApi = {
  update: (
    grantId: number,
    data: { tax_role?: TaxStaffRole; tax_user_id?: number | null; expected_updated_at?: string | null },
    organizationId?: number | null,
  ) =>
    api.patch<{ data: TaxStaffAccessGrantRecord }>(
      `/admin/tax_staff_access_grants/${grantId}`,
      { tax_staff_access_grant: data },
      organizationId ? { headers: { 'X-Organization-Id': String(organizationId) } } : {},
    ),
};

export interface OrganizationAdminSummary {
  id: number;
  email: string;
  name: string;
  role: User['role'];
  active: boolean;
  invitation_status?: string;
  invitation_pending?: boolean;
  invite_email_status?: string | null;
  invite_email_status_at?: string | null;
  platform_owner?: boolean;
  last_login_at?: string | null;
}

export interface OrganizationAdminWriteResponse extends InvitationDeliveryResponse {
  data: OrganizationAdminSummary;
  warnings?: string[];
}

export type OrganizationAdminDeleteResponse =
  | { removed_mode: 'deleted'; deleted_user_id: number }
  | { removed_mode: 'deactivated'; data: OrganizationAdminSummary; message: string };

export interface OrganizationCompanySummary {
  id: number;
  name: string;
  active: boolean;
  pay_frequency: string;
}

export interface OrganizationSummary {
  id: number;
  name: string;
  slug: string;
  status: 'active' | 'inactive';
  active: boolean;
  client_limit: number | null;
  clients_limit?: number | null;
  unlimited_clients: boolean;
  /** A demo organization: chosen only at creation and never changed. */
  demo?: boolean;
  primary_company_id?: number | null;
  companies_count: number;
  active_companies_count: number;
  users_count: number;
  org_admins: OrganizationAdminSummary[];
  companies?: OrganizationCompanySummary[];
  created_at: string;
  updated_at: string;
}

export interface OrganizationCreateResponse extends InvitationDeliveryResponse {
  data: OrganizationSummary;
  admin_user?: OrganizationAdminSummary | null;
}

export interface OrganizationCompanyTransferPreview {
  company: { id: number; name: string };
  source_organization: { id: number; name: string };
  payroll_periods: number;
  employee_count: number;
  billing_profiles: Array<{ id: number; name: string; legal_name: string | null; invoice_count: number }>;
  selected_invoice_count: number;
  company_invoice_count: number;
  selected_invoice_numbers: string[];
  source_invoice_numbers_to_unlink: string[];
  assistant_sessions_to_move: number;
  assistant_sessions_to_unlink: number;
  home_users_to_move: number;
  staff_home_users_to_rehome: number;
  assignments_to_remove: number;
  blockers: string[];
}

export interface OrganizationCreatePayload {
  name: string;
  slug?: string;
  status?: 'active' | 'inactive';
  client_limit?: number | null;
  unlimited_clients?: boolean;
  primary_company_name?: string;
  admin?: { email: string; name?: string };
  /** Immutable: a demo organization stays one. */
  demo?: boolean;
}

export const organizationsApi = {
  list: (params?: { page?: number; per_page?: number }) =>
    api.get<{ data: OrganizationSummary[]; meta?: PaginationMeta }>('/admin/organizations', params),
  get: (id: number) =>
    api.get<{ data: OrganizationSummary }>(`/admin/organizations/${id}`),
  create: (data: OrganizationCreatePayload) =>
    api.post<OrganizationCreateResponse>('/admin/organizations', { organization: data }),
  /** Creating a demo organization needs the platform admin's fresh second factor, so it goes out as a raw request useStepUpRequest can retry. */
  createWithToken: (token: string, data: OrganizationCreatePayload): Promise<Response> =>
    sendUserWriteWithToken(token, '/admin/organizations', 'POST', { organization: data }),
  companyTransferPreview: (companyId: number, billingProfileId?: number) =>
    api.get<{ transfer: OrganizationCompanyTransferPreview }>('/admin/organizations/company_transfer_preview',
      { company_id: companyId, billing_profile_id: billingProfileId }),
  transferCompany: (data: { company_id: number; billing_profile_id?: number; source_organization_id: number; name: string; slug: string; issuer_legal_name?: string }) =>
    api.post<{ data: OrganizationSummary }>('/admin/organizations/transfer_company', { transfer: data }),
  update: (id: number, data: Partial<Pick<OrganizationSummary, 'name' | 'slug' | 'status' | 'client_limit' | 'unlimited_clients'>>) =>
    api.patch<{ data: OrganizationSummary }>(`/admin/organizations/${id}`, { organization: data }),
  createAdminUser: (id: number, data: { email: string; name?: string }) =>
    api.post<OrganizationAdminWriteResponse>(
      `/admin/organizations/${id}/admin_users`,
      { user: data }
    ),
  createAdminUserWithToken: (token: string, organizationId: number, data: { email: string; name?: string }): Promise<Response> =>
    sendUserWriteWithToken(token, `/admin/organizations/${organizationId}/admin_users`, 'POST', { user: data }),
  updateAdminUserWithToken: (
    token: string,
    organizationId: number,
    userId: number,
    data: { name?: string; email?: string; active?: boolean }
  ): Promise<Response> =>
    sendUserWriteWithToken(token, `/admin/organizations/${organizationId}/admin_users/${userId}`, 'PATCH', { user: data }),
  resendAdminInvitationWithToken: (token: string, organizationId: number, userId: number): Promise<Response> =>
    sendUserWriteWithToken(token, `/admin/organizations/${organizationId}/admin_users/${userId}/resend_invitation`, 'POST', {}),
  deleteAdminUserWithToken: (token: string, organizationId: number, userId: number): Promise<Response> =>
    sendUserWriteWithToken(token, `/admin/organizations/${organizationId}/admin_users/${userId}`, 'DELETE'),
};

// Audit Logs (Admin API)
export interface AuditLogChange {
  label: string;
  // null: there was no value on this side (the record was added or removed).
  before: string | null;
  after: string | null;
  // The field changed and its value is private.
  hidden: boolean;
}

export interface AuditLogEntry {
  id: number;
  action: string;
  display_action: string;
  display_subject: string;
  summary: string;
  // Per-employee lines for a calculation that changed hours or amounts.
  detail_lines?: string[];
  // What changed, in plain words. Left out for people who can't open the log.
  changes?: { groups: Array<{ record: string | null; event: string; changes: AuditLogChange[] }>; notes: string[] };
  // How it was written when no one's device did it directly.
  written_from?: string | null;
  record_type: string | null;
  record_id: number | null;
  user_id: number | null;
  user_name: string | null;
  actor_email: string | null;
  actor_role: string | null;
  event_category: string;
  subject_name: string | null;
  organization_id: number | null;
  organization_name: string | null;
  company_id: number | null;
  company_name: string | null;
  metadata: Record<string, unknown>;
  ip_address: string | null;
  user_agent: string | null;
  request_id: string | null;
  created_at: string;
}

export const auditLogsApi = {
  list: (params?: {
    user_id?: number;
    event_action?: string;
    event_category?: string;
    exclude_event_category?: string;
    action_filter?: string;
    record_type?: string;
    record_id?: number;
    from?: string;
    to?: string;
    page?: number;
    per_page?: number;
    sort_direction?: 'asc' | 'desc';
    company_id?: number;
    employee_id?: number;
  }): Promise<{ data: AuditLogEntry[]; meta: PaginationMeta & { worker?: AuditWorkerFilter } }> =>
    api.get<{ data: AuditLogEntry[]; meta: PaginationMeta & { worker?: AuditWorkerFilter } }>('/admin/audit_logs', params, { companyId: params?.company_id }),
  exportCsv: (params?: {
    user_id?: number;
    event_action?: string;
    event_category?: string;
    exclude_event_category?: string;
    action_filter?: string;
    record_type?: string;
    record_id?: number;
    from?: string;
    to?: string;
    sort_direction?: 'asc' | 'desc';
    company_id?: number;
    employee_id?: number;
  }): Promise<BlobDownload> => api.getBlobWithParams('/admin/audit_logs/export', params, { companyId: params?.company_id }),
  /** Everyone on one client, people who left included; linked W-2/1099 records are one choice. */
  workers: (companyId: number) =>
    api.get<{ company_id: number; data: AuditWorkerChoice[] }>('/admin/audit_logs/workers', { company_id: companyId }, { companyId }),
};

export interface AuditWorkerChoice {
  id: number;
  name: string;
  status: string;
  left_on: string | null;
  record_ids: number[];
  note: string | null;
}

export interface AuditWorkerFilter {
  id: number;
  name: string;
  company_id: number;
  record_ids: number[];
}

export interface RecordCreatorInfo { name: string; role: string | null; created_at: string }

// hidden_detail_count (first page only): report editor loads and worker or
// client pay stub views left out of a pay run's feed unless
// include_hidden_details is set.
export type RecordActivityMeta = PaginationMeta & { hidden_detail_count?: number };

export const recordActivitiesApi = {
  list: (
    recordType: 'employees' | 'pay_periods' | 'companies',
    recordId: number,
    params: { page?: number; per_page?: number; include_hidden_details?: boolean } = {},
    companyId?: number,
  ): Promise<{ creator?: RecordCreatorInfo | null; data: AuditLogEntry[]; meta: RecordActivityMeta }> => api.get<{ creator?: RecordCreatorInfo | null; data: AuditLogEntry[]; meta: RecordActivityMeta }>(
    `/admin/record_activities/${recordType}/${recordId}`,
    params,
    { companyId },
  ),
};

// Tax Configs (Admin API)
export interface TaxConfigBracket {
  id: number;
  bracket_order: number;
  min_income: number;
  max_income: number | null;
  rate: number;
  rate_percent: number;
  base_tax?: number | null;
  excess_threshold?: number | null;
}

export interface TaxConfigFilingStatus {
  id: number;
  filing_status: string;
  standard_deduction: number;
  brackets?: TaxConfigBracket[];
  step2_brackets?: TaxConfigBracket[];
}

export interface TaxYearReadiness {
  verified_years: number[];
  warnings: { tax_year: number; message: string }[];
}

export const taxYearReadinessApi = {
  get: () => api.get<TaxYearReadiness>('/admin/tax_year_readiness'),
};

export interface TaxConfig {
  id: number;
  tax_year: number;
  ss_wage_base: number;
  ss_rate: number;
  medicare_rate: number;
  additional_medicare_rate: number;
  additional_medicare_threshold: number;
  // Decimal strings (#1057).
  supplemental_flat_rate: string;
  supplemental_mandatory_rate: string;
  supplemental_mandatory_threshold: string;
  is_active: boolean;
  created_at: string;
  updated_at: string;
  filing_statuses: TaxConfigFilingStatus[];
  verification_status: 'draft' | 'verified';
  verification_hold_message?: string | null;
  usable_for_payroll?: boolean;
  payroll_hold_reason?: string | null;
  can_delete?: boolean;
  final_worksheet_1a?: boolean | null;
  withholding_source?: {
    revision: string;
    url: string;
    pages: number[];
    sha256: string;
    manifest_sha256: string;
    dataset_sha256: string;
  } | null;
  verified_by: string | null;
  verified_at: string | null;
  source_references: string | null;
  review_digest?: string | null;
}

export interface TaxConfigAuditLog {
  id: number;
  action: string;
  field_name: string | null;
  old_value: string | null;
  new_value: string | null;
  user_id: number | null;
  ip_address: string | null;
  created_at: string;
}

export const annualRetirementLimitsApi = {
  list: () => api.get<{ data: import('@/types').AnnualRetirementLimit[]; can_manage?: boolean }>('/admin/annual_retirement_limits'),
  create: (annual_retirement_limit: import('@/types').AnnualRetirementLimitInput) =>
    api.post<{ data: import('@/types').AnnualRetirementLimit }>('/admin/annual_retirement_limits', { annual_retirement_limit }),
  update: (id: number, annual_retirement_limit: import('@/types').AnnualRetirementLimitInput) =>
    api.patch<{ data: import('@/types').AnnualRetirementLimit }>(`/admin/annual_retirement_limits/${id}`, { annual_retirement_limit }),
};

export const taxConfigsApi = {
  list: () =>
    api.get<{ tax_configs: TaxConfig[] }>('/admin/tax_configs'),
  get: (id: number) =>
    api.get<{ tax_config: TaxConfig; previous_year: TaxConfig | null }>(`/admin/tax_configs/${id}`),
  auditLogs: (id: number) =>
    api.get<{ audit_logs: TaxConfigAuditLog[] }>(`/admin/tax_configs/${id}/audit_logs`),
  create: (data: { tax_year: number; copy_from_year?: number | null }) =>
    api.post<{ tax_config: TaxConfig; message: string }>('/admin/tax_configs', data),
  verify: (id: number, source_note: string, reviewed_digest: string) =>
    api.post<{ tax_config: TaxConfig; message: string }>(`/admin/tax_configs/${id}/verify`, { source_note, reviewed_digest }),
  replaceWithholding: (id: number, filing_statuses: unknown) =>
    api.post<{ tax_config: TaxConfig; message: string }>(`/admin/tax_configs/${id}/replace_withholding`, { filing_statuses }),
  activate: (id: number) =>
    api.post<{ tax_config: TaxConfig; message: string }>(`/admin/tax_configs/${id}/activate`),
  update: (id: number, data: Partial<Pick<TaxConfig, "ss_wage_base" | "ss_rate" | "medicare_rate" | "additional_medicare_rate" | "additional_medicare_threshold">>) =>
    api.patch<{ tax_config: TaxConfig; message: string }>(`/admin/tax_configs/${id}`, data),
  updateFilingStatus: (id: number, filingStatus: string, data: { standard_deduction: number }) =>
    api.patch<{ filing_status_config: TaxConfigFilingStatus; message: string }>(
      `/admin/tax_configs/${id}/filing_status/${filingStatus}`,
      data
    ),
  updateBrackets: (
    id: number,
    filingStatus: string,
    data: { brackets: Array<Pick<TaxConfigBracket, "bracket_order" | "min_income" | "max_income" | "rate">> }
  ) =>
    api.patch<{ filing_status_config: TaxConfigFilingStatus; message: string }>(
      `/admin/tax_configs/${id}/brackets/${filingStatus}`,
      data
    ),
  delete: (id: number) =>
    api.delete<{ message: string }>(`/admin/tax_configs/${id}`),
};


// Time tracking source integrations
export type TimeTrackingSourceType = 'aire_services' | 'cornerstone_tax' | 'custom';

export interface TimeTrackingSource {
  connected_payroll?: { mode: 'enabled' | 'paused'; enabled: boolean; message: string | null };
  id: number;
  company_id: number;
  name: string;
  source_type: TimeTrackingSourceType;
  base_url: string;
  active: boolean;
  shared_secret_configured: boolean;
  delegation_token_configured: boolean;
  connection_uuid: string;
  identity_verified: boolean;
  source_instance_id?: string | null;
  source_protocol?: string | null;
  source_protocol_version?: string | null;
  source_capabilities: string[];
  supported_operations?: string[];
  remote_source_identifier?: string | null;
  authorization_origin?: string | null;
  source_policy_constraints?: Record<string, string[]>;
  identity_verified_at?: string | null;
  last_synced_at: string | null;
}

export interface TimeTrackingSourceCreatePayload {
  name: string;
  source_type: TimeTrackingSourceType;
  base_url: string;
  shared_secret: string;
  authorization_origin?: string;
  delegation_token?: string;
  active: boolean;
}

export interface TimeTrackingSourceTestResponse {
  ok: boolean;
  message?: string;
  source?: string;
  generated_at?: string;
  employee_count?: number;
  summary?: Record<string, unknown>;
  identity_verified?: boolean;
  connection_uuid?: string;
  source_instance_id?: string | null;
  source_protocol?: string | null;
  source_protocol_version?: string | null;
  source_capabilities?: string[];
  supported_operations?: string[];
  identity_verified_at?: string | null;
  cockpit_ready?: boolean;
  delegation_token_configured?: boolean;
  error?: string;
}

export interface TimeTrackingSourceUpdatePayload {
  name: string;
  base_url: string;
  shared_secret?: string;
  authorization_origin?: string;
  delegation_token?: string;
  active: boolean;
}

export interface AireAccountLink {
  connected: boolean;
  source_user_name?: string;
  source_user_email?: string | null;
  aire_user_name?: string;
  aire_user_email?: string | null;
  linked_at?: string;
}

export interface AireAccountLinkSession {
  authorization_url: string;
  expires_at: string;
}

export interface TimeTrackingWarning {
  code: string;
  message: string;
  source_user_id?: string;
  display_name?: string;
  source_category_id?: string | null;
  source_category_key?: string | null;
  source_category_name?: string | null;
  source_effective_rate_cents?: number | null;
}

export interface TimeTrackingPreviewCategory {
  source_category_id?: string | null;
  key?: string | null;
  name: string;
  hours?: number;
  total_hours: number;
  regular_hours: number;
  overtime_hours: number;
  effective_rate_cents?: number | null;
  payroll_rate_cents?: number | null;
  employee_wage_rate_id?: number | null;
  wage_rate_label?: string | null;
  wage_rate_match_method?: string | null;
  wage_rate_mapping_error?: string | null;
  /** Rate labels a company category rule requires, in the order the server tries them. */
  required_wage_rate_labels?: string[];
  source_kinds?: Array<'current' | 'carryover' | 'correction'>;
  source_time_entry_ids?: string[];
  original_work_dates?: string[];
}

export interface TimeTrackingPreviewRow {
  source_user_id: string;
  source_user_uuid?: string | null;
  source_email: string | null;
  source_display_name: string;
  employee_id: number | null;
  employee_name: string | null;
  match_method: string;
  match_score: number;
  suggested_employee_id?: number | null;
  suggested_employee_name?: string | null;
  suggestion_method?: 'email' | 'name' | null;
  regular_hours: number;
  overtime_hours: number;
  total_hours: number;
  estimated_gross_delta?: number;
  categories?: TimeTrackingPreviewCategory[];
  source_kind_counts?: Partial<Record<'current' | 'carryover' | 'correction', number>>;
  issues: Record<string, unknown>;
  warnings: TimeTrackingWarning[];
  ready: boolean;
}

export interface ExactTimeCorrectionLine {
  source_time_entry_version?: number;
  source_user_id: string;
  source_time_entry_id: string;
  line_key: string;
  regular_hours: number;
  overtime_hours: number;
  total_hours: number;
}

export interface ExactTimeCorrectionPreview extends ExactTimeCorrectionLine {
  preview_token: string;
  source_change: Omit<ExactTimeCorrectionLine, 'source_user_id'>;
  original_source_time_entry_version?: number | null;
  original_pay_period_id: number;
  original_payroll_item_id: number;
  original_check_number: string | null;
  frozen_origin_pay_period_id?: number;
  frozen_origin_payroll_item_id?: number;
  financial_successor_link_ids?: number[];
  employee_name: string;
  pay_date: string;
  original: Record<string, number>;
  corrected: Record<string, number>;
  deltas: Record<string, number>;
  accounting_only: true;
}

export interface ExactTimeCorrectionDisposition extends ExactTimeCorrectionLine {
  verification_status?: 'verified' | 'needs_review';
  verification_error?: string | null;
  id: number;
  corrective_pay_period_id: number;
  corrective_payroll_item_id: number;
  original_pay_period_id?: number;
  original_payroll_item_id?: number;
  frozen_origin_pay_period_id?: number;
  frozen_origin_payroll_item_id?: number;
  accounting_only: true;
  source_receipt?: import('@/types').SourceAccountingReceiptState | null;
}

export interface TimeTrackingImportData {
  correction_lines?: ExactTimeCorrectionLine[];
  correction_dispositions?: ExactTimeCorrectionDisposition[];
  id: number;
  status: string;
  time_tracking_source_id: number;
  source_name: string;
  start_date: string;
  end_date: string;
  fetch_start_date: string;
  fetch_end_date: string;
  warnings: TimeTrackingWarning[];
  processed_payload: {
    ready: boolean;
    rows: TimeTrackingPreviewRow[];
    validation_version?: 'time_summary_v1' | 'payroll_batch_v2';
    schema_version?: string;
    batch_id?: string;
    batch_checksum?: string;
    cutoff_at?: string;
    finalized_at?: string;
    negative_adjustment_count?: number;
    summary?: Record<string, number>;
    issues?: Record<string, number>;
    exclusions?: Array<{
      source_time_entry_id: string;
      source_user_id: string;
      display_name?: string | null;
      email?: string | null;
      reason: string;
      exclusion_category?: import('@/types').TimeTrackingExclusionCategory;
      original_work_date: string;
      held_total_hours: number;
      held_regular_hours: number;
      held_overtime_hours: number;
      category?: { id?: string | number | null; key?: string | null; name?: string | null } | null;
      first_excluded_batch_id?: string | null;
    }>;
  };
  external_batch_id: string | null;
  external_batch_checksum: string | null;
  contract_version: string | null;
  source_cutoff_at: string | null;
  applied_at: string | null;
  reconciled_at?: string | null;
  reconciliation_note?: string | null;
  reconciliation_exceptions?: TimeTrackingHistoricalRoundingException[];
  source_processing_status: 'imported' | 'committed' | 'payment_issued' | 'payment_failed' | null;
  source_processing_synced_at: string | null;
  source_processing_sync_error: string | null;
}

export interface TimeTrackingHistoricalRoundingException {
  source_user_id: string;
  employee_id: number;
  employee_name: string;
  aire_regular_hours: string;
  cornerstone_regular_hours: string;
  regular_difference_hours: string;
  aire_overtime_hours: string;
  cornerstone_overtime_hours: string;
  overtime_difference_hours: string;
  total_difference_hours: string;
}

export interface TimeTrackingImportResultError {
  source_user_id?: string;
  employee_id?: number;
  error: string;
}

export const timeTrackingSourcesApi = {
  list: () => api.get<{ time_tracking_sources: TimeTrackingSource[]; connected_payroll?: TimeTrackingSource['connected_payroll'] }>('/admin/time_tracking_sources'),
  create: (data: TimeTrackingSourceCreatePayload) =>
    api.post<{ time_tracking_source: TimeTrackingSource }>('/admin/time_tracking_sources', { time_tracking_source: data }),
  update: (id: number, data: TimeTrackingSourceUpdatePayload) =>
    api.patch<{ time_tracking_source: TimeTrackingSource }>(`/admin/time_tracking_sources/${id}`, { time_tracking_source: data }),
  deactivate: (id: number) => api.delete<void>(`/admin/time_tracking_sources/${id}`),
  testConnection: (id: number) =>
    api.post<TimeTrackingSourceTestResponse>(`/admin/time_tracking_sources/${id}/test_connection`),
  saveDelegation: (id: number, delegationToken: string) =>
    api.put<{ time_tracking_source: TimeTrackingSource }>(`/admin/time_tracking_sources/${id}/delegation`, {
      delegation_token: delegationToken,
    }),
  removeDelegation: (id: number) =>
    api.delete<{ time_tracking_source: TimeTrackingSource }>(`/admin/time_tracking_sources/${id}/delegation`),
  getAireAccountLink: (id: number) =>
    api.get<{ account_link: AireAccountLink }>(`/admin/time_tracking_sources/${id}/aire_account_link`),
  createAireAccountLink: (id: number) =>
    api.post<AireAccountLinkSession>(`/admin/time_tracking_sources/${id}/aire_account_link`),
  disconnectAireAccountLink: (id: number) =>
    api.delete<{ account_link: AireAccountLink }>(`/admin/time_tracking_sources/${id}/aire_account_link`),
};

// Pay Periods (Admin API)
export interface PayPeriodListResponse {
  pay_periods: PayPeriod[];
  meta: {
    total: number;
    statuses: Record<string, number>;
  };
}

export interface PayPeriodResponse {
  unconfirmed_contact_changes?: number | null;
  pay_period: PayPeriod & { payroll_items?: PayrollItem[] };
}

export interface RunPayrollResponse {
  pay_period: PayPeriod & { payroll_items?: PayrollItem[] };
  results: {
    success: { employee_id: number; name: string }[];
    skipped: { employee_id: number; name: string; reason: string }[];
    errors: { employee_id: number; name?: string; error: string }[];
  };
}

export interface RunPayrollHoursEntry {
  regular?: number;
  overtime?: number;
  holiday?: number;
  pto?: number;
  wage_rates?: PayrollItemWageRateHours[];
}

export interface RunPayrollCustomEarningEntry {
  label: string;
  amount: number;
}

export interface RunPayrollAdjustmentEntry {
  label: string;
  amount: number;
  treatment: 'taxable_addition' | 'non_taxable_addition' | 'pre_tax_deduction' | 'post_tax_deduction';
  notes?: string;
  active?: boolean;
}

export interface RunPayrollFieldInputEntry {
  mode: 'default' | 'override';
  amount?: number;
  replace_request?: boolean;
}

export interface CorrectedHoursPreview {
  required: boolean;
  status: 'not_required' | 'needs_connection' | 'pending' | 'confirmed' | 'failed' | 'needs_review';
  expected_digest?: string;
  error?: string;
  items: Array<{ payroll_item_id: number; employee_name: string; original_pay_period_id: number; original_payroll_item_id: number;
    corrected_pay_period_id: number; work_start: string; work_end: string; regular_hours: number; overtime_hours: number }>;
}

type PortalPreviewOptions = {
  superseded_reason?: string;
  supersedes_package_id?: string;
  supersession_reason?: string;
  tips_paid_out_from_tips?: boolean;
  staff_workbook?: File;
};

type PortalReplacementOffer = {
  replacement_required: true;
  current_package: { package_id: string; package_revision: number };
};

function previewPortalSubmission(id: number, submissionId: number, options: PortalPreviewOptions & { offer_replacement: true | undefined }): Promise<ImportPreviewResponse | PortalReplacementOffer>;
function previewPortalSubmission(id: number, submissionId: number, options?: PortalPreviewOptions): Promise<ImportPreviewResponse>;
function previewPortalSubmission(id: number, submissionId: number, options: PortalPreviewOptions & { offer_replacement?: true } = {}) {
  const form = new FormData();
  form.append('submission_id', String(submissionId));
  Object.entries(options).forEach(([key, value]) => {
    if (value !== undefined) form.append(key, value instanceof File ? value : String(value));
  });
  return api.postForm<ImportPreviewResponse | PortalReplacementOffer>(`/admin/pay_periods/${id}/preview_import`, form);
}

export interface PayrollRunReceiptTotals {
  paycheck_count: number;
  gross_pay: string;
  non_taxable_pay: string;
  employee_taxes: string;
  other_employee_deductions: string;
  loan_repayments: string;
  tips_paid_out: string;
  net_pay: string;
  check_count: number;
  check_disbursement_total: string;
  direct_deposit_count: number;
  direct_deposit_disbursement_total: string;
  non_disbursed_adjustment: string;
  employer_taxes: string;
  employer_contributions: string;
  total_payroll_cost: string;
}

export interface PayrollRunReceiptApproval {
  required: boolean;
  approval_method: 'client_portal' | 'email_attestation' | 'cornerstone_override' | 'not_required';
  approval_method_label: string;
  review_revision: number | null;
  review_calculation_checksum: string | null;
  generated_by_name: string | null;
  generated_at: string | null;
  generated_at_chst: string | null;
  approved_by_name: string | null;
  approval_recorded_by_name: string | null;
  override_reason: string | null;
  approval_notes: string | null;
  approval_evidence_reference: string | null;
  approved_at: string | null;
  approved_at_chst: string | null;
}

export interface PayrollRunReceiptLifecycleStep {
  actor_id?: number | null;
  actor_name: string | null;
  at: string | null;
  at_chst: string | null;
}

export interface PayrollRunReceipt {
  id: number;
  company_id: number;
  pay_period_id: number;
  receipt_number: string;
  run_kind: 'regular' | 'off_cycle' | 'corrective_paycheck';
  run_kind_label: string;
  title: string;
  review_revision: number | null;
  review_calculation_checksum: string | null;
  review_checksum_short: string | null;
  issued_at: string;
  issued_at_chst: string | null;
  voided: boolean;
  voided_at?: string | null;
  voided_at_chst?: string | null;
  void_banner?: string | null;
  company: {
    id: number;
    name: string;
    demo: boolean;
  };
  pay_period: {
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    cycle: string;
    run_purpose: string;
    corrects_pay_period_id: number | null;
  };
  totals: PayrollRunReceiptTotals;
  approval: PayrollRunReceiptApproval;
  lifecycle: {
    calculated?: PayrollRunReceiptLifecycleStep;
    staff_approved?: PayrollRunReceiptLifecycleStep;
    client_approved: {
      approval_method: string;
      generated_by_name: string | null;
      approved_by_name: string | null;
      approval_recorded_by_name: string | null;
      override_reason: string | null;
      approval_notes: string | null;
      approval_evidence_reference: string | null;
      at: string | null;
      at_chst: string | null;
    };
    committed: PayrollRunReceiptLifecycleStep;
  };
}

export const payPeriodsApi = {
  list: (params?: { status?: string; year?: number }, companyId?: number): Promise<PayPeriodListResponse> =>
    api.get<PayPeriodListResponse>('/admin/pay_periods', params, { companyId }),
  get: (id: number, companyId?: number): Promise<PayPeriodResponse> =>
    api.get<PayPeriodResponse>(`/admin/pay_periods/${id}`, undefined, { companyId }),
  receipt: (id: number, companyId?: number): Promise<{ receipt: PayrollRunReceipt }> =>
    api.get<{ receipt: PayrollRunReceipt }>(`/admin/pay_periods/${id}/receipt`, undefined, { companyId }),
  receiptPdf: (id: number, companyId?: number) =>
    api.getBlobWithParams(`/admin/pay_periods/${id}/receipt/pdf`, undefined, { companyId }),
  sourceFreshness: (id: number, companyId?: number) =>
    api.get<{ source_freshness: import('@/types').PayrollSourceFreshness }>(
      `/admin/pay_periods/${id}/source_freshness`, undefined, { companyId }
    ),
  recordLateCorrection: (
    id: number,
    companyId: number,
    body: { expected_source_digest: string; paying_path: string; deliver_by: string; reason: string; target_pay_period_id?: number }
  ) =>
    api.post<{ disposition_id: number; source_freshness: import('@/types').PayrollSourceFreshness }>(
      `/admin/pay_periods/${id}/source_freshness/dispositions`, body, { companyId }
    ),
  // W-F: an Organization Admin says which time clock hours this committed
  // payroll already paid. Needs a fresh second sign-in step, so the caller
  // passes useStepUpPost() (it sends the active company, which the pay run
  // page checks is this run's company). 404 while the hold rule is off.
  confirmPayrollTime: (
    id: number,
    body: {
      expected_source_digest: string;
      decisions: { employee_id: number; decision: 'already_paid' | 'still_owed' }[];
      reason: string;
      idempotency_key: string;
    },
    post: SendPost
  ) =>
    post<{ confirmation_id: number; replayed: boolean; source_freshness: import('@/types').PayrollSourceFreshness }>(
      `/admin/pay_periods/${id}/source_freshness/confirmation`, body
    ),
  linkLateCorrectionPayroll: (id: number, companyId: number, dispositionId: number, targetPayPeriodId: number) =>
    api.post<{ delivery_id: number; source_freshness: import('@/types').PayrollSourceFreshness }>(
      `/admin/pay_periods/${id}/source_freshness/dispositions/${dispositionId}/deliveries`,
      { target_pay_period_id: targetPayPeriodId }, { companyId }
    ),
  reviewWageWarning: (id: number, companyId: number, warningKey: string, reason: string) =>
    api.post<{ wage_warnings: import('@/types').PayrollWageWarning[] }>(
      `/admin/pay_periods/${id}/review_wage_warning`, { warning_key: warningKey, reason }, { companyId }
    ),
  setSupplementalWithholdingMethod: (id: number, companyId: number, method: import('@/types').SupplementalWithholdingMethod | null, reason: string) =>
    api.patch<PayPeriodResponse>(
      `/admin/pay_periods/${id}/supplemental_withholding_method`, { supplemental_withholding_method: method, reason }, { companyId }
    ),
  getLoanSchedule: (id: number, companyId?: number) =>
    api.get<{ loan_schedule: import('@/types').LoanScheduleRunBoard }>(
      `/admin/pay_periods/${id}/loan_schedule`,
      undefined,
      { companyId }
    ),
  createLoanScheduleDecision: (
    id: number,
    data: {
      decision: import('@/types').LoanScheduleDecisionType;
      reason: string;
      covers?: Array<{ employee_loan_id: number; month: string }>;
    },
    companyId?: number
  ) =>
    api.post<{
      decision: import('@/types').LoanScheduleDecisionRecord;
      loan_schedule: import('@/types').LoanScheduleRunBoard;
    }>(
      `/admin/pay_periods/${id}/loan_schedule/decisions`,
      data,
      { companyId }
    ),
  revokeLoanScheduleDecision: (id: number, decisionId: number, reason: string, companyId?: number) =>
    api.post<{
      decision: import('@/types').LoanScheduleDecisionRecord;
      loan_schedule: import('@/types').LoanScheduleRunBoard;
    }>(
      `/admin/pay_periods/${id}/loan_schedule/decisions/${decisionId}/revoke`,
      { reason },
      { companyId }
    ),
  publishAireCalendar: (id: number, companyId?: number) =>
    api.post<{ aire_payroll_calendar: import('@/types').AirePayrollCalendarState; created: boolean }>(
      `/admin/pay_periods/${id}/aire_payroll_calendar/publish`,
      undefined,
      companyId === undefined ? {} : { companyId }
    ),
  refreshAireCalendar: (id: number): Promise<{ aire_payroll_calendar: import('@/types').AirePayrollCalendarState }> =>
    api.post<{ aire_payroll_calendar: import('@/types').AirePayrollCalendarState }>(
      `/admin/pay_periods/${id}/aire_payroll_calendar/refresh`
    ),
  changeAireCutoff: (id: number, body: { lock_action: 'lock_now' | 'change' | 'reset'; reason: string; cutoff_at?: string; request_id: string }) =>
    api.post<{ aire_payroll_calendar: import('@/types').AirePayrollCalendarState; idempotent: boolean }>(
      `/admin/pay_periods/${id}/aire_payroll_calendar/change_cutoff`,
      body
    ),
  reopenAireLock: (id: number, body: { cutoff_at: string; reason: string; request_id: string; expected_payroll_batch_id: string | null }) =>
    api.post<{ aire_payroll_calendar: import('@/types').AirePayrollCalendarState; idempotent: boolean }>(
      `/admin/pay_periods/${id}/aire_payroll_calendar/reopen_lock`,
      body
    ),
  retryAireCalendarDelivery: (id: number) =>
    api.post<{ aire_payroll_calendar: import('@/types').AirePayrollCalendarState }>(
      `/admin/pay_periods/${id}/aire_payroll_calendar/retry_delivery`
    ),
  airePayrollCockpit: (id: number, params?: { employee_page?: number }) =>
    api.get<{ aire_payroll_cockpit: import('@/types').AirePayrollCockpitOverview }>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit`,
      { ...params, employee_per_page: 100 }
    ),
  airePaymentEvidence: (id: number) =>
    api.get<import('@/types').AirePaymentEvidenceReview>(`/admin/pay_periods/${id}/aire_payroll_cockpit/payment_evidence`),
  createAirePaymentHold: (id: number, data: {
    source_time_entry_id: string; source_user_uuid: string; expected_version: number; command_id: string; reason: string;
  }) => api.post<{ payment_attestation: import('@/types').AirePaymentEvidenceHold }>(
    `/admin/pay_periods/${id}/aire_payroll_cockpit/payment_attestations`, data),
  retractAirePaymentHold: (id: number, holdId: string, data: {
    source_user_uuid: string; expected_version: number; command_id: string; reason: string;
  }) => api.post<{ payment_attestation: import('@/types').AirePaymentEvidenceHold }>(
    `/admin/pay_periods/${id}/aire_payroll_cockpit/payment_attestations/${encodeURIComponent(holdId)}/retract`, data),
  resolveAirePaymentHold: (id: number, holdId: string, data: {
    source_user_uuid: string; payroll_item_id: number; expected_version: number; reason: string;
  }) => api.post<{ payment_resolution: import('@/types').ReportedPaymentResolution }>(
    `/admin/pay_periods/${id}/aire_payroll_cockpit/payment_attestations/${encodeURIComponent(holdId)}/resolve`, data),
  retryAirePaymentResolution: (id: number, allocationId: number) =>
    api.post<{ payment_resolution: import('@/types').ReportedPaymentResolution }>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/payment_resolutions/${allocationId}/retry`),
  lateHours: (id: number) => api.get<import('@/components/payroll/PayLateHours').LateHoursReview>(`/admin/pay_periods/${id}/aire_payroll_cockpit/late_hours`),
  payLateHours: (id: number, data: { command_id: string; expected_version: number; pay_date: string; cases: { id: string; version: number }[] }) =>
    api.post<{ late_hours_run: import('@/components/payroll/PayLateHours').LateHoursRun }>(`/admin/pay_periods/${id}/aire_payroll_cockpit/late_hours`, data),
  retryLateHours: (id: number, runId: number) => api.post<{ late_hours_run: import('@/components/payroll/PayLateHours').LateHoursRun }>(`/admin/pay_periods/${id}/aire_payroll_cockpit/late_hours/${runId}/retry`, {}),
  cancelLateHours: (id: number, runId: number, reason: string) => api.post<{ late_hours_run: import('@/components/payroll/PayLateHours').LateHoursRun }>(`/admin/pay_periods/${id}/aire_payroll_cockpit/late_hours/${runId}/cancel`, { reason }),
  airePayrollManualReview: (id: number) =>
    api.get<import('@/types').AirePayrollManualReview>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/manual_review`
    ),
  createAireManualAllocation: (id: number, data: import('@/types').AireManualAllocationInput) =>
    api.post<{ manual_allocation: import('@/types').AireManualAllocation }>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/manual_allocations`, data),
  retryAireManualAllocation: (id: number, allocationId: number) =>
    api.post<{ manual_allocation: import('@/types').AireManualAllocation }>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/manual_allocations/${allocationId}/retry`),
  airePayrollTimeEntries: (id: number, params?: { employee_id?: string; approval_status?: string; page?: number }) =>
    api.get<import('@/types').AirePayrollTimeEntriesResponse>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/time_entries`,
      { ...params, per_page: 250 }
    ),
  airePayrollExceptions: (id: number, params?: { page?: number; leave_page?: number }) =>
    api.get<import('@/types').AirePayrollExceptionsResponse>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/exceptions`,
      { ...params, per_page: 250, leave_per_page: 100 }
    ),
  airePayrollSettlementCases: (id: number, params?: { page?: number; status?: string }) =>
    api.get<import('@/types').AirePayrollSettlementCasesResponse>(
      `/admin/pay_periods/${id}/aire_payroll_cockpit/settlement_cases`,
      { ...params, per_page: 250 }
    ),
  confirmAireEmployeeMapping: (
    payPeriodId: number,
    data: { source_user_id: string; source_user_uuid: string; employee_id: number }
  ) => api.post<{
    employee_mapping: {
      source_user_id: string;
      source_user_uuid: string;
      employee_id: number;
      employee_name: string;
      status: 'mapped';
    };
  }>(`/admin/pay_periods/${payPeriodId}/aire_payroll_cockpit/employee_mapping`, data),
  reviewAireTimeEntry: (
    payPeriodId: number,
    timeEntryId: string,
    data: { command_id: string; expected_version: number; decision: 'approve' | 'deny'; reason: string }
  ) => api.post<import('@/types').AirePayrollCommandResponse>(
    `/admin/pay_periods/${payPeriodId}/aire_payroll_cockpit/time_entries/${encodeURIComponent(timeEntryId)}/approval`,
    data
  ),
  reviewAireOvertime: (
    payPeriodId: number,
    timeEntryId: string,
    data: { command_id: string; expected_version: number; decision: 'approve' | 'deny'; reason: string }
  ) => api.post<import('@/types').AirePayrollCommandResponse>(
    `/admin/pay_periods/${payPeriodId}/aire_payroll_cockpit/time_entries/${encodeURIComponent(timeEntryId)}/overtime_approval`,
    data
  ),
  correctAireTimeEntry: (
    payPeriodId: number,
    timeEntryId: string,
    data: {
      command_id: string;
      expected_version: number;
      reason: string;
      work_date?: string;
      start_time?: string;
      end_time?: string;
      time_category_id?: string;
      description?: string;
      breaks?: Array<{ start_time: string; end_time: string }>;
    }
  ) => api.post<import('@/types').AirePayrollCommandResponse>(
    `/admin/pay_periods/${payPeriodId}/aire_payroll_cockpit/time_entries/${encodeURIComponent(timeEntryId)}/correction`,
    data
  ),
  routeAireSettlementCase: (
    payPeriodId: number,
    settlementCaseId: string,
    data: {
      command_id: string;
      expected_version: number;
      reason: string;
      destination_kind: 'regular' | 'not_payable';
      target_external_pay_period_id?: string;
    }
  ) => api.post<import('@/types').AirePayrollCommandResponse>(
    `/admin/pay_periods/${payPeriodId}/aire_payroll_cockpit/settlement_cases/${encodeURIComponent(settlementCaseId)}/route`,
    data
  ),
  finalizeAirePayrollPeriod: (
    payPeriodId: number,
    data: { command_id: string; expected_version: number; reason: string }
  ) => api.post<import('@/types').AirePayrollCommandResponse>(
    `/admin/pay_periods/${payPeriodId}/aire_payroll_cockpit/finalize`,
    data
  ),
  payrollFieldInputs: (id: number) =>
    api.get<{ payroll_field_inputs: PayPeriodPayrollFieldInputs }>(`/admin/pay_periods/${id}/payroll_field_inputs`),
  comparison: (id: number) =>
    api.get<PayPeriodComparisonResponse>(`/admin/pay_periods/${id}/comparison`),
  clientReview: (id: number, companyId?: number) =>
    api.get<{
      payroll_review: import('@/types').PayrollReviewPackage | null;
      client_approval_required: boolean;
      authorized_client_approvers: Array<{ id: number; name: string; email: string }>;
    }>(`/admin/pay_periods/${id}/client_review`, undefined, { companyId }),
  liabilities: (id: number) =>
    api.get<{ payroll_liability_reconciliation: PayrollLiabilityReconciliation }>(
      `/admin/pay_periods/${id}/payroll_liabilities`
    ),
  // confirmPayDate: staff confirmed a payday in another calendar year than the
  // scheduled one, or a date the payday rule only proposed.
  create: (data: { start_date: string; end_date: string; pay_date: string; notes?: string; starting_check_number?: string; run_purpose?: import('@/types').PayRunPurpose; includes_base_salary?: boolean; includes_recurring_items?: boolean }, confirmPayDate = false, companyId?: number) =>
    api.post<PayPeriodResponse>('/admin/pay_periods', { pay_period: data, ...(confirmPayDate ? { confirm_pay_date: true } : {}) }, { companyId }),
  update: (id: number, data: { start_date?: string; end_date?: string; pay_date?: string; notes?: string; run_purpose?: import('@/types').PayRunPurpose; includes_base_salary?: boolean; includes_recurring_items?: boolean }, confirmPayDate = false) =>
    api.patch<PayPeriodResponse>(`/admin/pay_periods/${id}`, { pay_period: data, ...(confirmPayDate ? { confirm_pay_date: true } : {}) }),
  delete: (id: number) =>
    api.delete<void>(`/admin/pay_periods/${id}`),
  saveWorksheetDraft: (id: number, data: { payload: PayRunWorksheetDraftPayload; expected_lock_version: number | null; expected_worksheet_revision: number }) =>
    api.patch<PayRunWorksheetDraftState>(`/admin/pay_periods/${id}/worksheet_draft`, data),
  discardWorksheetDraft: (id: number, data: { expected_lock_version: number | null; expected_worksheet_revision: number }) =>
    api.delete<PayRunWorksheetDraftState>(`/admin/pay_periods/${id}/worksheet_draft`, { data }),
  runPayroll: (id: number, data?: { expected_draft_lock_version?: number | null; expected_worksheet_revision?: number; source_coverage_reason?: string; source_coverage_acknowledged?: boolean; employee_ids?: number[]; hours?: Record<string, RunPayrollHoursEntry>; high_hours_confirmations?: Record<string, RunPayrollHoursEntry & { time_off?: number }>; salary_overrides?: Record<string, number>; bonuses?: Record<string, number>; tips?: Record<string, { amount: number; pool: string }>; tips_paid_out?: Record<string, number>; service_charge_wages?: Record<string, number>; loan_deductions?: Record<string, number>; named_loan_payments?: Record<string, Record<string, { mode: 'default' | 'override'; amount?: number }>>; custom_earnings?: Record<string, RunPayrollCustomEarningEntry[]>; custom_deductions?: Record<string, RunPayrollCustomEarningEntry[]>; payroll_adjustments?: Record<string, RunPayrollAdjustmentEntry[]>; payroll_field_inputs?: Record<string, Record<string, RunPayrollFieldInputEntry>> }) =>
    api.post<RunPayrollResponse>(`/admin/pay_periods/${id}/run_payroll`, data),
  addUsualPay: (id: number, employeeIds: number[]) =>
    api.post<RunPayrollResponse>(`/admin/pay_periods/${id}/add_usual_pay`, { employee_ids: employeeIds }),
  refreshSetup: (id: number, data: { source_coverage_reason?: string; source_coverage_acknowledged?: boolean; includes_recurring_items?: boolean; includes_base_salary?: boolean }) =>
    api.post<RunPayrollResponse>(`/admin/pay_periods/${id}/refresh_setup`, data),
  correctedHours: (id: number): Promise<{ corrected_hours: CorrectedHoursPreview }> =>
    api.get<{ corrected_hours: CorrectedHoursPreview }>(`/admin/pay_periods/${id}/corrected_hours`),
  connectCorrectedHours: (id: number, expected_digest: string): Promise<{ corrected_hours: CorrectedHoursPreview }> =>
    api.post<{ corrected_hours: CorrectedHoursPreview }>(`/admin/pay_periods/${id}/connect_corrected_hours`, { expected_digest }),
  correctionPreflight: (id: number) =>
    api.get<{ correction_preflight: PayrollCorrectionPreflight; void_preflight: PayrollCorrectionPreflight; confirmation: string }>(`/admin/pay_periods/${id}/correction_preflight`),
  adoptConfirmedWorkweek: (id: number): Promise<PayPeriodResponse> =>
    api.post<PayPeriodResponse>(`/admin/pay_periods/${id}/adopt_confirmed_workweek`),
  approve: (id: number) =>
    api.post<PayPeriodResponse>(`/admin/pay_periods/${id}/approve`),
  restoreEmployee: (id: number, employeeId: number): Promise<{ expected_entries: PayPeriod['expected_entries']; add_back: AddBackResult }> =>
    api.delete<{ expected_entries: PayPeriod['expected_entries']; add_back: AddBackResult }>(`/admin/pay_periods/${id}/excluded_employees/${employeeId}`),
  // changeRequestRevisionId: the change request "Unapprove to make changes" acts on.
  unapprove: (id: number, reason: string, changeRequestRevisionId?: number) =>
    api.post<PayPeriodResponse>(`/admin/pay_periods/${id}/unapprove`,
      changeRequestRevisionId ? { reason, change_request_revision_id: changeRequestRevisionId } : { reason }),
  commit: (id: number, snapshot?: PayrollCommitSnapshot) =>
    api.post<PayPeriodResponse>(`/admin/pay_periods/${id}/commit`, snapshot),
  promotedPaymentPreview: (id: number) =>
    api.get<{ promoted_payment: PromotedPaymentPreview }>(`/admin/pay_periods/${id}/promoted_payment_preview`),
  preparePromotedPayment: (id: number, data: { acknowledgement: string; starting_check_number: string; check_date: string }) =>
    api.post<{ promoted_payment: PromotedPaymentPreview; pay_period: PayPeriod }>(`/admin/pay_periods/${id}/prepare_promoted_payment`, data),
  correctPayDate: (id: number, data: { pay_date: string; reason: string }) =>
    api.patch<PayPeriodResponse & {
      correction: {
        old_pay_date: string;
        new_pay_date: string;
        payroll_items_updated: number;
        non_employee_checks_updated: number;
        noop: boolean;
      };
    }>(`/admin/pay_periods/${id}/correct_pay_date`, data),
  generateFitCheck: (id: number) =>
    api.post<{ message: string; check_id?: number; check_number?: string | null; created?: boolean; number_assigned?: boolean; outcome?: 'draft' | 'existing' | 'paid_without_number' | 'printed_without_number' }>(`/admin/pay_periods/${id}/generate_fit_check`),
  // Either file can be sent alone; the current package keeps the other one.
  previewImport: async (
    id: number,
    pdfFile?: File,
    excelFile?: File,
    // Undefined when the upload step's tip fallback was not offered (adding a
    // file from the review). No default: a default would turn undefined into false.
    tipsPaidOutFromTips?: boolean,
    replacement?: { supersedesPackageId: string; reason: string },
    submissionId?: number,
    sourceType?: string,
  ): Promise<ImportPreviewResponse> => {
    const formData = new FormData();
    if (pdfFile) formData.append('pdf_file', pdfFile);
    if (submissionId) formData.append('use_submission_id', String(submissionId));
    if (excelFile) formData.append('excel_file', excelFile);
    if (tipsPaidOutFromTips !== undefined) formData.append('tips_paid_out_from_tips', String(tipsPaidOutFromTips));
    if (replacement?.supersedesPackageId) formData.append('supersedes_package_id', replacement.supersedesPackageId);
    if (replacement?.reason) formData.append('supersession_reason', replacement.reason);
    if (sourceType) formData.append('source_type', sourceType);
    return api.postForm<ImportPreviewResponse>(`/admin/pay_periods/${id}/preview_import`, formData);
  },
  previewPortalSubmission,
  resolvePortalSource: (id: number, submissionId: number, reason: string): Promise<{ resolved_submission_id: number }> =>
    api.post<{ resolved_submission_id: number }>(`/admin/pay_periods/${id}/resolve_portal_source`, { submission_id: submissionId, reason }),
  // Match the current review's files again, e.g. after reactivating a worker or setting up a loan.
  rematchImport: (id: number, reason?: string, sourceType?: string): Promise<ImportPreviewResponse> => {
    const payload = {
      ...(reason ? { reason } : {}),
      ...(sourceType ? { source_type: sourceType } : {}),
    };
    return api.post<ImportPreviewResponse>(
      `/admin/pay_periods/${id}/rematch_import`,
      Object.keys(payload).length > 0 ? payload : undefined,
    );
  },
  // Sets up (or resumes) the Employee Loan for an installment the review found in the workbook.
  setUpImportInstallmentLoan: (id: number, data: { import_id: number; employee_id: number; source_type?: string; name?: string; starting_balance?: string; payment_amount?: string; first_deduction_date?: string }): Promise<{ loan_id: number; already_set_up: boolean }> =>
    api.post<{ loan_id: number; already_set_up: boolean }>(`/admin/pay_periods/${id}/import_installment_loan`, data),
  currentImport: (id: number, sourceType?: string): Promise<ImportPreviewResponse> => {
    const query = sourceType ? `?source_type=${encodeURIComponent(sourceType)}` : '';
    return api.get<ImportPreviewResponse>(`/admin/pay_periods/${id}/current_import${query}`);
  },
  // Takes one file out of an import still in review; the reason is recorded on the new version.
  removeImportSource: (id: number, sourceRole: string, reason: string, sourceType?: string): Promise<ImportPreviewResponse> =>
    api.post<ImportPreviewResponse>(`/admin/pay_periods/${id}/remove_import_source`, {
      source_role: sourceRole,
      reason,
      ...(sourceType ? { source_type: sourceType } : {}),
    }),
  // Saves how the tips in an older MoSa workbook were paid; apply uses only the saved choice.
  saveImportTipTreatment: (id: number, importId: number, tipsPaidOutFromTips: boolean, sourceType?: string): Promise<ImportPreviewResponse> =>
    api.post<ImportPreviewResponse>(`/admin/pay_periods/${id}/import_tip_treatment`, {
      import_id: importId,
      tips_paid_out_from_tips: tipsPaidOutFromTips,
      ...(sourceType ? { source_type: sourceType } : {}),
    }),
  applyImport: (
    id: number,
    data: {
      import_id: number;
      rates_shown?: string;
      excluded_employee_ids?: number[];
      rows?: Array<{
        id: number;
        disposition: PayrollIntakeDisposition;
        disposition_reason?: string | null;
        target_pay_period_id?: number | null;
      }>;
      acknowledge_low_confidence_matches?: boolean;
      portal_source_id?: number;
      use_submission_id?: number;
      force_overwrite?: boolean;
      // The people named beside the replace confirmation; the server replaces only their saved rows.
      overwrite_employee_ids?: number[];
      confirm_hours_overwrite?: boolean;
      no_tips_or_loans?: boolean;
      wage_rate_choices?: Record<string, number>;
      confirm_client_changes?: boolean;
      confirmed_extra_hours_removal_employee_ids?: number[];
      confirmed_paid_leave_removal_employee_ids?: number[];
      confirmed_changed_paid_leave_employee_ids?: number[];
      reviewed_changes?: { change_index: number; amount?: string; hours?: string; regular_hours?: string; overtime_hours?: string; workweek?: number; employee_wage_rate_id?: number; baseline_regular_hours?: string; baseline_overtime_hours?: string; preview_token?: string; decision?: string; reason?: string; pay_choice?: string; saved_period_pay?: string; workbook_period_pay?: string }[];
    },
    confirmHighHours?: ConfirmHighHours,
  ): Promise<ImportApplyResponse> =>
    api.post<ImportApplyResponse>(`/admin/pay_periods/${id}/apply_import`, data, { confirmHighHours }),
  downloadSupplementalTemplate: (id: number): Promise<Blob> =>
    api.getBlob(`/admin/pay_periods/${id}/supplemental_template`),

  // CPR-71: Payroll correction workflow
  createCorrectionRun: (
    id: number,
    data: {
      reason: string;
      start_date?: string;
      end_date?: string;
      pay_date?: string;
      notes?: string;
    }
  ) =>
    api.post<CorrectionRunResponse>(`/admin/pay_periods/${id}/create_correction_run`, data),
  correctionHistory: (id: number) =>
    api.get<CorrectionHistoryResponse>(`/admin/pay_periods/${id}/correction_history`),
  // CPR-73: Delete a draft correction run (undoes correction run creation without voiding).
  deleteDraftCorrectionRun: (id: number, data: { reason: string }) =>
    api.delete<DeleteDraftCorrectionRunResponse>(`/admin/pay_periods/${id}`, { data }),

  // Per-employee corrective paycheck (off-cycle supplemental period).
  // Preview is read-only - used to drive the modal's delta display.
  correctivePaycheckPreview: (
    id: number,
    data: { employee_id: number; corrected_inputs: CorrectivePaycheckInputs; pay_date?: string }
  ) =>
    api.post<CorrectivePaycheckPreview>(
      `/admin/pay_periods/${id}/corrective_paycheck_preview`,
      data
    ),
  issueCorrectivePaycheck: (
    id: number,
    data: {
      employee_id: number;
      corrected_inputs: CorrectivePaycheckInputs;
      expected_review_digest: string;
      pay_date: string;
      reason: string;
      notes?: string;
    },
    confirmHighHours?: ConfirmHighHours,
  ) =>
    api.post<{
      supplemental_pay_period: PayPeriod;
      corrective_payroll_item: PayrollItem;
      original_pay_period_id: number;
      income_tax?: CorrectionIncomeTaxFigures;
    }>(`/admin/pay_periods/${id}/corrective_paychecks`, data, { confirmHighHours }),
  supplementalPayPeriods: (id: number) =>
    api.get<{ supplemental_pay_periods: SupplementalPayPeriodSummary[] }>(
      `/admin/pay_periods/${id}/supplemental_pay_periods`
    ),

  // Timecard OCR import
  previewTimecardImport: async (id: number, csvFile: File) => {
    const formData = new FormData();
    formData.append('file', csvFile);
    return api.postForm<TimecardImportPreviewResponse>(`/admin/pay_periods/${id}/preview_timecard_import`, formData);
  },
  applyTimecardImport: (id: number, mappings: TimecardImportMapping[], confirmHighHours?: ConfirmHighHours) =>
    api.post<TimecardImportApplyResponse>(`/admin/pay_periods/${id}/apply_timecard_import`, { mappings }, { confirmHighHours }),
  previewTimeTrackingImport: (id: number, data: { source_id: number; start_date?: string; end_date?: string }) =>
    api.post<{ import: TimeTrackingImportData }>(`/admin/pay_periods/${id}/preview_time_tracking_import`, data),
  previewTimeTrackingCorrection: (id: number, data: { import_id: number; source_user_id: string; source_time_entry_id: string; line_key: string }): Promise<{ correction: ExactTimeCorrectionPreview }> =>
    api.post<{ correction: ExactTimeCorrectionPreview }>(`/admin/pay_periods/${id}/preview_time_tracking_correction`, data),
  confirmTimeTrackingCorrection: (id: number, data: { import_id: number; source_user_id: string; source_time_entry_id: string; line_key: string; preview_token: string; reason: string; acknowledge_accounting_only: boolean }): Promise<{ disposition_id: number; import: TimeTrackingImportData }> =>
    api.post<{ disposition_id: number; import: TimeTrackingImportData }>(`/admin/pay_periods/${id}/confirm_time_tracking_correction`, data),
  timeTrackingCorrectionDelivery: (id: number, data: { import_id: number; disposition_id: number }): Promise<{ disposition: ExactTimeCorrectionDisposition }> =>
    api.get<{ disposition: ExactTimeCorrectionDisposition }>(`/admin/pay_periods/${id}/time_tracking_correction_delivery`, data),
  retryTimeTrackingCorrectionDelivery: (id: number, data: { import_id: number; disposition_id: number }): Promise<{ disposition: ExactTimeCorrectionDisposition }> =>
    api.post<{ disposition: ExactTimeCorrectionDisposition }>(`/admin/pay_periods/${id}/retry_time_tracking_correction_delivery`, data),
  applyTimeTrackingImport: (id: number, data: { import_id: number; acknowledge_negative_adjustments?: boolean; negative_adjustment_note?: string; mappings: Array<{ source_user_id: string; employee_id: number | null; include: boolean; wage_rate_mappings?: Array<{ source_category_id?: string | null; source_category_key?: string | null; source_category_name?: string | null; source_kind?: string | null; employee_wage_rate_id: number | null }> }> }): Promise<{ results: { applied: unknown[]; skipped: unknown[]; errors: TimeTrackingImportResultError[] }; import: TimeTrackingImportData }> =>
    api.post<{ results: { applied: unknown[]; skipped: unknown[]; errors: TimeTrackingImportResultError[] }; import: TimeTrackingImportData }>(`/admin/pay_periods/${id}/apply_time_tracking_import`, data),
  reconcileTimeTrackingImport: (id: number, data: { import_id: number; reconciliation_note: string; mappings: Array<{ source_user_id: string; employee_id: number | null }> }): Promise<{ data: { results: { reconciled: unknown[]; rounding_exceptions: TimeTrackingHistoricalRoundingException[]; errors: TimeTrackingImportResultError[] }; import: TimeTrackingImportData } }> =>
    api.post<{ data: { results: { reconciled: unknown[]; rounding_exceptions: TimeTrackingHistoricalRoundingException[]; errors: TimeTrackingImportResultError[] }; import: TimeTrackingImportData } }>(`/admin/pay_periods/${id}/reconcile_time_tracking_import`, data),
};

/** B-04 server-chosen next action on the client dashboard (payroll.firm_ops). */
export type ClientNextActionKind = 'approve_payroll' | 'send_files' | 'waiting_on_cornerstone' | 'schedule_only' | 'none';

export interface ClientNextAction {
  kind: ClientNextActionKind;
  status?: string;
  status_label?: string;
  can_act?: boolean;
  start_date?: string;
  end_date?: string;
  pay_date?: string | null;
  opens_on?: string;
  run_purpose?: string;
  /** Pay run to open (approval or preview); null when there is none yet. */
  pay_period_id?: number | null;
  /** Pay period files page; null when there is nothing to upload yet. */
  period_ref?: string | null;
  last_submitted_at?: string | null;
  /** send_files with status files_requested: open Cornerstone file requests and their conversation. */
  requested_count?: number;
  thread_id?: number;
  firm_schedule?: FirmScheduleDates | null;
  /** The period's status and whether its pay date is only expected; see clientPeriodState. */
  client_state?: string;
  pay_date_expected?: boolean;
  /** waiting_on_cornerstone: entries the client said they'd send later. */
  still_needed?: { text: string }[];
}

export type ClientAttentionKind = 'payroll_approvals' | 'employee_change_requests' | 'returned_employee_updates' | 'w4_reviews' | 'w9_reviews';

export interface ClientAttentionItem {
  kind: ClientAttentionKind;
  count: number;
  can_act: boolean;
  pay_period_id?: number;
}

/** The next regular payday: a real pay period's date, or (expected) the one the confirmed pay schedule projects. */
export interface ClientNextPayday {
  date: string;
  expected: boolean;
}

/** A file the firm asked for that the client hasn't sent yet; answered in its conversation in Messages. */
export interface ClientOpenFileRequest {
  id: number;
  title: string;
  due_on: string | null;
  thread_id: number;
  employee_name?: string | null;
  payroll_submission_period_label?: string | null;
  requested_at: string;
}

export type ClientDashboardSummary =
  | { enabled: false; next_payday?: ClientNextPayday | null; open_file_requests?: ClientOpenFileRequest[] }
  | {
    enabled: true;
    open_file_requests?: ClientOpenFileRequest[];
    can_act: boolean;
    pending_changes: number;
    attention_items: ClientAttentionItem[];
    next_action?: ClientNextAction;
    accepts_files?: boolean;
    time_zone?: string;
    time_zone_label?: string;
  };

export const clientDashboardApi = {
  /** Answers { enabled: false, next_payday } while payroll.firm_ops is off for the company. */
  summary: (params?: { fields?: 'counts' }, companyId?: number): Promise<{ data: ClientDashboardSummary }> =>
    api.get<{ data: ClientDashboardSummary }>('/client/dashboard_summary', params, { companyId }),
};

export const clientPayPeriodsApi = {
  list: (params?: { status?: string; year?: number; page?: number; per_page?: number; sort?: string; direction?: 'asc' | 'desc'; source?: 'cornerstone'; register_eligible?: boolean }, companyId?: number): Promise<ClientPayrollHistoryResponse> =>
    api.get<ClientPayrollHistoryResponse>('/client/pay_periods', params, { companyId }),
  get: (id: number, companyId?: number): Promise<PayPeriodResponse> =>
    api.get<PayPeriodResponse>(`/client/pay_periods/${id}`, undefined, { companyId }),
  approveReview: (id: number, companyId: number, data: { revision_id: number; acknowledgement: string; notes?: string }) =>
    api.post<{ payroll_review: import('@/types').PayrollReviewPackage }>(`/client/pay_periods/${id}/approve_review`, data, { companyId }),
  requestChanges: (id: number, companyId: number, data: { revision_id: number; note: string }) =>
    api.post<{ payroll_review: import('@/types').PayrollReviewPackage }>(`/client/pay_periods/${id}/request_changes`, data, { companyId }),
  takeBackChangeRequest: (id: number, companyId: number, data: { revision_id: number }) =>
    api.post<{ payroll_review: import('@/types').PayrollReviewPackage }>(`/client/pay_periods/${id}/take_back_change_request`, data, { companyId }),
  previewPdf: (id: number, companyId: number, revisionId: number, part?: 'all_stubs') =>
    api.getBlobWithParams(`/client/pay_periods/${id}/preview_pdf`, { revision_id: revisionId, part }, { companyId }),
  receipt: (id: number, companyId?: number): Promise<{ receipt: PayrollRunReceipt }> =>
    api.get<{ receipt: PayrollRunReceipt }>(`/client/pay_periods/${id}/receipt`, undefined, { companyId }),
  receiptPdf: (id: number, companyId?: number) =>
    api.getBlobWithParams(`/client/pay_periods/${id}/receipt/pdf`, undefined, { companyId }),
  importedPayPeriod: (
    id: number,
    params: { page?: number; per_page?: number },
    companyId: number,
  ): Promise<{ data: ImportedPayPeriodDetail; meta: PaginationMeta }> =>
    api.get<{ data: ImportedPayPeriodDetail; meta: PaginationMeta }>(`/client/imported_pay_periods/${id}`, params, { companyId }),
};

// Timecard OCR import types
export interface TimecardImportPreviewRow {
  csv_name: string;
  regular_hours: string;
  overtime_hours: string;
  total_hours: string;
  flags: string;
  employee_id: number | null;
  employee_name: string | null;
  match_score: number;
}

export interface TimecardImportPreviewResponse {
  preview: TimecardImportPreviewRow[];
  all_employees: { id: number; name: string }[];
  total_rows: number;
  matched: number;
  unmatched: number;
}

export interface TimecardImportMapping {
  employee_id: number;
  regular_hours: number | string;
  overtime_hours: number | string;
}

export interface TimecardImportApplyResponse {
  applied: { employee_id: number; employee_name: string; hours_worked: number; overtime_hours: number }[];
  skipped: { employee_id?: number; employee_name?: string; name?: string; reason: string; code?: string }[];
  errors: { employee_id: number; name?: string; error: string }[];
}

// ──── Full Timecard OCR types ────────────────────────────────
export interface PunchEntryData {
  id: number;
  card_day: number | null;
  date: string | null;
  day_of_week: string | null;
  clock_in: string | null;
  lunch_out: string | null;
  lunch_in: string | null;
  clock_out: string | null;
  in3: string | null;
  out3: string | null;
  hours_worked: number | null;
  confidence: number | null;
  notes: string | null;
  manually_edited: boolean;
  review_state: 'unresolved' | 'approved';
  reviewed_by_name: string | null;
  reviewed_at: string | null;
  needs_attention: boolean;
  blank_day: boolean;
}

export interface ReviewSummary {
  severity: 'critical' | 'warning' | 'info' | 'ok';
  priority_rank: number;
  attention_count: number;
  approved_attention_count: number;
  low_confidence_count: number;
  noted_entry_count: number;
  missing_punch_count: number;
  manual_edit_count: number;
  reason_codes: string[];
}

export interface TimecardData {
  id: number;
  company_id: number;
  pay_period_id: number | null;
  employee_name: string | null;
  period_start: string | null;
  period_end: string | null;
  image_url: string | null;
  preprocessed_image_url: string | null;
  ocr_status: 'pending' | 'processing' | 'complete' | 'failed' | 'reviewed';
  overall_confidence: number | null;
  ocr_error: string | null;
  reviewed_by_name: string | null;
  reviewed_at: string | null;
  applied_employee_id: number | null;
  applied_employee_name: string | null;
  applied_payroll_item_id: number | null;
  applied_to_payroll_at: string | null;
  review_summary: ReviewSummary;
  created_at: string;
  punch_entries: PunchEntryData[];
}

export interface ApplyToPayrollResponse {
  kept_saved_hours?: boolean;
  employee_id: number;
  employee_name: string;
  hours_worked: number;
  overtime_hours: number;
  timecard_id: number;
  payroll_item?: import('@/types').PayrollItem;
  timecard?: TimecardData;
}

export interface TimecardListMeta {
  page: number;
  per_page: number;
  total_count: number;
  total_pages: number;
}

export interface TimecardListResponse {
  timecards: TimecardData[];
  meta: TimecardListMeta;
}

export const timecardsApi = {
  list: (payPeriodId?: number) => {
    const params = payPeriodId ? `?pay_period_id=${payPeriodId}` : '';
    return api.get<TimecardData[]>(`/admin/timecards${params}`);
  },
  listPaginated: (opts: { page?: number; perPage?: number; search?: string; status?: string; payPeriodId?: number }) => {
    const params = new URLSearchParams();
    params.set('page', String(opts.page || 1));
    params.set('per_page', String(opts.perPage || 20));
    if (opts.search) params.set('search', opts.search);
    if (opts.status) params.set('status', opts.status);
    if (opts.payPeriodId) params.set('pay_period_id', String(opts.payPeriodId));
    return api.get<TimecardListResponse>(`/admin/timecards?${params.toString()}`);
  },
  show: (id: number) => api.get<TimecardData>(`/admin/timecards/${id}`),
  upload: async (file: File, payPeriodId?: number) => {
    const formData = new FormData();
    formData.append('image', file);
    if (payPeriodId) formData.append('pay_period_id', String(payPeriodId));
    return api.postForm<TimecardData[]>(`/admin/timecards`, formData);
  },
  update: (id: number, data: Partial<Pick<TimecardData, 'employee_name' | 'period_start' | 'period_end' | 'pay_period_id'>>) =>
    api.patch<TimecardData>(`/admin/timecards/${id}`, { timecard: data }),
  review: (id: number, reviewedByName: string) =>
    api.patch<TimecardData>(`/admin/timecards/${id}/review`, { review: { reviewed_by_name: reviewedByName } }),
  reprocess: (id: number) => api.patch<TimecardData>(`/admin/timecards/${id}/reprocess`),
  delete: (id: number) => api.delete(`/admin/timecards/${id}`),
  applyToPayroll: (id: number, payPeriodId: number, employeeId?: number, wageRateId?: number, confirmHighHours?: ConfirmHighHours) =>
    api.post<ApplyToPayrollResponse>(`/admin/timecards/${id}/apply_to_payroll`, {
      pay_period_id: payPeriodId,
      ...(employeeId ? { employee_id: employeeId } : {}),
      ...(wageRateId ? { wage_rate_id: wageRateId } : {}),
    }, { confirmHighHours }),
};

export interface PayrollIntakeWarning {
  employee_id?: number;
  // Set when a source row names an inactive or terminated worker.
  employee_name?: string;
  employee_status?: string;
  code: string;
  message: string;
  severity: 'info' | 'warning' | 'error' | string;
}

export type PayrollIntakeDisposition = 'pending' | 'included' | 'excluded' | 'deferred' | 'informational';

export interface PayrollIntakeDispositionTarget {
  id: number;
  label: string;
  start_date: string;
  end_date: string;
  pay_date: string;
}

export interface PayrollIntakeDocumentData {
  id: number;
  document_type: 'pasted_text' | 'image' | 'pdf' | 'other';
  source_role: 'pasted_email' | 'email_attachment' | 'revel_hours' | 'supplemental_workbook' | 'cornerstone_workbook' | 'supporting_document' | 'legacy_source' | (string & {});
  position: number;
  filename?: string | null;
  content_type?: string | null;
  byte_size?: number | null;
  sha256?: string | null;
  verification_status: 'verified' | 'failed' | 'legacy_unverified';
  verified_at?: string | null;
  download_path?: string | null;
  metadata?: Record<string, unknown>;
  text_preview?: string | null;
}

export interface PayrollIntakeRowData {
  id: number;
  position: number;
  status: 'pending' | 'ready' | 'needs_review' | 'applied' | 'skipped' | 'failed';
  excluded: boolean;
  disposition: PayrollIntakeDisposition;
  disposition_reason?: string | null;
  dispositioned_at?: string | null;
  dispositioned_by_id?: number | null;
  target_pay_period_id?: number | null;
  source_employee_name: string;
  employee_id: number | null;
  employee_name?: string | null;
  match_method?: string | null;
  match_confidence?: number | null;
  confidence?: number | null;
  week1_hours: number;
  week2_hours: number;
  extracted_total_hours: number;
  regular_hours: number;
  overtime_hours: number;
  pto_hours?: number;
  holiday_hours?: number;
  bonus?: number | null;
  payroll_components?: Array<{
    component_type?: string;
    label: string;
    amount: string | number;
    kind: string;
    tax_treatment: string;
  }>;
  week1_tips: number;
  week2_tips: number;
  reported_tips: number;
  tips_paid_out: number;
  loan_deduction: number;
  warnings: PayrollIntakeWarning[];
  errors: PayrollIntakeWarning[];
  source_payload?: Record<string, unknown>;
  staff_overrides?: Record<string, unknown>;
  applied_payroll_item_id?: number | null;
}

export interface PayrollIntakeImportData {
  id: number;
  company_id: number;
  pay_period_id: number;
  source_type: 'spike_email' | string;
  source_label?: string | null;
  status: 'draft' | 'previewed' | 'reviewed' | 'applied' | 'failed';
  import_hash: string;
  parser_version: string;
  package_id: string;
  package_revision: number;
  package_schema_version: string;
  current: boolean;
  superseded_at?: string | null;
  supersedes_id?: number | null;
  supersedes_package_id?: string | null;
  supersedes_revision?: number | null;
  supersession_reason?: string | null;
  replacement_package_id?: string | null;
  replacement_revision?: number | null;
  evidence_snapshot?: Record<string, unknown>;
  warnings: PayrollIntakeWarning[];
  totals: Record<string, number>;
  error_message?: string | null;
  created_at: string;
  reviewed_at?: string | null;
  applied_at?: string | null;
  documents: PayrollIntakeDocumentData[];
  rows: PayrollIntakeRowData[];
}

export interface PayrollIntakePreviewResponse {
  import: PayrollIntakeImportData;
  duplicate: boolean;
  disposition_targets: PayrollIntakeDispositionTarget[];
}

export interface PayrollIntakeApplyRowPayload {
  id: number;
  include: boolean;
  disposition: PayrollIntakeDisposition;
  disposition_reason?: string | null;
  target_pay_period_id?: number | null;
  employee_id: number | null;
  week1_hours?: number;
  week2_hours?: number;
  regular_hours: number;
  overtime_hours: number;
  pto_hours?: number;
  holiday_hours?: number;
  bonus?: number | null;
  week1_tips?: number;
  week2_tips?: number;
  reported_tips: number;
  tips_paid_out: number;
  loan_deduction?: number;
  acknowledge_warnings?: boolean;
}

export interface PayrollIntakeApplyResponse {
  results: {
    applied: Array<{ row_id: number; employee_id: number; employee_name: string; regular_hours: number; overtime_hours: number; reported_tips: number; tips_paid_out: number }>;
    skipped: Array<{ row_id?: number; employee_id?: number; name?: string; source_employee_name?: string; reason: string; code?: string }>;
    // code: too_many_hours (refused) or high_hours (typed over the file; question is what to confirm).
    errors: Array<{ row_id?: number; employee_id?: number; name?: string; source_employee_name?: string; error: string; code?: string; question?: string }>;
  };
  import: PayrollIntakeImportData;
  pay_period: PayPeriod & { payroll_items?: PayrollItem[] };
}

export const payrollIntakeImportsApi = {
  preview: async (payPeriodId: number, data: { source_type?: string; pasted_text?: string; files?: File[]; supersedes_package_id?: string; supersession_reason?: string }) => {
    const formData = new FormData();
    formData.append('source_type', data.source_type || 'spike_email');
    if (data.pasted_text) formData.append('pasted_text', data.pasted_text);
    if (data.supersedes_package_id) formData.append('supersedes_package_id', data.supersedes_package_id);
    if (data.supersession_reason) formData.append('supersession_reason', data.supersession_reason);
    (data.files || []).forEach((file) => formData.append('files[]', file));
    return api.postForm<PayrollIntakePreviewResponse>(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports/preview`, formData);
  },
  // high_hours_confirmations: row id => the exact regular, overtime and holiday hours staff confirmed.
  apply: (payPeriodId: number, importId: number, data: { rows: PayrollIntakeApplyRowPayload[]; force_overwrite?: boolean; acknowledge_warnings?: boolean; high_hours_confirmations?: Record<string, { regular: number; overtime: number; holiday?: number }> }) =>
    api.post<PayrollIntakeApplyResponse>(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports/${importId}/apply`, data),
  list: (payPeriodId: number) =>
    api.get<{ imports: PayrollIntakeImportData[]; disposition_targets: PayrollIntakeDispositionTarget[] }>(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports`),
  show: (payPeriodId: number, importId: number) =>
    api.get<{ import: PayrollIntakeImportData }>(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports/${importId}`),
  // A PDF comes back as bytes; a workbook as JSON sheet tables.
  previewSource: (payPeriodId: number, importId: number, documentId: number) =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports/${importId}/documents/${documentId}/preview`),
  downloadSource: (payPeriodId: number, importId: number, documentId: number) =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports/${importId}/documents/${documentId}/download`),
  downloadTemplate: (payPeriodId: number, format: 'xlsx' | 'csv', sourceType = 'cornerstone_workbook'): Promise<BlobDownload> =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/payroll_intake_imports/template`, {
      source_type: sourceType,
      file_format: format,
    }),
};

export const punchEntriesApi = {
  create: (timecardId: number, data: Partial<PunchEntryData>) =>
    api.post<PunchEntryData>(`/admin/punch_entries`, { timecard_id: timecardId, punch_entry: data }),
  update: (id: number, data: Partial<PunchEntryData>) =>
    api.patch<PunchEntryData>(`/admin/punch_entries/${id}`, { punch_entry: data }),
};

// CPR-71: Correction response types
export interface VoidPayPeriodResponse {
  pay_period: import('@/types').PayPeriod;
  correction_event: import('@/types').PayPeriodCorrectionEvent;
}

export interface CorrectionRunResponse {
  source_pay_period: import('@/types').PayPeriod;
  correction_run: import('@/types').PayPeriod;
}

export interface CorrectionHistoryResponse {
  pay_period: {
    id: number;
    period_description: string;
    status: string;
    correction_status: string | null;
    voided_at: string | null;
    void_reason: string | null;
    source_pay_period_id: number | null;
    superseded_by_id: number | null;
  };
  correction_events: import('@/types').PayPeriodCorrectionEvent[];
}

// CPR-73: Delete draft correction run response
export interface DeleteDraftCorrectionRunResponse {
  source_pay_period: import('@/types').PayPeriod;
  deleted_correction_run_id: number;
  correction_event: import('@/types').PayPeriodCorrectionEvent;
}

export interface PayrollIntakeFileSlot {
  role: string;
  label: string;
  hint?: string | null;
  accept: string[];
  content_type?: string | null;
  max?: number | null;
  required: boolean;
  required_by_default: boolean;
  waivable?: string | null;
  portal_role?: string | null;
  portal_label?: string | null;
  portal_hint?: string | null;
  supports_link?: boolean;
  template_formats?: Array<'xlsx' | 'csv' | (string & {})>;
  provides: string[];
}

export interface PayrollIntakeDescriptor {
  key: string;
  label: string;
  source_label: string;
  parser_version?: string;
  extraction: string;
  accepts_pasted_text: boolean;
  tracks_reviewed_hours: boolean;
  employee_match: string;
  idempotency?: string;
  reports_overtime: boolean;
  tips_default: 'paid_in_check' | 'already_paid_out' | string;
  overtime_mode: 'source_reports' | 'weekly_split' | 'total_as_regular_warn_over_80' | 'daily_records' | string;
  workweek_alignment: 'aligned' | 'warn_if_offset' | string;
  required_sources: string[];
  files: PayrollIntakeFileSlot[];
  portal: {
    submittable: boolean;
    role_map: Record<string, string>;
  };
}

export interface PayrollIntakeProfile {
  company_id: number;
  as_of: string;
  hours_source: string;
  intake_adapter: string | null;
  settings: {
    tips_default: string;
    overtime_mode: string;
    workweek_alignment: string;
  };
  adapters: PayrollIntakeDescriptor[];
}

// Import types
export interface ImportPackageSource {
  role: 'revel_hours' | 'supplemental_workbook' | string;
  label: string;
  accept?: string[];
  required: boolean;
  present: boolean;
  filename?: string | null;
  // Set when staff can record that this file is not needed this period.
  waiver_label?: string | null;
}

export interface HandEditedHours {
  employee_id: number;
  employee_name: string;
  saved_regular_hours: string;
  saved_overtime_hours: string;
  source_regular_hours: string;
  source_overtime_hours: string;
}

export interface ImportPreviewRow {
  workbook_only?: boolean;
  // Saved hours changed by hand after the last import that these Revel hours would replace.
  hand_edited_hours?: HandEditedHours | null;
  missing_revel_hours_with_deductions?: boolean;
  wage_rate_options?: Array<{ id: number; label: string; rate: number }>;
  selected_wage_rate_id?: number | null;
  wage_rate_default_source?: string;
  wage_rate_default_pay_period_id?: number | null;
  // Equal-rate jobs with no single job in history: hours default to the primary job.
  wage_rate_needs_review?: boolean;
  installment_loan_setup?: InstallmentLoanSetupOffer | null;
  source_row_id: number;
  period_pay_required?: boolean;
  current_period_pay?: string | null;
  period_pay_source?: 'change_workbook' | 'payroll_worksheet' | 'client_changes' | null;
  period_pay_missing?: boolean;
  overwrite_required?: boolean;
  bonus?: number | null;
  current_bonus?: number;
  effective_bonus?: number;
  bonus_keeps_manual?: boolean;
  payroll_setup_only?: boolean;
  employee_id: number;
  employee_name: string;
  employment_type: string;
  pay_rate: number;
  confidence: number;
  matched_name: string;
  regular_hours: number;
  overtime_hours: number;
  // Paid time off from a file that has its own column for it.
  pto_hours?: number | string;
  total_hours: number;
  pdf_employee_name: string | null;
  total_tips: number;
  tips_boh?: number;
  tips_foh?: number;
  tip_pool: string | null;
  loan_deduction: number;
  one_payroll_deduction?: number;
  recurring_loan_deduction?: number;
  installment_beginning_balance?: number;
  installment_new_amount?: number;
  installment_payment?: number;
  installment_estimated_ending_balance?: number;
  loan_reconciliation_matches?: Array<{
    employee_loan_id: number;
    tracking_mode: 'balance_tracked' | 'recurring_no_balance';
    name: string;
    amount: number;
  }>;
  loan_reconciliation_errors?: string[];
  loan_reconciliation_warnings?: string[];
  tips_already_paid?: boolean | null;
  // Where this row's tip treatment came from: the row's own YES/NO
  // ('row_override') or the client's setting (an EffectiveSettings source).
  tip_treatment_source?: string | null;
  payroll_components?: Array<{
    component_type: string;
    label: string;
    amount: number;
    kind: 'addition' | 'deduction' | 'employer_contribution';
    tax_treatment: 'taxable_addition' | 'non_taxable_addition' | 'pre_tax_deduction' | 'post_tax_deduction' | 'employer_contribution';
    category: string;
    reporting_group?: string | null;
    payee_name?: string | null;
    effective_pay_date: string;
    source: string;
    notes?: string | null;
  }>;
}

// What import review offers when the workbook has an installment that Employee Loans doesn't.
export type InstallmentLoanSetupOffer =
  | { action: 'create'; name: string; starting_balance: string; payment_amount: string; first_deduction_date: string;
      beginning_balance: string; new_amount: string; estimated_ending_balance: string; message: string }
  | { action: 'resume'; employee_loan_id: number; name: string; current_balance: string; payment_amount: string | null; message: string };

export interface MosaSourceRow {
  id: number;
  position: number;
  source_employee_name: string;
  employee_id: number | null;
  employee_name?: string | null;
  row_kind: 'matched' | 'unmatched_revel' | 'unmatched_workbook' | string;
  disposition: PayrollIntakeDisposition;
  disposition_reason?: string | null;
  target_pay_period_id?: number | null;
  errors: PayrollIntakeWarning[];
  warnings: PayrollIntakeWarning[];
}

export type ClientChangePrefillRow = {
  change_index: number;
  in_files?: boolean;
  previous_value?: string;
  /** What this kind of change is called; the client's send page uses the same words. */
  label?: string;
  kind: 'owner_pay' | 'extra_hours' | 'paid_leave';
  // paid_leave: the jobs whose rate can pay it, and the one used unless staff choose.
  wage_rate_options?: { id?: number | null; label: string; rate: string }[];
  selected_wage_rate_id?: number | null;
  wage_rate_chosen?: boolean;
  wage_rate_source?: string;
  note?: string;
  requires_pay_decision?: boolean;
  employee_id?: number;
  employee_name?: string;
  amount?: string;
  hours?: string;
  regular_hours?: string;
  overtime_hours?: string;
  workweek?: number;
  workweek_start_date?: string;
  workweek_end_date?: string;
  extra_hours_mode?: 'split' | 'workweek' | 'straight_time';
  is_contractor?: boolean;
  workweeks?: { index: number; start_date: string; end_date: string; label: string }[];
  needs_classification?: boolean;
  fallback_reason?: string;
  baseline_regular_hours?: string;
  baseline_overtime_hours?: string;
  preview_token?: string;
  baseline_line_regular_hours?: string;
  baseline_line_overtime_hours?: string;
  baseline_week1_hours?: string;
  baseline_week2_hours?: string;
  delta_regular_hours?: string;
  delta_overtime_hours?: string;
  resulting_regular_hours?: string;
  resulting_overtime_hours?: string;
  gross_pay_delta?: string;
  employee_wage_rate_id?: number;
  wage_rate_label?: string;
  wage_rate?: string;
  error?: string;
  overwrite_required?: boolean;
  saved_regular_hours?: string;
  saved_overtime_hours?: string;
  saved_period_pay?: string;
  workbook_period_pay?: string;
  pay_conflict?: boolean;
};

export type ClientChangePrefill = {
  submission_id: number;
  revision: number;
  manual_review_warnings?: string[];
  earlier_extra_hours?: { employee_id: number; employee_name: string; hours: string; keep_counts: number[] }[];
  earlier_paid_leave?: { employee_id: number; employee_name: string; hours: string }[];
  /** People whose paycheck was changed after the client's paid time off was added, when the client has changed those hours too. */
  changed_paid_leave?: { employee_id: number; employee_name: string; had_sent: string; sends_now: string; on_paycheck: string }[];
  rows: ClientChangePrefillRow[];
};

export interface ImportSourceDocument {
  id: number;
  source_role: string;
  filename: string;
  content_type: string;
  byte_size: number;
  sha256?: string | null;
}

export interface ImportPreviewResponse {
  // The pay rates this review shows; sent back so an import never uses others.
  rates_shown?: string;
  // Who may set up a loan from the review follows the Employee Loans screen.
  loan_setup?: { allowed: boolean; reason: string | null };
  client_change_prefill?: ClientChangePrefill | null;
  pending_change_prefill?: ClientChangePrefill | null;
  pending_portal_source?: { submission_id: number; revision: number; period_id: number; workbook_choice?: 'attach' | 'link' | 'none' | null; changes_link_url?: string | null; notes?: string | null; no_changes: boolean; changes: import('./payrollSubmissions').ChangeRow[] } | null;
  portal_source?: {
    selection_id: number; submission_id: number; revision: number; period_id: number; current: boolean;
    superseded_reason?: string; notes?: string; changes_link_url?: string; no_changes: boolean;
    workbook_choice?: 'attach' | 'link' | 'none' | null;
    staff_workbook?: { document_id: number; filename: string; sha256: string; attached_by_name: string; attached_at: string } | null;
    changes: import('./payrollSubmissions').ChangeRow[];
  } | null;
  import_id: number;
  duplicate?: boolean;
  pay_period?: { start_date: string; end_date: string };
  source_package: {
    id: number;
    source_type?: string;
    package_id: string;
    package_revision: number;
    package_schema_version: string;
    current: boolean;
    superseded_at?: string | null;
    supersedes_package_id?: string | null;
    supersedes_revision?: number | null;
    supersession_reason?: string | null;
    replacement_package_id?: string | null;
    replacement_revision?: number | null;
    verified_source_count: number;
    source_count: number;
    // Retained files shown beside import review (Revel PDF, change workbook).
    documents?: ImportSourceDocument[];
    disposition_targets: PayrollIntakeDispositionTarget[];
    // Which files this client needs before the package can be applied.
    sources?: ImportPackageSource[];
    complete?: boolean;
  };
  preview: {
    matched: ImportPreviewRow[];
    unmatched_pdf_names: string[];
    unmatched_excel_names: string[];
    duplicate_employee_matches: {
      employee_id: number;
      employee_name: string;
      source_names: string[];
    }[];
    low_confidence_matches: {
      source: string;
      source_name: string;
      employee_id: number;
      employee_name: string;
      confidence: number;
    }[];
    pdf_count: number;
    excel_count: number;
    matched_count: number;
    can_apply: boolean;
    tips_paid_out_from_tips: boolean;
    // True once a tip choice is saved for an older MoSa workbook (at upload or in the review).
    tip_treatment_confirmed?: boolean;
    /** client_setting: answered by the client's saved tips setting; review or upload: chosen by staff. */
    tip_treatment_confirmed_source?: string | null;
    source_warnings?: { code: string; message: string; severity: string }[];
    source_rows: MosaSourceRow[];
  };
}

export interface ImportApplyResponse {
  results: {
    success: { employee_id: number; name: string }[];
    skipped?: { employee_id: number; name?: string; reason: string; code?: string }[];
    errors: { employee_id: number; name: string; error: string }[];
  };
  pay_period: PayPeriod & { payroll_items?: PayrollItem[] };
}

// Payroll Items (Admin API)
export interface PayrollItemsListResponse {
  payroll_items: PayrollItem[];
  summary: {
    total_gross: number;
    total_federal: number;
    total_social_security: number;
    total_medicare: number;
    total_guam: number;
    total_deductions: number;
    total_net: number;
    employee_count: number;
  };
}

export const payrollItemsApi = {
  list: (payPeriodId: number) =>
    api.get<PayrollItemsListResponse>(`/admin/pay_periods/${payPeriodId}/payroll_items`),
  get: (payPeriodId: number, id: number, companyId?: number): Promise<{ payroll_item: PayrollItem }> =>
    api.get<{ payroll_item: PayrollItem }>(`/admin/pay_periods/${payPeriodId}/payroll_items/${id}`, undefined, { companyId }),
  // expectedImportId: the import review saving this row. The server refuses
  // the write if that review is no longer current or pay was already entered.
  create: (payPeriodId: number, data: Partial<PayrollItem> & { employee_id: number; auto_calculate?: boolean }, options: { expectedImportId?: number; fitOverrideReason?: string; confirmHighHours?: ConfirmHighHours } = {}) =>
    api.post<{ payroll_item: PayrollItem }>(`/admin/pay_periods/${payPeriodId}/payroll_items`, { employee_id: data.employee_id, payroll_item: data, auto_calculate: data.auto_calculate, expected_import_id: options.expectedImportId, fit_override_reason: options.fitOverrideReason }, { confirmHighHours: options.confirmHighHours }),
  update: (payPeriodId: number, id: number, data: Partial<PayrollItem> & { auto_calculate?: boolean; wage_rate_hours?: PayrollItemWageRateHours[] }, options: { expectedImportId?: number; fitOverrideReason?: string; confirmHighHours?: ConfirmHighHours } = {}) =>
    api.patch<{ payroll_item: PayrollItem }>(`/admin/pay_periods/${payPeriodId}/payroll_items/${id}`, { payroll_item: data, auto_calculate: data.auto_calculate, expected_import_id: options.expectedImportId, fit_override_reason: options.fitOverrideReason }, { confirmHighHours: options.confirmHighHours }),
  delete: (payPeriodId: number, id: number) =>
    api.delete<void>(`/admin/pay_periods/${payPeriodId}/payroll_items/${id}`),
  recalculate: (payPeriodId: number, id: number) =>
    api.post<{ payroll_item: PayrollItem }>(`/admin/pay_periods/${payPeriodId}/payroll_items/${id}/recalculate`),
  /** Clears certified pay from a paycheck (audited, reason required); works with certified payroll on or off. */
  resetCertifiedPay: (payPeriodId: number, id: number, reason: string, companyId?: number) =>
    api.post<{ payroll_item: PayrollItem }>(`/admin/pay_periods/${payPeriodId}/payroll_items/${id}/reset_certified_pay`, { reason }, { companyId }),
  /** Removes workers' certified hours from a draft or calculated run (audited, reason required). */
  discardCertifiedHours: (payPeriodId: number, employeeIds: number[], reason: string, companyId?: number) =>
    api.post<{ removed: number }>(`/admin/pay_periods/${payPeriodId}/discard_certified_hours`, { employee_ids: employeeIds, reason }, { companyId }),
  updatePaymentMethod: (payPeriodId: number, id: number, method: import('@/types').PaymentDeliveryMethod, options?: { reason?: string; confirm_not_paid?: boolean; update_employee_default?: boolean; retire_existing_check?: boolean; confirm_check_cancelled?: boolean; cancellation_evidence_reference?: string; expected_check_number?: string | null }, companyId?: number) =>
    api.patch<{ payroll_item: PayrollItem; pay_period_status: string; payment_method_review?: { reapproval_pay_period_ids: number[] } }>(
      `/admin/pay_periods/${payPeriodId}/payroll_items/${id}/payment_method`,
      { payment_delivery_method: method, ...options },
      { companyId },
    ),
};

// Time Entries
export const timeEntriesApi = {
  list: (companyId: number, employeeId: number, payPeriodId?: number) =>
    api.get<TimeEntry[]>(`/companies/${companyId}/employees/${employeeId}/time_entries`, { pay_period_id: payPeriodId }),
  create: (companyId: number, employeeId: number, data: Partial<TimeEntry>) =>
    api.post<TimeEntry>(`/companies/${companyId}/employees/${employeeId}/time_entries`, { time_entry: data }),
  update: (companyId: number, employeeId: number, id: number, data: Partial<TimeEntry>) =>
    api.patch<TimeEntry>(`/companies/${companyId}/employees/${employeeId}/time_entries/${id}`, { time_entry: data }),
  delete: (companyId: number, employeeId: number, id: number) =>
    api.delete<void>(`/companies/${companyId}/employees/${employeeId}/time_entries/${id}`),
};

// Dashboard & Reports (Admin API)
export interface DashboardResponse {
  stats: {
    total_employees: number;
    active_employees: number;
    current_pay_period: {
      id: number;
      period_description: string;
      pay_date: string;
      status: string;
      run_purpose?: string;
      next_action?: string;
      blocker?: string | null;
      employee_count: number;
      total_gross: number;
      total_net: number;
    } | null;
    last_regular_payroll?: DashboardResponse['stats']['recent_payrolls'][number] | null;
    last_adjustment_payroll?: DashboardResponse['stats']['recent_payrolls'][number] | null;
    ytd_totals: {
      year: number;
      gross_pay: number;
      withholding_tax: number;
      social_security_tax: number;
      medicare_tax: number;
      retirement: number;
      net_pay: number;
      payroll_count: number;
      imported_payroll_count: number;
      imported_opening_summary_count: number;
      /** This year's payroll cost: the annual summary's row for this year (older servers leave it out). */
      total_payroll_cost?: number;
    };
    recent_payrolls: {
      key?: string;
      record_type?: 'native' | 'imported';
      run_purpose?: string;
      id: number;
      start_date?: string;
      end_date?: string;
      period_description: string;
      pay_date: string;
      employee_count: number;
      total_net: number;
      /** The payday page's "Total payroll cost"; null when a saved line can't be read. */
      total_payroll_cost?: string | null;
      source?: {
        system: string;
        label: string;
        detail?: string;
        locked: boolean;
      };
    }[];
  };
}

export interface PayrollReportReviewWarning {
  code: string;
  message: string;
  payroll_item_id: number;
  employee_id: number;
}

export interface PayrollRegisterReport {
  report: {
    review_warnings?: PayrollReportReviewWarning[];
    type: string;
    simple_payroll_register_enabled: boolean;
    register_review?: Array<{ severity: string; employee?: string; issue: string; detail?: string }>;
    meta: {
      company_name?: string;
      generated_at?: string;
      report_description?: string;
      provisional?: boolean;
      payroll_status_note?: string | null;
    };
    source?: {
      system: 'cornerstone' | 'quickbooks_online' | 'prior_provider';
      label: string;
      locked: boolean;
      statement: string;
      import_batch_id?: number;
      locked_at?: string | null;
      locked_by_name?: string | null;
    };
    pay_period: {
      key?: string;
      id: number;
      record_type?: 'native' | 'imported';
      start_date: string;
      end_date: string;
      pay_date: string;
      status: string;
      approval_marker?: "Override";
    };
    lifecycle: {
      calculated?: { timestamp?: string | null; actor_name?: string | null };
      approved?: { timestamp?: string | null; actor_name?: string | null };
      committed?: { timestamp?: string | null; actor_name?: string | null };
    };
    summary: {
      employee_count: number;
      contractor_count?: number;
      /** Combined hours (regular + OT + holiday + PTO), as in ytd_summary. */
      total_hours?: number;
      worked_hours?: number;
      combined_hours?: number;
      total_overtime_hours?: number;
      total_gross: number;
      total_reported_tips?: number;
      total_tips_paid_out?: number;
      total_custom_earnings?: number;
      total_payroll_adjustment_taxable_additions?: number;
      total_payroll_adjustment_non_taxable_additions?: number;
      total_payroll_adjustment_pre_tax_deductions?: number;
      total_payroll_adjustment_post_tax_deductions?: number;
      total_payroll_field_taxable_additions?: number;
      total_payroll_field_non_taxable_additions?: number;
      total_payroll_field_pre_tax_deductions?: number;
      total_payroll_field_post_tax_deductions?: number;
      total_payroll_field_employer_contributions?: number;
      total_withholding: number;
      total_additional_withholding?: number;
      total_social_security: number;
      total_medicare: number;
      total_retirement: number;
      total_bonus?: number;
      total_straight_loan_deductions?: number;
      total_installment_loan_payments?: number;
      total_loan_payments?: number;
      total_employer_contributions?: number;
      total_employer_payroll_cost?: number;
      total_custom_deductions?: number;
      total_deductions: number;
      total_net: number;
      contractor_total_gross?: number;
      contractor_total_net?: number;
    };
    payroll_fields?: PayrollFieldsDisclosure;
    payroll_adjustments?: PayrollAdjustmentsDisclosure;
    employees: Array<PayrollItem & {
      total_retirement_payment?: number;
      non_taxable_additions_total?: number;
      payroll_adjustment_non_taxable_additions_total?: number;
      payroll_field_non_taxable_additions_total?: number;
      traditional_retirement_total?: number;
      roth_retirement_total?: number;
      historical_loan_deductions_unclassified?: number;
      straight_loan_deduction?: number;
      installment_loan_payment?: number;
      employer_contributions_total?: number;
      employer_payroll_cost?: number;
    }>;
    contractors: Array<PayrollItem & {
      total_retirement_payment?: number;
      non_taxable_additions_total?: number;
      payroll_adjustment_non_taxable_additions_total?: number;
      payroll_field_non_taxable_additions_total?: number;
      traditional_retirement_total?: number;
      roth_retirement_total?: number;
      historical_loan_deductions_unclassified?: number;
      straight_loan_deduction?: number;
      installment_loan_payment?: number;
      employer_contributions_total?: number;
      employer_payroll_cost?: number;
    }>;
    simple_register?: {
      columns: Array<{
        key: string;
        label: string;
        hint: string;
        format: 'count' | 'text' | 'number' | 'currency';
        calculated: boolean;
      }>;
      pay_period_information: Array<{ label: string; value: string | number | null }>;
      rows: Array<Record<string, string | number | null>>;
      total: Record<string, string | number | null>;
      review: Array<{
        severity: 'OK' | 'Info' | 'Review';
        employee: string | null;
        issue: string;
        detail: string | null;
      }>;
    };
  };
}

export interface PayrollReportPeriod {
  basis: 'pay_date';
  start_date: string;
  end_date: string;
  year: number | null;
  custom: boolean;
  all_time?: boolean;
  label: string;
  quarter?: number | null;
}

export interface PayrollFieldDisclosureEntry {
  payroll_item_field_entry_id?: number | null;
  payroll_field_definition_id?: number | null;
  payroll_item_id?: number;
  pay_period_id?: number;
  pay_date?: string;
  period_description?: string;
  employee_id?: number;
  employee_name?: string;
  employment_type?: string;
  label: string;
  kind: string;
  tax_treatment: string;
  category: string;
  reporting_group: string;
  source?: string;
  employee_paid: boolean;
  employer_paid: boolean;
  amount: number | string;
  employee_count?: number;
  pay_period_count?: number;
}

export interface PayrollFieldsDisclosure {
  totals: PayrollFieldDisclosureEntry[];
  entries?: PayrollFieldDisclosureEntry[];
  treatment_totals: Record<string, number | string>;
}

export interface PayrollAdjustmentDisclosureEntry {
  payroll_item_id?: number;
  position?: number;
  pay_period_id?: number;
  pay_date?: string;
  period_description?: string;
  employee_id?: number;
  employee_name?: string;
  employment_type?: string;
  label: string;
  treatment: string;
  kind: 'addition' | 'deduction';
  source: 'employee_default' | 'manual' | 'legacy_snapshot';
  employee_paid: boolean;
  employer_paid: false;
  amount: number | string;
  notes?: string | null;
  employee_count?: number;
  pay_period_count?: number;
}

export interface PayrollAdjustmentsDisclosure {
  totals: PayrollAdjustmentDisclosureEntry[];
  entries?: PayrollAdjustmentDisclosureEntry[];
  treatment_totals: Record<string, number | string>;
}

export interface PayrollSourceSummary {
  mode: 'committed_cornerstone_only' | 'locked_quickbooks_plus_committed_cornerstone' | 'locked_historical_plus_committed_cornerstone';
  source_statement: string;
  cornerstone: {
    payroll_count: number;
    paycheck_count: number;
  };
  quickbooks: {
    payroll_count: number;
    paycheck_count: number;
    record_count: number;
    opening_summary_count: number;
    excluded_unlinked_paycheck_count: number;
    excluded_unlinked_gross_pay: number;
    excluded_unlinked_net_pay: number;
  };
  prior_provider?: PayrollSourceSummary['quickbooks'];
  adjustments: {
    count: number;
    gross_pay_delta: number;
    net_pay_delta: number;
  };
  /**
   * bridge_window_paycheck_count: native paychecks dated inside an applied opening balance;
   * bridge_window_w2_blocking_count: those that block W-2GU (not contractors). Present only when any.
   */
  source_overlap?: { employee_pay_date_count: number; bridge_window_paycheck_count?: number; bridge_window_w2_blocking_count?: number };
  historical_ytd_bridge: {
    applied: boolean;
    tax_years: number[];
    through_pay_date?: string | null;
    through_period_end?: string | null;
    /** Where the totals' imported figures come from. */
    totals_basis?: 'historical_ytd_bridge' | 'as_imported' | 'mixed' | null;
  };
}

export interface EmployeePayHistoryRecord {
  stub_corrected?: boolean;
  period_start?: string;
  period_end?: string;
  total_hours?: number;
  hours_basis?: 'saved_payroll_item' | 'signed_payroll_correction';
  payment_evidence?: { status: 'issued' | 'printed' | 'prepared' | 'unissued' | 'voided'; label: string; effective_on: string | null };
  key: string;
  record_type: 'native' | 'imported' | 'adjustment';
  payroll_item_id: number | null;
  pay_period_id: number | null;
  historical_pay_period_id: number | null;
  historical_paycheck_id?: number | null;
  historical_adjustment_id?: number | null;
  pay_date: string;
  period_description: string;
  scheduled_hours: number | null;
  hours_worked: number | null;
  overtime_hours: number | null;
  holiday_hours: number | null;
  pto_hours: number | null;
  reported_tips: number;
  tips_paid_out: number;
  bonus: number;
  custom_earnings_total?: number;
  gross_pay: number;
  /** Imported rows: the non-taxable reimbursements included in gross_pay as imported. */
  non_taxable_pay?: number;
  /** Income tax as the pay stub prints it, without W-4 4c. */
  withholding_tax: number;
  additional_withholding?: number;
  total_income_tax_withheld?: number;
  social_security_tax: number;
  medicare_tax: number;
  custom_deductions_total?: number;
  total_deductions: number;
  net_pay: number;
  check_number: string | null;
  payment_delivery_method?: import('@/types').PaymentDeliveryMethod;
  payment_method_label?: string;
  payment_method?: string | null;
  reason?: string;
  /** Imported rows: the figures as imported; recorded adjustments are separate rows. */
  as_imported?: boolean;
  basis_label?: string;
  source: {
    system: 'cornerstone' | 'quickbooks_online' | 'prior_provider' | 'historical_adjustment';
    label: string;
    locked: boolean;
  };
  capabilities: { view: boolean; edit: boolean };
}

export interface EmployeePayrollSummary {
  employee_id?: number;
  first_name?: string;
  last_name?: string;
  name?: string;
  employment_type?: string;
  status?: string;
  year?: number;
  payroll_count: number;
  imported_payroll_count: number;
  imported_opening_summary_count: number;
  /** Combined hours, as on pay stubs and pay history rows. */
  total_hours?: number;
  /** Regular hours only. */
  worked_hours?: number;
  combined_hours?: number;
  gross_pay: number;
  custom_earnings_total: number;
  payroll_field_taxable_additions_total: number;
  payroll_field_non_taxable_additions_total: number;
  payroll_field_pre_tax_deductions_total: number;
  payroll_field_post_tax_deductions_total: number;
  payroll_field_employer_contributions_total: number;
  /** Total withheld: income tax plus W-4 4c. */
  withholding_tax: number;
  base_withholding_tax?: number;
  additional_withholding?: number;
  social_security_tax: number;
  medicare_tax: number;
  retirement: number;
  roth_retirement: number;
  tips: number;
  tips_paid_out: number;
  bonus: number;
  total_deductions: number;
  custom_deductions_total: number;
  net_pay: number;
}

export interface EmployeePayHistoryReport {
  review_warnings?: PayrollReportReviewWarning[];
  period: PayrollReportPeriod;
  employee: { id: number; name: string; employment_type: string; pay_rate: number };
  history: EmployeePayHistoryRecord[];
  ytd: EmployeePayrollSummary;
  summary: EmployeePayrollSummary;
  source_summary: PayrollSourceSummary;
  payroll_fields: PayrollFieldsDisclosure;
}

export interface PayrollReportPeriodParams {
  [key: string]: string | number | boolean | undefined;
  year?: number;
  start_date?: string;
  end_date?: string;
  all_time?: boolean;
  include_zero_pay?: boolean;
  pay_run_key?: string;
}

export interface TaxSummaryReport {
  report: {
    type: string;
    period: PayrollReportPeriod;
    source?: { label: string; statement?: string | null };
    totals: {
      gross_wages: number;
      withholding_tax: number;
      base_withholding_tax?: number;
      additional_withholding?: number;
      social_security_employee: number;
      social_security_employer: number;
      medicare_employee: number;
      medicare_employer: number;
      total_employment_taxes: number;
    };
    pay_periods_included: number;
    employee_count: number;
    payroll_fields: PayrollFieldsDisclosure;
  };
}

export interface YtdSummaryReport {
  report: {
    review_warnings?: PayrollReportReviewWarning[];
    type: string;
    meta?: { company_name?: string; provisional?: boolean; payroll_status_note?: string | null };
    year: number | null;
    period: PayrollReportPeriod;
    included_payroll_runs?: Array<{
      key: string;
      source: string;
      status: string;
      work_period_start: string;
      work_period_end: string;
      pay_date: string;
    }>;
    employee_visibility?: { include_zero_pay: boolean; active_zero_pay_count: number; displayed_count: number };
    employees: {
      employee_id: number;
      first_name: string;
      last_name: string;
      name: string;
      employment_type: string;
      status: string;
      payroll_count?: number;
      total_hours?: number;
      worked_hours?: number;
      combined_hours?: number;
      total_overtime_hours?: number;
      gross_pay: number;
      non_taxable_additions_total?: number;
      bonus?: number;
      straight_loan_deductions?: number;
      installment_loan_payments?: number;
      historical_loan_deductions_unclassified?: number;
      health_insurance_deductions?: number;
      source_labeled_after_tax_401k_in_pretax_bucket?: number;
      employer_social_security_tax?: number;
      employer_medicare_tax?: number;
      other_employer_taxes?: number;
      employer_taxes_total?: number;
      employer_traditional_401k_match?: number;
      employer_roth_401k_match?: number;
      other_employer_contributions?: number;
      employer_contributions?: number;
      employer_taxes_and_contributions_total?: number;
      employer_payroll_cost?: number;
      custom_earnings_total?: number;
      payroll_field_taxable_additions_total?: number;
      payroll_field_non_taxable_additions_total?: number;
      payroll_field_pre_tax_deductions_total?: number;
      payroll_field_post_tax_deductions_total?: number;
      payroll_field_employer_contributions_total?: number;
      withholding_tax: number;
      social_security_tax: number;
      medicare_tax: number;
      retirement: number;
      roth_retirement?: number;
      total_deductions?: number;
      custom_deductions_total?: number;
      net_pay: number;
      component_values?: Record<string, number | string>;
    }[];
    company_totals: null | {
      year: number;
      total_hours?: number;
      worked_hours?: number;
      combined_hours?: number;
      total_overtime_hours?: number;
      gross_pay: number;
      non_taxable_additions_total?: number;
      bonus?: number;
      straight_loan_deductions?: number;
      installment_loan_payments?: number;
      historical_loan_deductions_unclassified?: number;
      health_insurance_deductions?: number;
      source_labeled_after_tax_401k_in_pretax_bucket?: number;
      employer_social_security_tax?: number;
      employer_medicare_tax?: number;
      other_employer_taxes?: number;
      employer_taxes_total?: number;
      employer_traditional_401k_match?: number;
      employer_roth_401k_match?: number;
      other_employer_contributions?: number;
      employer_contributions?: number;
      employer_taxes_and_contributions_total?: number;
      employer_payroll_cost?: number;
      custom_earnings_total?: number;
      payroll_field_taxable_additions_total?: number;
      payroll_field_non_taxable_additions_total?: number;
      payroll_field_pre_tax_deductions_total?: number;
      payroll_field_post_tax_deductions_total?: number;
      payroll_field_employer_contributions_total?: number;
      withholding_tax: number;
      social_security_tax: number;
      medicare_tax: number;
      retirement: number;
      roth_retirement?: number;
      total_deductions?: number;
      custom_deductions_total?: number;
      net_pay: number;
      payroll_count: number;
    };
    source_summary: PayrollSourceSummary;
    payroll_fields: PayrollFieldsDisclosure;
    payroll_adjustments?: PayrollAdjustmentsDisclosure;
    historical_deductions?: {
      source_bucket_totals: Array<{ source: string; treatment: string; amount: number }>;
      classification_note: string;
    };
    component_columns?: Array<{ key: string; label: string; short_label: string; identity_label: string; source_group?: 'quickbooks_history' | 'prior_provider_history' | 'historical_adjustment' | 'cornerstone_field' | 'cornerstone_adjustment'; treatment: string }>;
  };
}

export interface YtdSummaryParams {
  [key: string]: string | number | boolean | undefined;
  year?: number;
  start_date?: string;
  end_date?: string;
  search?: string;
  employment_type?: string;
  status?: string;
  include_zero_pay?: boolean;
  pay_run_key?: string;
  sort_by?: 'name' | 'employment_type' | 'status' | 'gross_pay' | 'custom_earnings_total' | 'withholding_tax' | 'social_security_tax' | 'medicare_tax' | 'retirement' | 'total_deductions' | 'custom_deductions_total' | 'net_pay';
  sort_direction?: 'asc' | 'desc';
}

export interface AnnualPayrollSummaryRow {
  year: number;
  payroll_count: number;
  paycheck_count: number;
  employee_count: number;
  cornerstone_payroll_count: number;
  cornerstone_paycheck_count: number;
  /** The first payday counted that the firm ran here (YYYY-MM-DD). */
  first_cornerstone_pay_date?: string | null;
  quickbooks_payroll_count: number;
  quickbooks_paycheck_count: number;
  quickbooks_record_count: number;
  opening_summary_count: number;
  adjustment_count: number;
  excluded_unlinked_paycheck_count: number;
  excluded_unlinked_gross_pay: number;
  excluded_unlinked_net_pay: number;
  /** Paychecks whose employer contributions history can't settle; each possible copy counted once. */
  unconfirmed_employer_paycheck_count?: number;
  hours: number;
  gross_pay: number;
  non_taxable_pay: number;
  adjusted_gross: number;
  pretax_deductions: number;
  employee_taxes: number;
  after_tax_deductions: number;
  net_pay: number;
  employer_taxes: number;
  employer_contributions: number;
  total_payroll_cost: number;
}

export interface AnnualPayrollSummaryReport {
  report: {
    type: 'annual_payroll_summary';
    meta: {
      company_id: number;
      company_name: string;
      generated_at: string;
      period_basis: 'pay_date';
    };
    source_statement: string;
    years: AnnualPayrollSummaryRow[];
    totals: Omit<AnnualPayrollSummaryRow, 'year'> & { year_count: number };
  };
  /** "This year" by the payroll business clock, as the home page uses it. */
  current_year?: number;
}

export interface OfficialFormTemplateStatus {
  available: boolean;
  supported_tax_years: number[];
  message: string | null;
}

export interface Form941GuReport {
  official_form_template?: OfficialFormTemplateStatus;
  meta: {
    report_type: string;
    company_id: number;
    company_name: string;
    ein: string;
    year: number;
    quarter: number;
    quarter_label: string;
    quarter_start: string;
    quarter_end: string;
    generated_at: string;
    pay_periods_included: number;
    caveats: string[];
  };
  filing_readiness: {
    status: 'draft';
    ready_to_file: false;
    message: string;
    blockers: string[];
  };
  employer_info: {
    name: string;
    ein: string;
    address: string;
  };
  lines: {
    line1_employee_count: number;
    line2_wages_tips_other: number | null;
    line3_fit_withheld: number | null;
    line5a_ss_wages: number;
    line5a_ss_combined_tax: number;
    line5b_ss_tips: number;
    line5b_ss_tips_combined_tax: number;
    line5c_medicare_wages: number;
    line5c_medicare_combined_tax: number;
    line5d_add_medicare_wages: number;
    line5d_add_medicare_tax: number;
    line5e_total_ss_medicare: number;
    line6_total_taxes_before_adj: number;
    line7_adj_fractions_cents: number | null;
    line8_adj_sick_pay: number | null;
    line9_adj_tips_group_life: number | null;
    line10_total_taxes_after_adj: number;
    line11_nonrefundable_credits: number | null;
    line12_total_after_credits: number;
    line13_total_deposits: number | null;
    line14_balance_due_or_overpayment: number | null;
  };
  tax_detail: {
    gross_wages: number;
    reported_tips: number;
    fit_withheld: number | null;
    guam_withholding_for_w1: number;
    ss_employee: number;
    ss_employer: number;
    ss_wages_combined: number;
    ss_tips_combined: number;
    ss_combined: number;
    medicare_employee: number;
    medicare_employer: number;
    medicare_combined: number;
    additional_medicare_employee: number;
    total_employee_taxes: number;
    total_employer_taxes: number;
  };
  withholding_reconciliation?: {
    method: string;
    rounding: string;
    expected_employee_ss: number;
    expected_employee_base_medicare: number;
    expected_employee_additional_medicare: number;
    expected_employee_total: number;
    recorded_employee_total: number;
    employee_difference: number;
    line7_suggestion: number | null;
    recorded_employer_total: number;
    recorded_total_liability: number;
    recorded_liability_residual: number;
    requires_review: boolean;
    explanation: string;
  };
  monthly_liability: {
    month: string;
    month_start: string;
    month_end: string;
    fit_withheld: number | null;
    guam_withholding_for_w1?: number;
    ss_combined: number;
    ss_tips_combined: number;
    medicare_combined: number;
    add_medicare_tax: number;
    total_liability: number;
  }[];
}

export type FederalDepositBasis = 'filed_941' | 'form_944' | 'new_employer';

export interface FederalDepositEvidence {
  line12: string;
  source: string;
}

export interface FederalDepositDeterminationInput {
  basis: FederalDepositBasis;
  basis_source: string | null;
  employer_started_on: string | null;
  form_944_line9: string | null;
  lookback_quarters: Record<string, FederalDepositEvidence>;
  next_day_trigger_on: string | null;
  next_day_trigger_source: string | null;
  prior_year_trigger_on: string | null;
  prior_year_no_trigger: boolean;
  prior_year_trigger_source: string | null;
  prior_quarter_overrides: Record<string, FederalDepositEvidence>;
}

export interface FederalDepositDetermination extends FederalDepositDeterminationInput {
  schedule: 'monthly' | 'semiweekly' | null;
  confirmed: boolean;
  reviewed_at: string | null;
  reviewed_by: string | null;
  lock_version: number;
  last_edited_by_current_user: boolean;
  needs_second_review: boolean;
  can_record_second_review: boolean;
}

export interface QuarterlyCompliancePacketReport {
  employee_completeness?: import('@/types').FilingEmployeeCompleteness;
  official_form_template?: OfficialFormTemplateStatus;
  meta: {
    report_type: string;
    company_name: string;
    ein: string;
    company_address_line1?: string | null;
    company_address_line2?: string | null;
    company_city?: string | null;
    company_state?: string | null;
    company_zip?: string | null;
    year: number;
    quarter: number;
    quarter_label: string;
    quarter_start: string;
    quarter_end: string;
    period_basis: string;
    generated_at: string;
    pay_periods_included: number;
    source_summary: {
      cornerstone: { pay_period_count: number; payroll_item_count: number };
      quickbooks: { pay_period_count: number; record_count: number; opening_summary_count_excluded: number };
    };
    document_status: 'draft_not_filed';
  };
  due_dates: {
    official_due_date: string;
    internal_target_date: string;
    form_500_policy: string;
    notes: string[];
  };
  source_rules: {
    guam_track: string;
    federal_track: string;
    form_941_guam_lines_2_3: string;
    schedule_b: string;
    imported_payroll: string;
  };
  workflow?: {
    id: number;
    status: string;
    assigned_to: string | null;
    reviewed_by: string | null;
    reviewed_at: string | null;
    notes: string | null;
    tasks: QuarterlyComplianceTask[];
  } | null;
  pay_periods: {
    id: number | string;
    source: 'cornerstone' | 'quickbooks' | 'prior_provider';
    read_only: boolean;
    payment_status?: 'paid_before_cornerstone';
    record_type?: string;
    start_date: string | null;
    end_date: string | null;
    pay_date: string;
    employee_count: number;
    gross_pay: number;
    net_pay: number;
    deductions: number;
    guam_withholding: number;
    social_security_tax: number;
    medicare_tax: number;
    employer_social_security_tax: number;
    employer_medicare_tax: number;
    federal_941_liability: number;
  }[];
  form_500: {
    policy: string;
    total_guam_withholding: number;
    historical_payroll_excluded: boolean;
    excluded_historical_withholding: number;
    historical_exclusion_note: string;
    deposits: {
      pay_period_id: number;
      pay_date: string;
      quarter_ending: string;
      amount: number | null;
      expected_amount: number;
      status: string;
      payment_date: string | null;
      confirmation_number: string | null;
      receipt_attached: boolean;
      notes?: string | null;
    }[];
    total_confirmed_payments?: number;
    unconfirmed_amount_count?: number;
    unreconciled_balance?: number;
  };
  w1: {
    filing_channel: string;
    quarter_ending_month: number;
    quarter_ending_year: number;
    total_guam_withholding: number;
    daily_liabilities: { pay_date: string; month: number; amount: number }[];
    monthly_liabilities: { month: string; month_number: number; amount: number }[];
    credits_adjustments: number | null;
    balance_due_or_overpayment: number | null;
    filing_status: string;
    tie_out: { label: string; expected: number; actual: number; difference: number; status: string };
    filing_steps: string[];
  };
  swica: {
    filing_channel: string;
    filing_status: string;
    employees: {
      employee_id: number;
      name: string;
      ssn_last_four: string | null;
      status: string;
      termination_date: string | null;
      gross_pay: number;
      net_pay: number;
      deductions: number;
      swica_wages: number;
      reported_tips: number;
      non_taxable_pay: number;
      guam_withholding: number;
      social_security_tax: number;
      employer_social_security_tax: number;
      medicare_tax: number;
      employer_medicare_tax: number;
      federal_941_liability: number;
      social_security_wages: number;
      social_security_tips: number;
      medicare_wages_tips: number;
      pay_dates: string[];
    }[];
    totals: { employee_count: number; total_wages: number; total_tax_withheld: number };
    filing_upload_supported: false;
    filing_upload_note: string;
    wage_record_export_ready: boolean;
    wage_record_export_note: string;
    wage_record_validation_errors?: string[];
    tie_out: { label: string; expected: number; actual: number; difference: number; status: string };
    filing_steps: string[];
  };
  federal_941: {
    report: Form941GuReport;
    deposit_schedule: {
      suggested_schedule: string | null;
      confirmed: boolean;
      needs_second_review?: boolean;
      line16_box: 1 | 2 | 3 | null;
      next_day_trigger_on: string | null;
      liability_ties_out: boolean;
      employer_rounding_residual?: number;
      employer_rounding_date?: string | null;
      unallocated_reduction?: number;
      monthly_liabilities: { month: string; total_liability: number }[];
      schedule_b_required: boolean;
      firm_payment_policy: string;
      note: string;
    };
    filing_steps: string[];
  };
  review_checks: { key: string; status: string; message: string; details?: Record<string, unknown>; href?: string | null }[];
  component_taxability: {
    category: string;
    label: string;
    amount: number;
    guam_withholding_wages: boolean;
    swica_wages: boolean;
    social_security_wages: boolean;
    social_security_tips: boolean;
    medicare_wages_tips: boolean;
    non_taxable: boolean;
  }[];
  filing_gate: PayrollFilingGateGroup;
}

export interface QuarterlyComplianceTask {
  id: number;
  task_type: string;
  title: string;
  status: string;
  filing_status?: PayrollFilingRecord['status'] | null;
  due_date: string | null;
  internal_target_date: string | null;
  assigned_to: string | null;
  reviewed_by: string | null;
  reviewed_at: string | null;
  filed_at: string | null;
  paid_at: string | null;
  payment_amount: number | null;
  filing_confirmation_number: string | null;
  payment_confirmation_number: string | null;
  proof_attached: boolean;
  notes: string | null;
  data: Record<string, unknown>;
}

export type PayrollFilingEvidenceType = 'form_500_payment' | 'w1' | 'swica' | 'federal_941' | 'w2_gu_w3_ss' | 'form_1099_nec';
export type PayrollFilingStatus = 'submitted' | 'accepted' | 'accepted_with_errors' | 'rejected' | 'needs_correction';
export type PayrollFilingEventType = 'submitted' | 'resubmitted' | 'accepted' | 'accepted_with_errors' | 'rejected' | 'correction_needed';

export interface FilingDownload { id: number; created_at: string; actor_name: string | null; file_digest: string; current: boolean }

export interface PayrollFilingEvent {
  download_audit_id?: number | null;
  file_digest?: string | null;
  correction_record_type?: string | null;
  correction_record_id?: number | null;
  id: number;
  event_type: PayrollFilingEventType;
  from_status: PayrollFilingStatus | null;
  to_status: PayrollFilingStatus;
  occurred_at: string;
  reference_number: string;
  preparer_name: string;
  signer_name: string | null;
  signer_title: string | null;
  notes: string | null;
  source_fingerprint: string;
  recorded_by: string;
  evidence_document: {
    id: number;
    file_name: string;
    content_type: string;
    preview_available: boolean;
  } | null;
}

export interface PayrollFilingAmendmentChain {
  agency?: string;
  amendment_track: '' | 'adjustment' | 'claim';
  chain_head_id: number | null;
  effective_baseline_id: number | null;
  in_flight_amendment_id: number | null;
}

export interface PayrollFilingRecord {
  agency?: string;
  agency_label?: string;
  id: number;
  filing_type: PayrollFilingEvidenceType;
  display_name: string;
  tax_year: number;
  quarter: number | null;
  filing_kind?: 'original' | 'amendment';
  sequence_number?: number;
  amendment_track?: '' | 'adjustment' | 'claim';
  lineage_preserved?: boolean;
  superseded_at?: string | null;
  supersedes_filing_record_id?: number | null;
  effective_baseline_filing_record_id?: number | null;
  correction_group_id?: string | null;
  external_original_reference?: Record<string, unknown> | null;
  external_original_document?: {
    id: number;
    file_name: string;
    content_type: string;
    preview_available: boolean;
  } | null;
  status: PayrollFilingStatus;
  submitted_at: string;
  resolved_at: string | null;
  confirmation_number: string;
  source_fingerprint: string;
  current_source_fingerprint: string;
  source_changed: boolean;
  /** Originals only: an amendment exists for this filing in any agency. */
  has_amendment_children?: boolean;
  events: PayrollFilingEvent[];
}

export type QuarterlyOfficialFormType = 'form_941' | 'schedule_b' | 'w1' | 'swica';

export interface QuarterlyOfficialFormFields {
  form_type: QuarterlyOfficialFormType;
  title: string;
  company_name?: string;
  ein?: string;
  company_address?: string;
  company_address_line1?: string;
  company_address_line2?: string;
  company_city?: string;
  company_state?: string;
  company_zip?: string;
  lines?: Record<string, number | string | null>;
  daily_liabilities?: { pay_date: string; amount: number; month?: number }[];
  total_guam_withholding?: number | string;
  employees?: Array<Record<string, string | number | null | string[]>>;
}

export interface PayrollFinalRecord {
  released_check_history?: Array<CheckNumberRelease & { payroll_item_id: number; employee_name: string }>;
  schema_version: string;
  generated_at: string;
  record_fingerprint: string;
  company: { id: number; name: string };
  pay_period: {
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: string;
    correction_status: string | null;
    cycle: string;
    run_purpose: string;
    committed_at: string | null;
    committed_by_name: string | null;
  };
  official_payroll: {
    status: 'official' | 'voided';
    paycheck_count: number;
    gross_pay: string;
    non_taxable_pay: string;
    employee_deductions: string;
    net_pay: string;
    employer_taxes: string;
    employer_contributions: string;
    total_payroll_cost: string;
    client_approval_required: boolean;
    approved_review_revision: number | null;
    calculation_checksum: string | null;
  };
  journal: {
    basis: string;
    lines: Array<{ account_key: string; account_label: string; debit: string; credit: string; source: string }>;
    debit_total: string;
    credit_total: string;
    difference: string;
    balanced: boolean;
  };
  employee_payments: {
    required_count: number;
    direct_deposit_count: number;
    assigned_count: number;
    printed_count: number;
    delivered_count: number;
    reconciled_count: number;
    outstanding_count: number;
    total_amount: string;
    by_status: Record<string, number>;
    rows: Array<{
      payroll_item_id: number;
      employee_id: number;
      employee_name: string;
      amount: string;
      payment_delivery_method: 'paper_check' | 'direct_deposit';
      check_number: string | null;
      issuance_status: string;
      reconciliation_status: string;
    }>;
  };
  liabilities: {
    posting_status: string;
    payment_tracking_status: string;
    calculated_amount: string;
    prepared_amount: string;
    paid_amount: string;
    outstanding_amount: string;
    unreserved_amount: string;
    unclassified_components: Array<{ label: string; amount: number; reason: string }>;
    obligations: Array<{
      key: string;
      authority: string;
      liability_date: string;
      due_date: string | null;
      calculated_amount: string;
      prepared_amount: string;
      paid_amount: string;
      outstanding_amount: string;
      status: string;
    }>;
  };
  ytd_reconciliation: {
    status: string;
    basis: string;
    through_pay_date: string;
    cornerstone_payroll_count: number;
    cornerstone_paycheck_count: number;
    quickbooks_paycheck_count: number;
    historical_adjustment_count: number;
    excluded_unlinked_paycheck_count: number;
    historical_ytd_bridge: { applied: boolean; tax_years: number[]; through_pay_date: string | null; through_period_end: string | null };
    totals: Record<string, string>;
  };
  evidence: {
    payroll_approval: { approved_at: string | null; approved_by_name: string | null };
    client_approval_required: boolean;
    review: null | {
      revision: number;
      calculation_checksum: string;
      approved_at: string;
      approved_by_name: string | null;
      approval_method: string;
      override_reason?: string | null;
      approval_evidence_reference: string | null;
    };
    source_packages: Array<{
      id: number;
      source_type: string;
      package_id: string;
      revision: number;
      import_hash: string;
      documents: Array<{ filename: string; sha256: string; source_role: string }>;
    }>;
    time_tracking_imports: Array<Record<string, string | number | null>>;
  };
  completion: { status: 'attention_required' | 'in_progress' | 'complete'; blockers: string[]; open_items: string[] };
}

export const filingSubmitterApi = {
  get: () => api.get<{
    exists: boolean;
    profile: Record<string, string | null>;
    missing_fields: string[];
    problems?: string[];
    can_edit: boolean;
    contained_company?: boolean;
    can_manage_organization?: boolean;
  }>('/admin/filing_submitter'),
  update: (profile: Record<string, string | null>) => api.patch('/admin/filing_submitter', { profile }),
};

export interface OverrideReportRow {
  id: string;
  client: string;
  company_id: number;
  type: string;
  description: string;
  actor: string | null;
  occurred_at: string;
  reason: string | null;
  expires_on: string | null;
  status: string;
  path: string | null;
  second_reviewer?: string | null;
  second_reviewed_at?: string | null;
}

export interface OverrideReportPage {
  rows: OverrideReportRow[];
  clients: { id: number; name: string }[];
  types: Record<string, string>;
  statuses: Record<string, string>;
  page: number;
  per_page: number;
  total: number;
  from: string;
  through: string;
}

export const overridesReportApi = {
  list: (params: Record<string, string | number>) =>
    api.get<OverrideReportPage>('/admin/reports/overrides', params, { companyId: null }),
  export: (params: Record<string, string | number>) =>
    api.getBlobWithParams('/admin/reports/overrides.csv', params, { companyId: null }),
};

export const reportsApi = {
  dashboard: () =>
    api.get<DashboardResponse>('/admin/reports/dashboard'),
  payrollRegister: (payRunKey: string | number) =>
    api.get<PayrollRegisterReport>('/admin/reports/payroll_register', { pay_run_key: typeof payRunKey === 'number' ? `native:${payRunKey}` : payRunKey }),
  // CPR-70: Payroll Register exports
  payrollRegisterCsv: (payRunKey: string | number) =>
    api.getBlobWithParams('/admin/reports/payroll_register_csv', { pay_run_key: typeof payRunKey === 'number' ? `native:${payRunKey}` : payRunKey }),
  payrollRegisterPdf: (payRunKey: string | number) =>
    api.getBlobWithParams('/admin/reports/payroll_register_pdf', { pay_run_key: typeof payRunKey === 'number' ? `native:${payRunKey}` : payRunKey }),
  payrollRegisterXlsx: (payRunKey: string | number) =>
    api.getBlobWithParams('/admin/reports/payroll_register_xlsx', { pay_run_key: typeof payRunKey === 'number' ? `native:${payRunKey}` : payRunKey }),
  payrollFinalRecord: (payPeriodId: number) =>
    api.get<{ final_record: PayrollFinalRecord }>(`/admin/pay_periods/${payPeriodId}/final_record`),
  payrollFinalRecordXlsx: (payPeriodId: number) =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/final_record.xlsx`),
  payrollFinalRecordPdf: (payPeriodId: number) =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/final_record.pdf`),
  employeePayHistory: (employeeId: number, period: PayrollReportPeriodParams = {}) =>
    api.get<{ report: EmployeePayHistoryReport }>('/admin/reports/employee_pay_history', { employee_id: employeeId, ...period }),
  employeePayHistoryXlsx: (employeeId: number, period: PayrollReportPeriodParams = {}) =>
    api.getBlobWithParams('/admin/reports/employee_pay_history_xlsx', { employee_id: employeeId, ...period }),
  employeePayHistoryPdf: (employeeId: number, period: PayrollReportPeriodParams = {}) =>
    api.getBlobWithParams('/admin/reports/employee_pay_history_pdf', { employee_id: employeeId, ...period }),
  employeePayHistoryCsv: (employeeId: number, period: PayrollReportPeriodParams = {}) =>
    api.getBlobWithParams('/admin/reports/employee_pay_history_csv', { employee_id: employeeId, ...period }),
  taxSummary: (params: PayrollReportPeriodParams & { quarter?: number } = {}) =>
    api.get<TaxSummaryReport>('/admin/reports/tax_summary', params),
  // CPR-70: Tax Summary exports
  taxSummaryCsv: (params: PayrollReportPeriodParams & { quarter?: number }) =>
    api.getBlobWithParams('/admin/reports/tax_summary_csv', params),
  taxSummaryPdf: (params: PayrollReportPeriodParams & { quarter?: number }) =>
    api.getBlobWithParams('/admin/reports/tax_summary_pdf', params),
  taxSummaryXlsx: (params: PayrollReportPeriodParams & { quarter?: number }) =>
    api.getBlobWithParams('/admin/reports/tax_summary_xlsx', params),
  employerLiability: (params: PayrollReportPeriodParams & { quarter?: number } = {}) =>
    api.get<TaxSummaryReport>('/admin/reports/employer_liability', params),
  employerLiabilityCsv: (params: PayrollReportPeriodParams & { quarter?: number }) =>
    api.getBlobWithParams('/admin/reports/employer_liability_csv', params),
  employerLiabilityPdf: (params: PayrollReportPeriodParams & { quarter?: number }) =>
    api.getBlobWithParams('/admin/reports/employer_liability_pdf', params),
  employerLiabilityXlsx: (params: PayrollReportPeriodParams & { quarter?: number }) =>
    api.getBlobWithParams('/admin/reports/employer_liability_xlsx', params),
  federalDepositDetermination: (year: number, companyId: number) =>
    api.get<{ determination: FederalDepositDetermination | null }>('/admin/reports/federal_deposit_schedule_determination', { year }, { companyId }),
  saveFederalDepositDetermination: (year: number, companyId: number, determination: FederalDepositDeterminationInput) =>
    api.put<{ determination: FederalDepositDetermination }>('/admin/reports/federal_deposit_schedule_determination', { year, determination }, { companyId }),
  confirmFederalDepositDetermination: (year: number, companyId: number, lockVersion: number, overrideReason?: string) =>
    api.post<{ determination: FederalDepositDetermination }>('/admin/reports/federal_deposit_schedule_determination/confirm', { year, lock_version: lockVersion, override_reason: overrideReason }, { companyId }),
  secondReviewFederalDepositDetermination: (year: number, companyId: number, lockVersion: number) =>
    api.post<{ determination: FederalDepositDetermination }>('/admin/reports/federal_deposit_schedule_determination/second_review', { year, lock_version: lockVersion }, { companyId }),
  quarterlyCompliancePacket: (year: number, quarter: number) =>
    api.get<{ report: QuarterlyCompliancePacketReport }>('/admin/reports/quarterly_compliance_packet', { year, quarter }),
  startQuarterlyCompliancePacketWorkflow: (year: number, quarter: number) =>
    api.post<{ report: QuarterlyCompliancePacketReport }>('/admin/reports/quarterly_compliance_packet_workflow', { year, quarter }),
  quarterlyCompliancePacketXlsx: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_xlsx', { year, quarter }),
  quarterlyCompliancePacketPdf: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_pdf', { year, quarter }),
  quarterlyCompliancePacketForm941Pdf: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_form_941_pdf', { year, quarter }),
  quarterlyCompliancePacketScheduleBPdf: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_schedule_b_pdf', { year, quarter }),
  quarterlyCompliancePacketW1Pdf: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_w1_pdf', { year, quarter }),
  quarterlyCompliancePacketSwicaPdf: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_swica_pdf', { year, quarter }),
  quarterlyCompliancePacketSwicaAscii: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/quarterly_compliance_packet_swica_ascii', { year, quarter }),
  updateQuarterlyComplianceTask: (id: number, task: Partial<QuarterlyComplianceTask>) =>
    api.patch<{ task: QuarterlyComplianceTask }>(`/admin/reports/quarterly_compliance_packet_task/${id}`, { task }),
  payrollFilingRecord: (filingType: PayrollFilingEvidenceType, taxYear: number, quarter?: number, companyId?: number, agency?: string) =>
    api.get<{
      filing: PayrollFilingRecord | null;
      filings?: PayrollFilingRecord[];
      amendments?: PayrollFilingRecord[];
      amendment_chains?: Record<string, PayrollFilingAmendmentChain>;
      chain_head_id?: number | null;
      effective_baseline_id?: number | null;
      downloads?: FilingDownload[];
      legacy_filing?: PayrollFilingRecord | null;
    }>('/admin/payroll_filing_records', {
      filing_type: filingType,
      ...(agency ? { agency } : {}),
      tax_year: taxYear,
      ...(quarter ? { quarter } : {}),
    }, { companyId }),
  recordPayrollFilingEvent: (formData: FormData, companyId?: number) =>
    api.postForm<{
      filing: PayrollFilingRecord | null;
      recorded_filing?: PayrollFilingRecord | null;
      filings?: PayrollFilingRecord[];
      amendments?: PayrollFilingRecord[];
      amendment_chains?: Record<string, PayrollFilingAmendmentChain>;
      chain_head_id?: number | null;
      effective_baseline_id?: number | null;
    }>('/admin/payroll_filing_records/events', formData, { companyId }),
  quarterlyCompliancePacketOfficialFormDefaults: (year: number, quarter: number, formType: QuarterlyOfficialFormType) =>
    api.get<{ data: QuarterlyOfficialFormFields }>('/admin/reports/quarterly_compliance_packet_official_form_defaults', { year, quarter, form_type: formType }),
  quarterlyCompliancePacketOfficialFormPreview: (year: number, quarter: number, formType: QuarterlyOfficialFormType, fields: QuarterlyOfficialFormFields) =>
    api.postBlob('/admin/reports/quarterly_compliance_packet_official_form_preview', { year, quarter, form_type: formType, fields }),
  quarterlyCompliancePacketOfficialFormDownload: (year: number, quarter: number, formType: QuarterlyOfficialFormType, fields: QuarterlyOfficialFormFields) =>
    api.postBlob('/admin/reports/quarterly_compliance_packet_official_form_download', { year, quarter, form_type: formType, fields }),
  ytdSummary: (params?: YtdSummaryParams) =>
    api.get<YtdSummaryReport>('/admin/reports/ytd_summary', params),
  ytdSummaryXlsx: (params?: YtdSummaryParams) =>
    api.getBlobWithParams('/admin/reports/ytd_summary_xlsx', params),
  ytdSummaryPdf: (params?: YtdSummaryParams) =>
    api.getBlobWithParams('/admin/reports/ytd_summary_pdf', params),
  ytdSummaryCsv: (params?: YtdSummaryParams) =>
    api.getBlobWithParams('/admin/reports/ytd_summary_csv', params),
  annualPayrollSummary: () =>
    api.get<AnnualPayrollSummaryReport>('/admin/reports/annual_payroll_summary'),
  annualPayrollSummaryXlsx: () =>
    api.getBlobWithParams('/admin/reports/annual_payroll_summary_xlsx'),
  annualPayrollSummaryPdf: () =>
    api.getBlobWithParams('/admin/reports/annual_payroll_summary_pdf'),
  annualPayrollSummaryCsv: () =>
    api.getBlobWithParams('/admin/reports/annual_payroll_summary_csv'),
  // CPR-68: W-2GU Annual Report
  w2Gu: (year: number) =>
    api.get<W2GuReportResponse>('/admin/reports/w2_gu', { year }),
  w2GuCsv: (year: number) =>
    api.getBlobWithParams('/admin/reports/w2_gu_csv', { year }),
  w2GuPdf: (year: number) =>
    api.getBlobWithParams('/admin/reports/w2_gu_pdf', { year }),
  w2GuXlsx: (year: number) =>
    api.getBlobWithParams('/admin/reports/w2_gu_xlsx', { year }),
  // CPR-74: W-2 filing operationalization
  w2GuPreflight: (year: number, companyId?: number) =>
    api.post<W2GuPreflightResponse>('/admin/reports/w2_gu_preflight', { year }, { companyId }),
  w2GuFilingReadiness: (year: number) =>
    api.get<W2GuFilingReadinessResponse>('/admin/reports/w2_gu_filing_readiness', { year }),
  w2GuMarkReady: (year: number, notes?: string, preflightFingerprint?: string | null, companyId?: number) =>
    api.post<W2GuMarkReadyResponse>('/admin/reports/w2_gu_mark_ready', { year, notes, preflight_fingerprint: preflightFingerprint }, { companyId }),
  payrollFilingResponsibilities: (taxYear: number, quarter?: number) =>
    api.get<PayrollFilingResponsibilityResponse>('/admin/payroll_filing_responsibilities', {
      tax_year: taxYear,
      quarter,
    }),
  // Either one party for every listed filing type, or `decisions`: several
  // filing types with their own party, saved together or not at all.
  updatePayrollFilingResponsibility: (responsibility: {
    tax_year: number;
    quarter?: number;
    imported_payroll_inclusion: 'included' | 'excluded';
    source_cutoff_date?: string;
    notes?: string;
  } & ({
    filing_types: PayrollFilingType[];
    responsible_party: PayrollFilingResponsibilityDecision['responsible_party'];
    prior_provider_through?: string | null;
  } | {
    decisions: Array<{
      filing_type: PayrollFilingType;
      responsible_party: PayrollFilingResponsibilityDecision['responsible_party'];
      prior_provider_through?: string | null;
    }>;
  }), companyId?: number) => api.put<PayrollFilingResponsibilityUpdateResponse>(
    '/admin/payroll_filing_responsibilities',
    { responsibility },
    { companyId },
  ),
  // Federal Form 941 worksheet (legacy route name kept for compatibility)
  form941Gu: (year: number, quarter: number) =>
    api.get<{ report: Form941GuReport }>('/admin/reports/form_941_gu', { year, quarter }),
  form941GuXlsx: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/form_941_gu_xlsx', { year, quarter }),
  form941GuPdf: (year: number, quarter: number) =>
    api.getBlobWithParams('/admin/reports/form_941_gu_pdf', { year, quarter }),
  // 1099-NEC Annual Report
  form1099Nec: (year: number) =>
    api.get('/admin/reports/form_1099_nec', { year }),
  form1099NecPdf: (year: number) =>
    api.getBlobWithParams('/admin/reports/form_1099_nec_pdf', { year }),
  form1099NecCsv: (year: number) =>
    api.getBlobWithParams('/admin/reports/form_1099_nec_csv', { year }),
  form1099NecXlsx: (year: number) =>
    api.getBlobWithParams('/admin/reports/form_1099_nec_xlsx', { year }),
  // Payroll parity reports
  payrollSummaryByEmployeePdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/payroll_summary_by_employee_pdf', { pay_period_id: payPeriodId }),
  payrollSummaryByEmployeeXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/payroll_summary_by_employee_xlsx', { pay_period_id: payPeriodId }),
  deductionsContributionsPdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/deductions_contributions_pdf', { pay_period_id: payPeriodId }),
  deductionsContributionsXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/deductions_contributions_xlsx', { pay_period_id: payPeriodId }),
  paycheckHistoryPdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/paycheck_history_pdf', { pay_period_id: payPeriodId }),
  paycheckHistoryXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/paycheck_history_xlsx', { pay_period_id: payPeriodId }),
  retirementPlansPdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/retirement_plans_pdf', { pay_period_id: payPeriodId }),
  retirementPlansXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/retirement_plans_xlsx', { pay_period_id: payPeriodId }),
  installmentLoansPdf: (asOfDate?: string, payPeriodId?: number) =>
    api.getBlobWithParams('/admin/reports/installment_loans_pdf', { as_of_date: asOfDate, pay_period_id: payPeriodId }),
  installmentLoansXlsx: (asOfDate?: string, payPeriodId?: number) =>
    api.getBlobWithParams('/admin/reports/installment_loans_xlsx', { as_of_date: asOfDate, pay_period_id: payPeriodId }),
  transmittalLogPdf: (payPeriodId: number, options?: TransmittalOptions) =>
    api.postBlob('/admin/reports/transmittal_log_pdf', {
      pay_period_id: payPeriodId,
      preparer_name: options?.preparerName,
      transmittal_date: options?.transmittalDate,
      notes: options?.notes,
      report_list: options?.reportList,
      check_number_first: options?.checkNumberFirst,
      check_number_last: options?.checkNumberLast,
      payroll_check_numbers: options?.payrollCheckNumbers,
      non_employee_check_numbers: options?.nonEmployeeCheckNumbers,
      custom_entries: options?.customEntries,
    }),
  fullPrintPackagePdf: (payPeriodId: number, options?: TransmittalOptions) =>
    api.postBlob('/admin/reports/full_print_package_pdf', {
      pay_period_id: payPeriodId,
      preparer_name: options?.preparerName,
      transmittal_date: options?.transmittalDate,
      notes: options?.notes,
      report_list: options?.reportList,
      check_number_first: options?.checkNumberFirst,
      check_number_last: options?.checkNumberLast,
      payroll_check_numbers: options?.payrollCheckNumbers,
      non_employee_check_numbers: options?.nonEmployeeCheckNumbers,
      custom_entries: options?.customEntries,
    }),
  checkSignoffSheet: (payPeriodId: number, notes?: string[], entries?: { name: string; check_number: string }[]) =>
    api.postBlob('/admin/reports/check_signoff_sheet', {
      pay_period_id: payPeriodId,
      ...(notes && notes.length > 0 ? { notes } : {}),
      ...(entries && entries.length > 0 ? { entries } : {}),
    }),
  checkSignoffPdf: (payPeriodId: number, notes?: string[], entries?: { name: string; check_number: string }[]) =>
    api.postBlob('/admin/reports/check_signoff_pdf', {
      pay_period_id: payPeriodId,
      ...(notes && notes.length > 0 ? { notes } : {}),
      ...(entries && entries.length > 0 ? { entries } : {}),
    }),
  // Last-saved times only. Unlike the previews, loading this is not a report view.
  savedDocuments: (payPeriodId: number) =>
    api.get<{
      transmittal: { generated_at: string | null } | null;
      check_signoff: { generated_at: string | null } | null;
    }>('/admin/reports/saved_documents', { pay_period_id: payPeriodId }),
  checkSignoffPreview: (payPeriodId: number) =>
    api.get<{
      company_name: string;
      period_start: string;
      period_end: string;
      entries: { id: number; employee_id: number; name: string; check_number: string }[];
      saved_signoff: {
        entries: { name: string; check_number: string }[];
        notes: string[];
        generated_at: string;
        updated_at: string;
      } | null;
    }>(`/admin/reports/check_signoff_preview?pay_period_id=${payPeriodId}`),
};

export interface ClientPayStub {
  corrected?: boolean;
  start_date?: string;
  end_date?: string;
  id: number;
  pay_period_id: number;
  pay_date: string;
  period_description: string;
  net_pay: number | string;
}
export interface ClientQuickbooksPaycheck {
  id: number;
  pay_date: string;
  period_start: string | null;
  period_end: string | null;
  gross_pay: number | string | null;
  net_pay: number | string | null;
  hours_total?: number | string | null;
  source_label?: string;
  adjustment_note?: string | null;
}
export const clientPayStubsApi = {
  history: (employeeId: number) => api.get<{ pay_stubs: ClientPayStub[]; quickbooks_paychecks?: ClientQuickbooksPaycheck[] }>(`/client/pay_stubs/employee/${employeeId}`),
  download: (itemId: number) => api.getBlobWithParams(`/client/pay_stubs/${itemId}/download`),
};

export const clientReportsApi = {
  download: (report: string, format: string, params: Record<string, string | number>) =>
    api.getBlobWithParams(`/client/reports/${report}_${format}`, params),

  dashboard: () =>
    api.get<DashboardResponse>('/client/reports/dashboard'),
  payrollRegister: (payPeriodId: number) =>
    api.get<PayrollRegisterReport>('/client/reports/payroll_register', { pay_period_id: payPeriodId }),
  payrollRegisterCsv: (payPeriodId: number) =>
    api.getBlobWithParams('/client/reports/payroll_register_csv', { pay_period_id: payPeriodId }),
  payrollRegisterPdf: (payPeriodId: number, companyId?: number) =>
    api.getBlobWithParams('/client/reports/payroll_register_pdf', { pay_period_id: payPeriodId }, { companyId }),
  payrollRegisterXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/client/reports/payroll_register_xlsx', { pay_period_id: payPeriodId }),
  taxSummary: (params: { year: number; quarter: string }) =>
    api.get<TaxSummaryReport>('/client/reports/tax_summary', params),
  ytdSummary: (params: PayrollReportPeriodParams = {}) =>
    api.get<YtdSummaryReport>('/client/reports/ytd_summary', params),
  ytdSummaryCsv: (params: PayrollReportPeriodParams = {}) =>
    api.getBlobWithParams('/client/reports/ytd_summary_csv', params),
  ytdSummaryPdf: (params: PayrollReportPeriodParams = {}) =>
    api.getBlobWithParams('/client/reports/ytd_summary_pdf', params),
  ytdSummaryXlsx: (params: PayrollReportPeriodParams = {}) =>
    api.getBlobWithParams('/client/reports/ytd_summary_xlsx', params),
  annualPayrollSummary: () =>
    api.get<AnnualPayrollSummaryReport>('/client/reports/annual_payroll_summary'),
  annualPayrollSummaryCsv: () =>
    api.getBlobWithParams('/client/reports/annual_payroll_summary_csv'),
  annualPayrollSummaryPdf: () =>
    api.getBlobWithParams('/client/reports/annual_payroll_summary_pdf'),
  annualPayrollSummaryXlsx: () =>
    api.getBlobWithParams('/client/reports/annual_payroll_summary_xlsx'),
};

export interface TransmittalCustomEntry {
  title: string;
  details: string[];
}

export interface TransmittalOptions {
  preparerName?: string;
  transmittalDate?: string;
  notes?: string[];
  reportList?: string[];
  checkNumberFirst?: string;
  checkNumberLast?: string;
  payrollCheckNumbers?: string[];
  nonEmployeeCheckNumbers?: Record<number, string>;
  customEntries?: TransmittalCustomEntry[];
}

export interface SavedTransmittal {
  preparer_name: string | null;
  transmittal_date: string | null;
  notes: string[];
  report_list: string[];
  check_number_first: string | null;
  check_number_last: string | null;
  payroll_check_numbers: string[] | null;
  non_employee_check_numbers: Record<string, string>;
  custom_entries: TransmittalCustomEntry[];
  generated_at: string | null;
  updated_by_id: number | null;
  created_at: string;
  updated_at: string;
}

export interface TransmittalPreview {
  payroll_checks: {
    count: number;
    first: string | null;
    last: string | null;
    numbers: string[];
    ranges: string;
  };
  non_employee_checks: {
    id: number;
    check_number: string | null;
    /** A paper check paid without a number: shown with a blank number that can't be filled in. */
    paid_without_number?: boolean;
    payable_to: string;
    amount: number;
    check_type: string;
    memo: string | null;
    description: string | null;
  }[];
  tax_totals: {
    fit: number;
    employee_ss: number;
    employer_ss: number;
    employee_medicare: number;
    employer_medicare: number;
    total_fica: number;
    total_drt_deposit: number;
  };
  saved_transmittal: SavedTransmittal | null;
}

export const transmittalApi = {
  preview: (payPeriodId: number): Promise<TransmittalPreview> =>
    api.get('/admin/reports/transmittal_preview', { pay_period_id: payPeriodId }),
};

// Pay Stubs (Admin API)
export interface PayStubInfo {
  corrected?: boolean;
  payroll_item_id: number;
  employee_name: string;
  pay_period?: string;
  pay_date: string;
  net_pay: number;
  generated?: boolean;
  storage_key?: string;
}

export const payStubsApi = {
  get: (payrollItemId: number) =>
    api.get<{ pay_stub: PayStubInfo }>(`/admin/pay_stubs/${payrollItemId}`),
  generate: (payrollItemId: number) =>
    api.post<{ pay_stub: PayStubInfo }>(`/admin/pay_stubs/${payrollItemId}/generate`),
  downloadUrl: (payrollItemId: number) =>
    `${API_BASE_URL}/admin/pay_stubs/${payrollItemId}/download`,
  batchGenerate: (payPeriodId: number) =>
    api.post<{ pay_period_id: number; total: number; generated: number; errors: number }>('/admin/pay_stubs/batch_generate', { pay_period_id: payPeriodId }),
  batchPdf: (payPeriodId: number, payrollItemIds?: number[], nonCheckOnly?: boolean) =>
    api.postBlob('/admin/pay_stubs/batch_pdf', {
      pay_period_id: payPeriodId,
      payroll_item_ids: payrollItemIds && payrollItemIds.length > 0 ? payrollItemIds : undefined,
      non_check_only: nonCheckOnly,
    }),
  directDepositStubsPdf: (payPeriodId: number) =>
    api.postBlob('/admin/pay_stubs/direct_deposit_stubs_pdf', { pay_period_id: payPeriodId }),
  employeeStubs: (employeeId: number, limit?: number) =>
    api.get<{ employee: { id: number; name: string }; pay_stubs: PayStubInfo[] }>(`/admin/pay_stubs/employee/${employeeId}`, { limit }),
};

// ============================================================
// CPR-66: Check Printing API
// ============================================================
/** One paycheck as "Record issued" reviews it. The fingerprint covers what is shown here and the check's issuance. */
export interface CheckIssueReviewRow {
  payroll_item_id: number;
  check_number: string;
  net_pay: string;
  payee: string | null;
  payee_address: string | null;
  check_date: string | null;
  fingerprint: string;
}

export type CheckDeliveryMethod = 'hand_delivery' | 'mail' | 'courier' | 'other';

/** One thing someone did with a pay run's file. purpose null: an older record that didn't say. */
export interface PrintHistoryEntry {
  id: number;
  at: string;
  who: string;
  by_client: boolean;
  purpose: 'made' | FilePurpose | null;
  group: 'checks' | 'stubs' | 'reports';
  file: string;
}

/** The file last made, saved or printed in a group, and the latest of each for it. */
export interface PrintHistoryLatest {
  made: PrintHistoryEntry | null;
  saved: PrintHistoryEntry | null;
  print: PrintHistoryEntry | null;
  opened: PrintHistoryEntry | null;
  unsure: boolean;
}

export interface PrintHistoryData {
  entries: PrintHistoryEntry[];
  more: boolean;
  checks: PrintHistoryLatest | null;
  stubs: PrintHistoryLatest | null;
  unmatched_older_files: boolean;
  voided_run_file: boolean;
}

export const printHistoryApi = {
  get: (payPeriodId: number, companyId?: number) =>
    api.get<{ print_history: PrintHistoryData }>(`/admin/pay_periods/${payPeriodId}/print_history`, undefined, { companyId }),
};

export const checksApi = {
  // List all checks for a committed pay period
  list: (payPeriodId: number) =>
    api.get<CheckListResponse>(`/admin/pay_periods/${payPeriodId}/checks`),

  printQueue: (payPeriodId: number) =>
    api.get<CheckPrintQueueResponse>(`/admin/pay_periods/${payPeriodId}/check_print_queue`),

  printRuns: (payPeriodId: number) =>
    api.get<{ check_print_runs: CheckPrintRun[] }>(`/admin/pay_periods/${payPeriodId}/check_print_runs`),

  activePrintGeneration: (payPeriodId: number) =>
    api.get<{ check_print_generation: CheckPrintGeneration | null }>(
      `/admin/pay_periods/${payPeriodId}/check_print_generations/active`
    ),

  printGeneration: (payPeriodId: number, generationId: number) =>
    api.get<{ check_print_generation: CheckPrintGeneration }>(
      `/admin/pay_periods/${payPeriodId}/check_print_generations/${generationId}`
    ),

  previewPdf: (payPeriodId: number, companyId?: number, part?: 'checks' | 'stubs' | 'all_stubs') =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/checks/preview_pdf`, { part }, { companyId }),

  rehearsalPreviewPdf: (payPeriodId: number, startingSlot?: number) =>
    api.getBlobWithParams(`/admin/pay_periods/${payPeriodId}/checks/rehearsal_preview_pdf`, {
      starting_slot: startingSlot,
    }),

  updateCheckNumbers: (
    payPeriodId: number,
    // A standalone check's row also says the number and saved version the
    // worksheet showed (409 check_changed if either moved since).
    changes: Array<{
      source_type: 'payroll_item' | 'non_employee_check';
      source_id: number;
      check_number: string | null;
      expected_check_number?: string;
      expected_version?: string;
    }>,
    reason?: string,
    // Sent only after the person confirmed moving the next check number forward.
    confirmation?: NextCheckNumberAdvanceConfirmation
  ) => api.patch<{ updated_count: number; check_print_queue: CheckPrintQueueResponse }>(
    `/admin/pay_periods/${payPeriodId}/check_numbers`,
    { changes, reason, ...confirmation }
  ),

  createPrintGeneration: (
    payPeriodId: number,
    data: {
      idempotencyKey: string;
      payrollItemIds: number[];
      nonEmployeeCheckIds: number[];
      startingSlot: number;
      printerProfileId: number;
      printerProfileLockVersion: number;
    }
  ) => api.post<{ check_print_generation: CheckPrintGeneration }>(`/admin/pay_periods/${payPeriodId}/check_print_generations`, {
    idempotency_key: data.idempotencyKey,
    payroll_item_ids: data.payrollItemIds,
    non_employee_check_ids: data.nonEmployeeCheckIds,
    starting_slot: data.startingSlot,
    printer_profile_id: data.printerProfileId,
    printer_profile_lock_version: data.printerProfileLockVersion,
  }),

  printRunPdf: (runId: number, disposition: 'inline' | 'attachment' = 'inline') =>
    api.getBlobWithParams(`/admin/check_print_runs/${runId}/pdf`, { disposition }),


  // POST to generate batch PDF (returns blob)
  batchPdf: (payPeriodId: number, options?: { startingSlot?: number }) =>
    api.postBlob(`/admin/pay_periods/${payPeriodId}/checks/batch_pdf`, {
      starting_slot: options?.startingSlot,
    }),

  // Mark all unprinted checks in a period as printed
  markAllPrinted: (payPeriodId: number) =>
    api.post<{ marked_printed: number }>(`/admin/pay_periods/${payPeriodId}/checks/mark_all_printed`),

  // Download a single check PDF through authenticated API client
  checkPdf: (payrollItemId: number, options?: { startingSlot?: number }) =>
    api.getBlob(`/admin/payroll_items/${payrollItemId}/check`, {
      starting_slot: options?.startingSlot,
    }),

  // Mark a single check as printed
  markPrinted: (payrollItemId: number) =>
    api.post<{ payroll_item: CheckItem; already_printed: boolean }>(`/admin/payroll_items/${payrollItemId}/check/mark_printed`),

  // What "Record issued" shows for each paycheck, with the fingerprint that records it.
  issueReview: (payPeriodId: number, payrollItemIds: number[]) => {
    const params = new URLSearchParams();
    payrollItemIds.forEach((id) => params.append('payroll_item_ids[]', String(id)));
    return api.get<{ data: { checks: CheckIssueReviewRow[] } }>(`/admin/pay_periods/${payPeriodId}/checks/issue_review?${params.toString()}`);
  },

  markDelivered: (payrollItemId: number, data: {
    delivered_on: string;
    delivery_method: CheckDeliveryMethod;
    attestation: boolean;
    expected_check_number: string;
    expected_net_pay: string;
    expected_fingerprint: string;
    year_change_confirmed?: boolean;
    evidence_reference?: string;
    note?: string;
  }): Promise<{ data: { payroll_item: CheckItem }; meta: { already_delivered: boolean } }> =>
    api.post<{ data: { payroll_item: CheckItem }; meta: { already_delivered: boolean } }>(`/admin/payroll_items/${payrollItemId}/check/mark_delivered`, data),

  // Record one handoff for several prepared or printed paychecks. All or nothing.
  // Each check carries the number and net amount the person reviewed; a changed check refuses the batch.
  markAllDelivered: (payPeriodId: number, data: {
    checks: Array<{ payroll_item_id: number; check_number: string; net_pay: string; fingerprint: string }>;
    delivered_on: string;
    delivery_method: CheckDeliveryMethod;
    attestation: boolean;
    year_change_confirmed?: boolean;
    evidence_reference?: string;
    note?: string;
  }) =>
    api.post<{ data: { payroll_items: CheckItem[] }; meta: { recorded_count: number; already_delivered_count: number } }>(
      `/admin/pay_periods/${payPeriodId}/checks/mark_all_delivered`, data
    ),

  confirmDirectDepositPayment: (payrollItemId: number, data: {
    settled_on: string; bank_reference: string; attestation: boolean; note?: string;
  }): Promise<{ payment_confirmation: { settled_on: string; bank_reference: string; confirmed_at: string }; already_confirmed: boolean }> => api.post<{ payment_confirmation: { settled_on: string; bank_reference: string; confirmed_at: string }; already_confirmed: boolean }>(
    `/admin/payroll_items/${payrollItemId}/direct_deposit/confirm_payment`, data
  ),

  // Correct an assigned check number without changing payroll values
  updateCheckNumber: (payrollItemId: number, checkNumber: string, reason?: string, confirmation?: NextCheckNumberAdvanceConfirmation) =>
    api.patch<{ payroll_item: CheckItem }>(`/admin/payroll_items/${payrollItemId}/check_number`, {
      check_number: checkNumber,
      reason,
      ...confirmation,
    }),

  // Void a check
  void: (payrollItemId: number, reason: string, expectedCheckNumber: string | null) =>
    api.post<{ payroll_item: CheckItem }>(`/admin/payroll_items/${payrollItemId}/void`, { reason, expected_check_number: expectedCheckNumber }),

  reversePaycheck: (payrollItemId: number, reason: string, expectedCheckNumber: string | null) =>
    api.post<{ payroll_item: CheckItem }>(`/admin/payroll_items/${payrollItemId}/reverse_paycheck`, { reason, expected_check_number: expectedCheckNumber }),

  // Reissue a physical check (in-place check-number reassignment)
  reprint: (payrollItemId: number, data: {
    expected_check_number: string | null;
    replacement_check_number?: string;
  } & ({ reason: string } | { purpose: 'lost_check'; bank_stop_payment: BankStopPaymentAnswer })) =>
    api.post<{ original_check_number: string; replacement_check_number: string; reprint: CheckItem }>(`/admin/payroll_items/${payrollItemId}/reprint`, data),

  // Replace check (uncashed) - preview the corrected snapshot + delta.
  // Used when the original physical check has not been distributed or has
  // been returned uncashed AND the financial values need to change.
  replaceCheckPreview: (
    payrollItemId: number,
    data: { corrected_inputs: Record<string, unknown> }
  ) =>
    api.post<ReplaceCheckPreview>(
      `/admin/payroll_items/${payrollItemId}/replace_check_preview`,
      data
    ),

  // Replace check (uncashed) - commit the change. For unprinted items the
  // check # is reused (in_place); for printed items the old # is voided
  // and a new one assigned (void_and_reissue).
  replaceCheck: (
    payrollItemId: number,
    data: { corrected_inputs: Record<string, unknown>; reason: string; expected_check_number: string | null },
    confirmHighHours?: ConfirmHighHours,
  ) =>
    api.post<ReplaceCheckResult>(
      `/admin/payroll_items/${payrollItemId}/replace_check`,
      data,
      { confirmHighHours },
    ),

  // Company check settings
  getSettings: () =>
    api.get<{ check_settings: CheckSettings }>('/admin/companies/check_settings'),

  getLayout: (checkStockType?: CheckStockType) =>
    api.get<{ check_layout: CheckLayoutResponse }>(
      `/admin/companies/check_layout${checkStockType ? `?check_stock_type=${encodeURIComponent(checkStockType)}` : ''}`
    ),

  updateSettings: (settings: Partial<CheckSettings> & { printer_profile_lock_version?: number | null }) =>
    api.patch<{ check_settings: CheckSettings }>('/admin/companies/check_settings', settings),

  // expected_next_check_number: the number this change starts from; if someone
  // else changed it first, the server saves nothing and answers 409.
  updateNextCheckNumber: (next_check_number: number, expected_next_check_number?: number) =>
    api.patch<{ check_settings: CheckSettings; next_check_number_before: number; next_check_number_after: number }>(
      '/admin/companies/next_check_number', { next_check_number, expected_next_check_number }
    ),

  // Download alignment test PDF through authenticated API client
  alignmentTestPdf: (checkSettings: {
    check_stock_type: CheckStockType;
    check_offset_x: number;
    check_offset_y: number;
    check_layout_config: Record<string, unknown>;
  }) => api.postBlob('/admin/companies/alignment_test_pdf', { check_settings: checkSettings }),
  testCheckPdf: (data: {
    sample_type: 'payroll' | 'fit' | 'grt' | 'vendor';
    check_settings: {
      check_stock_type: CheckStockType;
      check_offset_x: number;
      check_offset_y: number;
      bank_name: string | null;
      bank_address: string | null;
      check_memo_template: string | null;
      check_layout_config: Record<string, unknown>;
    };
  }) =>
    api.postBlob('/admin/companies/test_check_pdf', data),
};

export const checkRegisterApi = {
  get: (params: { from: string; to: string; status?: string; q?: string; source?: CheckRegisterSourceType; page?: number; per_page?: number }) =>
    api.get<{ check_register: CheckRegister }>('/admin/check_register', params),
  recordEvent: (event: {
    source_type: CheckRegisterSourceType;
    source_id: number;
    event_type: 'cleared' | 'clearing_reversed' | 'replacement_required';
    effective_on: string;
    evidence_type?: string;
    evidence_reference?: string;
    reason?: string;
    idempotency_key: string;
  }) => api.post<{ event: unknown }>('/admin/check_register/events', { event }),
  exportCsv: (params: { from: string; to: string; status?: string; q?: string; source?: CheckRegisterSourceType }) =>
    api.getBlobWithParams('/admin/check_register/export', params),
};

// ============================================================
// Printer Profiles API
// ============================================================
export interface PrinterProfile {
  id: number;
  organization_id: number;
  name: string;
  description: string | null;
  notes: string | null;
  check_stock_type: 'bottom_check' | 'top_check' | 'first_hawaiian_4up';
  check_offset_x: number;
  check_offset_y: number;
  check_layout_config: Record<string, unknown>;
  is_default: boolean;
  created_by_id: number | null;
  created_by_name: string | null;
  updated_by_id: number | null;
  updated_by_name: string | null;
  selection_count: number;
  selected_for_current_user: boolean;
  owned_by_current_user: boolean;
  can_edit: boolean;
  can_update_calibration: boolean;
  can_archive: boolean;
  calibration_locked: boolean;
  source_profile_id: number | null;
  revision_number: number;
  lock_version: number;
  created_at: string;
  updated_at: string;
}

export interface PrinterProfileSelection {
  id: number;
  check_stock_type: PrinterProfile['check_stock_type'];
  printer_profile_id: number;
  printer_profile_name: string;
  updated_at: string;
}

export const printerProfilesApi = {
  list: () =>
    api.get<{
      printer_profiles: PrinterProfile[];
      selections: PrinterProfileSelection[];
      active_printer_profile_id: number | null;
    }>('/admin/printer_profiles'),
  get: (id: number) =>
    api.get<{ printer_profile: PrinterProfile }>(`/admin/printer_profiles/${id}`),
  create: (data: Partial<PrinterProfile>) =>
    api.post<{ printer_profile: PrinterProfile }>('/admin/printer_profiles', { printer_profile: data }),
  update: (id: number, data: Partial<PrinterProfile>) =>
    api.patch<{ printer_profile: PrinterProfile }>(`/admin/printer_profiles/${id}`, { printer_profile: data }),
  clone: (id: number, name?: string): Promise<{ printer_profile: PrinterProfile }> =>
    api.post<{ printer_profile: PrinterProfile }>(`/admin/printer_profiles/${id}/clone`, name ? { name } : undefined),
  delete: (id: number) =>
    api.delete<void>(`/admin/printer_profiles/${id}`),
  apply: (id: number) =>
    api.post<{ printer_profile: PrinterProfile; check_settings: Pick<CheckSettings, 'check_stock_type' | 'check_offset_x' | 'check_offset_y' | 'check_layout_config' | 'active_printer_profile_id' | 'active_printer_profile_name'> }>(`/admin/printer_profiles/${id}/apply`),
  applyToAllCompanies: (id: number) =>
    api.post<{ printer_profile: PrinterProfile; applied_count: number; check_settings: Pick<CheckSettings, 'check_stock_type' | 'check_offset_x' | 'check_offset_y' | 'check_layout_config' | 'active_printer_profile_id' | 'active_printer_profile_name'> }>(`/admin/printer_profiles/${id}/apply_to_all_companies`),
  clearActive: () =>
    api.post<{ check_settings: Pick<CheckSettings, 'check_stock_type' | 'check_offset_x' | 'check_offset_y' | 'check_layout_config' | 'active_printer_profile_id' | 'active_printer_profile_name'> }>('/admin/printer_profiles/clear_active'),
  selectForMe: (checkStockType: PrinterProfile['check_stock_type'], printerProfileId: number) =>
    api.put<{ selection: PrinterProfileSelection }>(`/admin/printer_profile_selections/${checkStockType}`, {
      printer_profile_id: printerProfileId,
    }),
  clearSelection: (checkStockType: PrinterProfile['check_stock_type']) =>
    api.delete<void>(`/admin/printer_profile_selections/${checkStockType}`),
};

// ============================================================
// Companies API (Multi-tenant company switching)
// ============================================================
export interface CompanyListItem {
  client_managed_employee_lifecycle?: boolean;
  staff_employee_lifecycle_available?: boolean;
  w4_summary_enabled?: boolean;
  w4_digital_enabled?: boolean;
  /** Form W-4 editions staff accept on paper today; present when w4_digital_enabled. */
  w4_editions?: W4EditionOption[];
  w4_assisted_signing_enabled?: boolean;
  w9_digital_enabled?: boolean;
  signed_form_uploads_enabled?: boolean;
  w4_signed_form_uploads_enabled?: boolean;
  w9_signed_form_uploads_enabled?: boolean;
  hr_checklists_enabled?: boolean;
  form_941x_workspace_available?: boolean;
  firm_ops_enabled?: boolean;
  /** Staff only: the phone clock has been on for this client at some point. */
  timekeeping_used?: boolean;
  /** Staff only: the phone clock is switched on for this client right now. */
  phone_clock_on?: boolean;
  /** Staff only: this person was given time-lock rights for this client. False for organization admins, who need no grant. */
  can_lock_time?: boolean;
  /** Staff only: cutoff notices are on, which opens leave and pay stub requests for a real client. */
  cutoff_controls_on?: boolean;
  /** Staff only: clock rules, hours alerts and review batches are on for a real client (timekeeping.clock_rules). */
  clock_rules_on?: boolean;
  /** Staff only: the timekeeping.final_pay_rehearsal switch, which opens final pay rehearsals for a real client. */
  final_pay_rehearsal_on?: boolean;
  /** Staff only: the Workforce history workspace is open for this client (ExternalWorkforceHistory::Gate). */
  external_workforce_history_enabled?: boolean;
  /** Staff only: this client is its organization's practice company, the only one with practice choices and Tax time history. */
  timekeeping_practice_company?: boolean;
  manage_client_timekeeping?: boolean;
  /** Staff only: this client has an active AIRE connection. */
  aire_source_active?: boolean;
  has_blocked_lifecycle_activation?: boolean;
  has_open_employee_verifications?: boolean;
  employee_lifecycle_mode?: import('@/services/clientEmployeeLifecycle').EmployeeLifecycleMode;
  creator?: RecordCreatorInfo | null;
  payroll_intake_source_types?: string[];
  payroll_intake_primary_portal_source?: string | null;
  portal_payroll_files_enabled?: boolean;
  /** The current client portal switch, when an operating profile is saved. */
  client_portal_enabled?: boolean | null;
  payroll_intake_adapters?: PayrollIntakeDescriptor[];
  client_capabilities?: string[];
  client_management?: boolean;
  id: number;
  organization_id: number;
  organization_name?: string;
  name: string;
  brand_display_name?: string | null;
  brand_logo_digest?: string | null;
  brand_external_logo_url?: string | null;
  active: boolean;
  active_employees: number;
  total_employees: number;
  pay_frequency: string;
  historical_payroll_enabled: boolean;
  client_payroll_approval_required?: boolean;
  payroll_environment: 'live' | 'migration_rehearsal';
  demo?: boolean;
  test_workspace?: boolean;
  practice_portal?: boolean;
  /** The employee app switch's company rule: an active live client or demo company. */
  employee_app_switch_eligible?: boolean;
  /** Whether this company's employee app is switched on and open today. */
  employee_portal_enabled?: boolean;
  /** Whether this company passes the p3.11 final-pay rehearsal demo gate (excludes real companies, practice copies, and legacy demos). */
  final_pay_rehearsal_enabled?: boolean;
  test_workspace_purpose?: 'sandbox' | 'migration_rehearsal' | 'training_replay' | 'backup_snapshot' | null;
  test_workspace_purpose_label?: string;
  test_workspace_manifest?: Record<string, unknown>;
  test_workspace_expires_at?: string | null;
  test_workspace_archived_at?: string | null;
  test_workspace_sealed_at?: string | null;
  test_workspace_expired?: boolean;
  test_workspace_read_only?: boolean;
  workspace_can_write?: boolean;
  /** A read-only Client viewer login: workspace_can_write is false everywhere. */
  client_view_only?: boolean;
  workspace_write_permissions?: Record<string, boolean> | null;
  migration_rehearsal_status?: 'pending' | 'ready' | 'failed' | null;
  migration_source_company_id?: number | null;
  migration_source_company_name?: string | null;
  migration_source_batch_id?: number | null;
  migration_rehearsal_completed_at?: string | null;
  migration_rehearsal_error?: string | null;
}

export interface MigrationRehearsalPreview {
  source_company: { id: number; name: string };
  historical_import_batch_id: number | null;
  ready: boolean;
  blockers: string[];
  warnings: string[];
  existing_rehearsal?: { id: number; name: string; status: 'pending' | 'ready' | 'failed' } | null;
  copy_summary: {
    employees?: number;
    active_employees?: number;
    imported_pay_periods?: number;
    imported_paychecks?: number;
    retained_source_files?: number;
    source_file_bytes?: number;
    historical_adjustments?: number;
    ytd_balance_rows?: number;
  };
}

export interface TrainingReplayPreview {
  source_company: { id: number; name: string };
  ready: boolean;
  blockers: string[];
  warnings: string[];
  existing_replay?: { id: number; name: string; status: 'pending' | 'ready' | 'failed' } | null;
  practice_periods: Array<{
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: 'calculated' | 'approved' | 'committed';
    employee_count: number;
  }>;
  copy_summary: {
    employees: number;
    active_employees: number;
    baseline_pay_periods: number;
    practice_pay_periods: number;
  };
  assignable_staff: Array<{
    id: number;
    name: string;
    email: string;
    role: 'manager' | 'accountant';
  }>;
}

export type TestWorkspaceCopyMode = 'setup_only' | 'all_committed' | 'exclude_recent' | 'through_pay_period';

export interface TestWorkspacePreview {
  source_company: { id: number; name: string };
  ready: boolean;
  blockers: string[];
  warnings: string[];
  copy_mode: TestWorkspaceCopyMode;
  excluded_payrolls: number;
  cutoff_pay_period_id: number | null;
  copy_summary: {
    employees: number;
    active_employees: number;
    committed_payrolls_available: number;
    payrolls_to_copy: number;
    recent_payrolls_excluded: number;
    open_payrolls_not_copied: number;
    other_open_payrolls_not_copied: number;
  };
  recent_payrolls: Array<{
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: 'draft' | 'calculated' | 'approved' | 'committed';
    employee_count: number;
  }>;
  assignable_staff: Array<{
    id: number;
    name: string;
    email: string;
    role: 'manager' | 'accountant';
  }>;
}

export interface MigrationPromotionPeriod {
  id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  status: 'draft' | 'calculated' | 'approved' | 'committed';
  employee_count: number;
  gross_pay: number | string;
  net_pay: number | string;
}

export type PromotionPaymentDisposition = 'record_only' | 'process_in_cornerstone';

export interface MigrationPromotionPreview {
  rehearsal: { id: number; name: string; status: 'pending' | 'ready' | 'failed'; employee_count: number };
  target_company: { id: number; name: string; status: 'pending' | 'ready' | 'failed' | null; employee_count: number } | null;
  ready_to_back_up: boolean;
  ready_to_apply: boolean;
  blockers: string[];
  warnings: string[];
  employee_mapping: {
    matched: number;
    new: number;
    blockers: string[];
  };
  source_periods: MigrationPromotionPeriod[];
  replaceable_drafts: MigrationPromotionPeriod[];
  backup: {
    id: number;
    name: string;
    status: 'pending' | 'ready' | 'failed';
    employee_count: number;
    current: boolean;
  } | null;
}

export interface PromotedPaymentPreview {
  eligible: boolean;
  blockers: string[];
  pay_period_id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  paper_check_count: number;
  paper_check_total: number | string;
  direct_deposit_count: number;
  current_next_check_number: number;
  suggested_first_check_number: string | null;
  suggested_last_check_number: string | null;
  prepared_at: string | null;
  prepared_by_name: string | null;
  already_prepared?: boolean;
}

export interface CompanyDetail extends CompanyListItem {
  payroll_file_format_options?: Array<{ key: string; label: string; portal_submittable: boolean }>;
  address_line1?: string;
  address_line2?: string;
  city?: string;
  state?: string;
  zip?: string;
  ein?: string;
  phone?: string;
  email?: string;
  bank_name?: string;
  bank_address?: string;
  check_stock_type?: string;
  check_offset_x?: number;
  check_offset_y?: number;
  check_layout_config?: Record<string, unknown>;
  next_check_number?: number;
  simple_payroll_register_enabled?: boolean;
  can_update?: boolean;
  editable_fields?: string[];
  // Sent to organization admins only.
  company_type?: 'client' | 'demo';
}

export interface CompanyFormData {
  payroll_intake_source_types?: string[];
  payroll_intake_primary_portal_source?: string | null;
  client_approval_disable_reason?: string;
  name: string;
  ein?: string;
  pay_frequency: string;
  active?: boolean;
  address_line1?: string;
  address_line2?: string;
  ssa_address_line1?: string;
  ssa_address_line2?: string;
  city?: string;
  state?: string;
  zip?: string;
  phone?: string;
  email?: string;
  bank_name?: string;
  bank_address?: string;
  check_stock_type?: string;
  check_layout_config?: Record<string, unknown>;
  next_check_number?: number;
  simple_payroll_register_enabled?: boolean;
  historical_payroll_enabled?: boolean;
  client_payroll_approval_required?: boolean;
}

export interface CompanyListResponse {
  companies: CompanyListItem[];
  can_manage_clients: boolean;
  can_view_client_management?: boolean;
  can_switch_company: boolean;
  current_company_id: number;
  // Live clients that firm finance may bill or link, filtered on the server.
  billing_company_ids?: number[];
}

interface AuthApiUser {
  id: number;
  email: string;
  name: string;
  role: string;
  client_access_level?: ClientAccessLevel | null;
  organization_id?: number;
  organization_name?: string;
  company_id: number | null;
  company_name: string | null;
  employee_app_url?: string | null;
  time_entry_url?: string | null;
  employee_app_urls?: { company_id: number; company_name: string; url: string }[];
  tax_staff_entrance_url?: string | null;
  home_company_id: number | null;
  website_company_ids?: number[];
  website_companies?: Array<{ id: number; name: string }>;
  assigned_company_ids: number[];
  capabilities: string[];
  company_capabilities?: Record<string, string[]>;
}

export interface OneOffPayeeResolution {
  employee: { id: number; name: string; created: boolean } | null;
  check_ids: number[];
}

/** A contractor record made from a one-off payee's W-9. */
export interface OneOffPayeeContractorInput {
  contractor_type: 'individual' | 'business';
  first_name: string;
  middle_name?: string;
  last_name: string;
  business_name?: string;
  /** The SSN (individual) or EIN (business), digits with or without dashes. */
  tin: string;
  address_line1: string;
  address_line2?: string;
  city: string;
  state: string;
  zip: string;
  w9_on_file: boolean;
}

export const yearEndApi = {
  clients: (year: number) =>
    api.get<{ data: import('@/lib/year-end').YearEndClientsOverview }>('/admin/year_end/clients', { year }),
  checklist: (year: number, companyId: number) =>
    api.get<{ data: import('@/lib/year-end').YearEndChecklist }>('/admin/year_end/checklist', { year }, { companyId }),
  recordBridgeOverlapDecision: (input: import('@/lib/year-end').BridgeOverlapDecisionInput, companyId: number) =>
    api.post<{ data: import('@/lib/year-end').BridgeOverlapDecision }>('/admin/year_end/bridge_overlap_decisions', { decision: input }, { companyId }),
  acknowledge: (input: { tax_year: number; warning_code: string; warning_digest: string; note: string }, companyId: number) =>
    api.post<{ data: unknown }>('/admin/year_end/acknowledgements', { acknowledgement: input }, { companyId }),
  /** Links a one-off 1099 payee's checks to an existing contractor. */
  linkOneOffPayee: (input: { tax_year: number; code: string; digest: string; employee_id: number }, companyId: number) =>
    api.post<{ data: OneOffPayeeResolution }>('/admin/year_end/one_off_payees/link', { payee: input }, { companyId }),
  /** Adds a contractor record from the payee's W-9 and links the checks to it. */
  createOneOffPayeeContractor: (input: { tax_year: number; code: string; digest: string; contractor: OneOffPayeeContractorInput }, companyId: number) =>
    api.post<{ data: OneOffPayeeResolution }>('/admin/year_end/one_off_payees/contractor', { payee: input }, { companyId }),
  /** Undoes a link; the checks become a one-off payee again. employee_id is the contractor shown as linked. */
  unlinkOneOffPayee: (input: { tax_year: number; employee_id: number; check_ids: number[] }, companyId: number) =>
    api.post<{ data: OneOffPayeeResolution }>('/admin/year_end/one_off_payees/unlink', { payee: input }, { companyId }),
  /** The 1099 sign-off, bound to the inputs the reviewer saw. */
  markForm1099Ready: (input: { tax_year: number; inputs_fingerprint: string; notes?: string }, companyId: number) =>
    api.post<{ data: import('@/lib/year-end').YearEnd1099Readiness }>('/admin/year_end/form_1099_mark_ready', { form_1099: input }, { companyId }),
  /** A "Print and file" document; the checklist names its admin endpoint and params. */
  downloadDocument: (download: { path: string; params: Record<string, string | number> }, companyId: number) => {
    if (!download.path.startsWith('/admin/')) return Promise.reject(new Error('This document has no download.'));
    return api.getBlobWithParams(download.path, download.params, { companyId });
  },
};

export const companiesApi = {
  list: (params?: { active?: boolean }, options: Pick<RequestOptions, 'authToken' | 'notifyMaintenance' | 'notifyMfa'> = {}) => {
    const query = params?.active !== undefined ? `?active=${params.active}` : '';
    return api.get<CompanyListResponse>(`/companies${query}`, undefined, options);
  },
  get: (id: number, companyId?: number) =>
    api.get<{ company: CompanyDetail }>(`/admin/companies/${id}`, undefined, { companyId }),
  intakeProfile: (id: number, on?: string, companyId?: number): Promise<PayrollIntakeProfile> => {
    const query = on ? `?on=${encodeURIComponent(on)}` : '';
    return api.get<PayrollIntakeProfile>(`/admin/companies/${id}/intake_profile${query}`, undefined, { companyId: companyId ?? id });
  },
  create: (data: CompanyFormData) =>
    api.post<{ company: CompanyDetail }>('/admin/companies', { company: data }),
  update: (id: number, data: Partial<CompanyFormData>, companyId?: number) =>
    api.put<{ company: CompanyDetail }>(`/admin/companies/${id}`, { company: data }, { companyId }),
  migrationRehearsalPreview: (id: number) =>
    api.get<{ migration_rehearsal: MigrationRehearsalPreview }>(`/admin/companies/${id}/migration_rehearsal_preview`),
  createMigrationRehearsal: (id: number, input: { name?: string; historical_import_batch_id?: number; acknowledgement: string }) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/migration_rehearsal`, input),
  retryMigrationRehearsal: (id: number) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/retry_migration_rehearsal`),
  trainingReplayPreview: (id: number) =>
    api.get<{ training_replay: TrainingReplayPreview }>(`/admin/companies/${id}/training_replay_preview`),
  createTrainingReplay: (id: number, input: {
    name?: string;
    acknowledgement: string;
    assignments: Array<{ user_id: number; workspace_access_level: 'operator' | 'reviewer' | 'workspace_admin' }>;
  }) => api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/training_replay`, input),
  retryTrainingReplay: (id: number) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/retry_training_replay`),
  testWorkspacePreview: (id: number, input: {
    copy_mode: TestWorkspaceCopyMode;
    excluded_payrolls?: number;
    cutoff_pay_period_id?: number;
  }) => {
    const query = new URLSearchParams({ copy_mode: input.copy_mode });
    if (input.excluded_payrolls !== undefined) query.set('excluded_payrolls', String(input.excluded_payrolls));
    if (input.cutoff_pay_period_id !== undefined) query.set('cutoff_pay_period_id', String(input.cutoff_pay_period_id));
    return api.get<{ test_workspace: TestWorkspacePreview }>(`/admin/companies/${id}/test_workspace_preview?${query.toString()}`);
  },
  createTestWorkspace: (id: number, input: {
    name?: string;
    copy_mode: TestWorkspaceCopyMode;
    excluded_payrolls?: number;
    cutoff_pay_period_id?: number;
    expiration_days: 30 | 60 | 90 | 180;
    acknowledgement: string;
    assignments: Array<{ user_id: number; workspace_access_level: 'operator' | 'reviewer' | 'workspace_admin' }>;
  }) => api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/test_workspace`, input),
  retryTestWorkspace: (id: number) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/retry_test_workspace`),
  archiveTestWorkspace: (id: number) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/archive_test_workspace`),
  restoreTestWorkspace: (id: number) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/restore_test_workspace`),
  migrationPromotionPreview: (id: number) =>
    api.get<{ migration_promotion: MigrationPromotionPreview }>(`/admin/companies/${id}/migration_promotion_preview`),
  createMigrationPromotionBackup: (id: number, acknowledgement: string) =>
    api.post<{ company: CompanyDetail }>(`/admin/companies/${id}/migration_promotion_backup`, { acknowledgement }),
  applyMigrationPromotion: (
    id: number,
    acknowledgement: string,
    paymentDispositions: Record<number, PromotionPaymentDisposition>,
  ) => api.post<{ company: CompanyDetail; promoted_pay_period_ids: number[] }>(`/admin/companies/${id}/migration_promotion`, {
    acknowledgement,
    payment_dispositions: paymentDispositions,
  }),
  switchCompany: (companyId: number, organizationId?: number) => {
    api.setActiveCompanyId(companyId);
    api.setActiveOrganizationId(organizationId ?? null);
    if (!ownCompanyOnly) localStorage.setItem('activeCompanyId', String(companyId));
  },
  clearActiveCompanyId: () => {
    api.setActiveCompanyId(null);
    api.setActiveOrganizationId(null);
    if (!ownCompanyOnly) localStorage.removeItem('activeCompanyId');
  },
  getActiveCompanyId: (): number | null => {
    if (ownCompanyOnly) return api.getActiveCompanyId();
    const stored = localStorage.getItem('activeCompanyId');
    return stored ? parseInt(stored, 10) : null;
  },
  initFromStorage: () => {
    if (ownCompanyOnly) return;
    const stored = localStorage.getItem('activeCompanyId');
    if (stored) {
      api.setActiveCompanyId(parseInt(stored, 10));
    }
  },
};

export type ScheduleSource = 'operator_confirmed' | 'production_inferred' | 'legacy_system_default';
export type ScheduleConfirmationStatus = 'confirmed' | 'needs_confirmation';

export interface CompanyPayScheduleSetting {
  id?: number;
  frequency: 'weekly' | 'biweekly' | 'semimonthly' | 'monthly';
  period_rule: 'manual' | 'weekly' | 'biweekly' | 'semimonthly' | 'semimonthly_nth_weekdays';
  period_start_weekday?: number | null;
  period_anchor_date?: string | null;
  semimonthly_weekday?: number | null;
  semimonthly_first_ordinal?: number | null;
  semimonthly_second_ordinal?: number | null;
  pay_date_rule: 'manual' | 'days_after_period_end' | 'semimonthly_15th_and_month_end';
  pay_date_offset_days?: number | null;
  payday_exception_reason?: string | null;
  payday_exception_ends_on?: string | null;
  payroll_cutoff_days_before: number;
  time_tracking_cutoff_rule: 'before_pay_date' | 'after_previous_regular_payday';
  time_tracking_cutoff_days: number;
  payroll_cutoff_at_minutes: number;
  timezone: string;
  source: ScheduleSource;
  confirmation_status: ScheduleConfirmationStatus;
  confirmed_at?: string | null;
  effective_on: string;
  ends_on?: string | null;
  notes?: string | null;
  client_files_due_days_before_payday?: number | null;
  client_approval_due_days_before_payday?: number | null;
}

/** C-01 firm schedule dates for one pay cycle (payroll.firm_ops). Not statutory tax deposit dates. */
export interface FirmScheduleDates {
  files_due_on: string | null;
  approval_due_on: string | null;
  pay_date: string | null;
  files_due_overridden: boolean;
  approval_due_overridden: boolean;
  files_due_saved_override?: string | null;
  approval_due_saved_override?: string | null;
  files_due_clamped?: boolean;
  approval_due_clamped?: boolean;
  warnings: string[];
}

export interface CompanyWorkweekSetting {
  id?: number;
  starts_on_weekday: number;
  starts_at_minutes: number;
  timezone: string;
  source: ScheduleSource;
  confirmation_status: ScheduleConfirmationStatus;
  confirmed_at?: string | null;
  effective_on: string;
  ends_on?: string | null;
  notes?: string | null;
}

export type PaydayRuleKey = 'keep_in_calendar_year' | 'previous_business_day' | 'next_business_day' | 'no_shift';
export type PaydayCalendarKey = 'fed_and_guam' | 'fed_only';

export interface PaydayDecision {
  scheduled_on: string;
  pay_on: string;
  // 'recorded' only in year calendars: a saved pay period's stored date.
  status: 'on_schedule' | 'kept' | 'shifted' | 'needs_decision' | 'calendar_unavailable' | 'recorded';
  pay_period_id?: number;
  rule: PaydayRuleKey;
  rule_label: string;
  calendar: PaydayCalendarKey;
  closure: string | null;
  reason: string | null;
  year_change: boolean;
  requires_confirmation: boolean;
  previous_on: string | null;
  next_on: string | null;
  limit_on: string | null;
  floor_on: string | null;
  period_end: string;
}

export interface PaydayCountFlag {
  code: 'extra_payday' | 'short_payday_year';
  year: number;
  count: number;
  expected: number;
  message: string;
  salary_choice?: string;
}

export interface PaydayYearCalendar {
  year: number;
  frequency: string;
  rule: PaydayRuleKey;
  rule_label: string;
  calendar: PaydayCalendarKey;
  pay_dates: PaydayDecision[];
  count: number;
  scheduled_count: number;
  expected_count: number | null;
  flags: PaydayCountFlag[];
  schedule_effective_on: string;
  schedule_ends_on: string | null;
}

export interface PayScheduleSuggestedPeriod {
  start_date: string;
  end_date: string;
  pay_date: string | null;
}

export interface OpenCalculatedHistoryRun {
  id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
}

export interface PayScheduleSettingsResponse {
  pay_schedule_settings: {
    pay_schedule: CompanyPayScheduleSetting;
    upcoming_pay_schedule?: CompanyPayScheduleSetting | null;
    aire_connected?: boolean;
    workweek: CompanyWorkweekSetting;
    firm_ops_enabled?: boolean;
    firm_deadline_defaults?: {
      client_files_due_days_before_payday: number;
      client_approval_due_days_before_payday: number;
      max_days_before_payday: number;
    };
    next_firm_schedule?: (FirmScheduleDates & { start_date: string; end_date: string }) | null;
    payday_rule?: { rule: PaydayRuleKey; rule_label: string; calendar: PaydayCalendarKey };
    payday_rule_at_effective_on?: { rule: PaydayRuleKey; rule_label: string; calendar: PaydayCalendarKey } | null;
    operating_profile_lock_version?: number;
    suggested_period?: PayScheduleSuggestedPeriod | null;
    open_calculated_history_runs?: OpenCalculatedHistoryRun[];
  };
}

/** The schedule fields the Pay schedule form saves. */
export type PayScheduleChange = Pick<CompanyPayScheduleSetting, 'frequency' | 'period_rule' | 'period_start_weekday' | 'period_anchor_date' | 'semimonthly_weekday' | 'semimonthly_first_ordinal' | 'semimonthly_second_ordinal' | 'pay_date_rule' | 'pay_date_offset_days' | 'payroll_cutoff_days_before' | 'payroll_cutoff_at_minutes' | 'time_tracking_cutoff_rule' | 'time_tracking_cutoff_days' | 'timezone' | 'notes' | 'payday_exception_reason' | 'payday_exception_ends_on' | 'client_files_due_days_before_payday' | 'client_approval_due_days_before_payday'>;

export const payScheduleSettingsApi = {
  get: (params?: { effective_on?: string }, options?: { signal?: AbortSignal }) =>
    api.get<PayScheduleSettingsResponse>(
      '/admin/pay_schedule_settings',
      params?.effective_on ? { effective_on: params.effective_on } : undefined,
      options,
    ),
  /** Changing the time-tracking lock rule can need a fresh sign-in check: send it with `useStepUpPut`. */
  update: (data: {
    effective_on: string;
    workweek_only?: true;
    payday_non_business_day_rule?: PaydayRuleKey;
    operating_profile_lock_version?: number;
    pay_schedule?: PayScheduleChange;
    workweek: Pick<CompanyWorkweekSetting, 'starts_on_weekday' | 'starts_at_minutes' | 'timezone' | 'notes'>;
  }, put: SendPost) => put<PayScheduleSettingsResponse>('/admin/pay_schedule_settings', { pay_schedule_settings: data }),
  paydayProposal: (startDate: string, endDate: string) =>
    api.get<{ payday_decision: PaydayDecision | null; pay_count?: { year: number; count: number; expected_count: number | null; flags: PaydayCountFlag[] } | null }>(
      '/admin/pay_schedule_settings/payday_proposal', { start_date: startDate, end_date: endDate }
    ),
  paydayCalendar: (year: number) =>
    api.get<{ payday_calendar: PaydayYearCalendar | null; reason?: string }>('/admin/pay_schedule_settings/payday_calendar', { year }),
  /** The next paydays from the saved schedule; the day counts preview unsaved Files due / Approve by. */
  upcomingPaydays: (params: UpcomingPaydaysParams = {}, options?: { signal?: AbortSignal }) =>
    api.get<UpcomingPaydaysResponse>('/admin/pay_schedule_settings/upcoming_paydays', params, options),
  /** The coming paydays now and with an unsaved schedule. Saves nothing. */
  paydayPreview: (params: PaydayPreviewParams, options?: { signal?: AbortSignal }) =>
    api.get<PaydayPreviewResponse>('/admin/pay_schedule_settings/payday_preview', params, options),
};

/** What a save sends for the schedule, without its blanks and free text, plus the start date and holiday rule. */
export type PaydayPreviewParams = { effective_on: string; payday_non_business_day_rule?: PaydayRuleKey }
  & { [Field in keyof Omit<PayScheduleChange, 'notes' | 'payday_exception_reason'>]?: string | number };

export type PaydayPreviewRow = {
  start_date: string;
  end_date: string;
  pay_date: string;
  /** A payroll exists for this period, so its date stays whatever the schedule says. */
  payroll_made: boolean;
  /** The holiday rule can't settle this date; a person chooses it. */
  needs_decision: boolean;
};

export interface PaydayPreviewResponse {
  current_paydays: PaydayPreviewRow[];
  proposed_paydays: PaydayPreviewRow[];
  reason: string | null;
}

export type UpcomingPaydaysParams = {
  count?: number;
  effective_on?: string;
  /** '' (blank) uses the default; omit both to show the saved values. */
  files_due_days?: number | '';
  approval_due_days?: number | '';
};

export type UpcomingPayday = {
  start_date: string;
  end_date: string;
  pay_date: string;
  /** The payday the schedule gives, only when someone set a different one on this pay period. */
  schedule_pay_date?: string;
} & Partial<Omit<FirmScheduleDates, 'pay_date'>>;

export interface UpcomingPaydaysResponse {
  upcoming_paydays: UpcomingPayday[];
  firm_ops_enabled: boolean;
  reason: string | null;
}

// Initialize from localStorage on module load
companiesApi.initFromStorage();

export interface ClientEmployeeUpdateResponse {
  data: Employee;
  change_request?: EmployeeChangeRequest | null;
  w4_request?: Pick<EmployeeChangeRequest, 'id' | 'status' | 'request_kind'>;
  w4_election_id?: number;
  applied_direct_fields?: string[];
  contact_warnings?: import('@/types').EmployeeContactWarning[];
  warnings?: string[];
  message?: string;
}

// Paging metadata from list endpoints capped by the API's BoundedListPagination.
export interface BoundedListMeta {
  current_page: number;
  total_pages: number;
  total_count: number;
  per_page: number;
}

export interface ClientDocumentListMeta extends BoundedListMeta {
  employee_linked_count: number;
}

export interface AdminClientDocumentListMeta extends BoundedListMeta {
  employee_linked_count?: number;
  unique_uploaders_count?: number;
  sensitive_documents_visible?: boolean;
  from_client_count?: number;
  from_firm_count?: number;
}

export type BoundedListParams = { page?: number; per_page?: number };

export interface ClientDocument {
  submission_groups?: { id: number; label: string; submitted_at?: string | null }[];
  /** Staff lists only: a payroll was built from this file, so it can't be deleted. */
  used_in_payroll?: boolean;
  reviewed_at?: string | null;
  reviewed_by_id?: number | null;
  id: number;
  title: string;
  category: string;
  file_name: string;
  content_type: string;
  file_size: number;
  notes?: string | null;
  employee_id?: number | null;
  employee_name?: string | null;
  uploaded_by_id: number;
  uploaded_by_name?: string | null;
  visible_to_client: boolean;
  /** Staff lists only: who at the client can see the file now, after the category rules. */
  client_visibility?: 'shared' | 'uploader_only' | 'staff_only';
  shared_by_staff: boolean;
  created_at: string;
  archived_at?: string | null;
  archived_by_id?: number | null;
  scan_status?: 'not_scanned' | 'pending' | 'clean' | 'infected' | 'error';
  preview_status: 'pending' | 'processing' | 'ready' | 'failed' | 'not_required';
  preview_available: boolean;
  preview_generated_at?: string | null;
  preview_content_type?: string | null;
  preview_error?: string | null;
}

export interface ClientDocumentsUploadResponse {
  data: ClientDocument[];
  message?: string;
}

export type EmployeeDocumentRequirementStatus = 'missing' | 'received' | 'verified' | 'rejected' | 'waived';

export interface EmployeeDocumentRequirement {
  id: number;
  employee_id: number;
  requirement_type: 'identity_and_work_authorization' | 'withholding_election' | 'contractor_tax_form';
  label: string;
  status: EmployeeDocumentRequirementStatus;
  required_for_payroll: boolean;
  due_on?: string | null;
  received_at?: string | null;
  reviewed_at?: string | null;
  reviewed_by_name?: string | null;
  review_note?: string | null;
  lock_version: number;
  document_attached: boolean;
  client_document_id?: number | null;
  document_title?: string | null;
  updated_at: string;
  history?: Array<{
    id: number;
    event_type: 'document_received' | 'status_changed';
    from_status?: EmployeeDocumentRequirementStatus | null;
    to_status: EmployeeDocumentRequirementStatus;
    document_title?: string | null;
    actor_name?: string | null;
    note?: string | null;
    created_at: string;
  }>;
}

export interface EmployeeDocumentReadinessResponse {
  data: EmployeeDocumentRequirement[];
  readiness: {
    total: number;
    required: number;
    satisfied: number;
    ready_for_payroll: boolean;
    missing?: string[];
  };
}

export type ClientPortalMessageKind = 'message' | 'file_request' | 'file_response' | 'file_request_accepted' | 'file_request_asked_again' | 'file_request_withdrawn';
export type PortalFileRequestStatus = 'requested' | 'responded' | 'accepted' | 'withdrawn';

export interface PortalFileRequest {
  id: number;
  thread_id: number;
  title: string;
  category: string;
  employee_id?: number | null;
  employee_name?: string | null;
  payroll_submission_period_id?: number | null;
  payroll_submission_period_label?: string | null;
  due_on?: string | null;
  status: PortalFileRequestStatus;
  status_label: string;
  requested_by_name?: string | null;
  request_message_id?: number | null;
  last_response_message_id?: number | null;
  responded_by_name?: string | null;
  responded_at?: string | null;
  /** Who set the last sent file aside while the request waits for the right one. */
  last_response_set_aside_by?: 'client' | 'staff' | 'unknown' | null;
  resolved_by_name?: string | null;
  resolved_at?: string | null;
  created_at: string;
  lock_version: number;
}

export interface ClientPortalMessage {
  id: number;
  thread_id: number;
  kind?: ClientPortalMessageKind;
  body?: string | null;
  author_id?: number | null;
  author_name?: string | null;
  author_role?: string | null;
  author_audience?: 'client' | 'staff' | 'unknown';
  created_at: string;
  /** The first attachment, kept for older readers. */
  document?: ClientDocument | null;
  documents?: ClientDocument[];
  file_request?: PortalFileRequest | null;
  /** This sent file is the one the client said was wrong; it stays marked after a newer file or a withdrawal. */
  marked_wrong?: boolean;
}

export type PortalMessagePayload = { body?: string; document_ids?: number[]; idempotency_key: string };
export type PortalFileRequestStep = { data: PortalFileRequest; message: ClientPortalMessage };

export interface PortalActivityEvent {
  id: number;
  actor_name: string;
  action: string;
  subject_name: string;
  headline: string;
  created_at: string;
}

export interface PortalReadDisplay {
  foreground: true;
  display_token: string;
  displayed_message_ids: number[];
}

export interface ClientPortalThread {
  id: number;
  company_id: number;
  subject: string;
  status: 'open' | 'resolved';
  created_by_id?: number | null;
  created_by_name?: string | null;
  resolved_by_id?: number | null;
  resolved_by_name?: string | null;
  resolved_at?: string | null;
  last_message_at?: string | null;
  unread: boolean;
  created_at: string;
  updated_at: string;
  latest_message?: ClientPortalMessage | null;
  messages?: ClientPortalMessage[];
  display_token?: string;
  open_file_request_count?: number;
}

export interface EmployeeRaisePlan {
  revision: string;
  main: { label: string; from_cents: number; to_cents: number; current_cents?: number; refusal?: string | null };
  jobs: {
    id: number;
    label: string;
    from_cents: number;
    current_cents?: number | null;
    starts_on?: string | null;
    moves: boolean;
    selectable: boolean;
    note?: string | null;
    refusal?: string | null;
  }[];
}

export interface EmployeeChangeRequest {
  raise_plan?: EmployeeRaisePlan;
  applied_raise_jobs?: { id: number; label: string; from_cents: number; to_cents: number; starts_on: string }[];
  profile_address?: boolean;
  note_visible_to_employee?: boolean;
  can_review?: boolean;
  proposed_compensation_effective_on?: string | null;
  id: number;
  status: 'pending' | 'approved' | 'rejected' | 'cancelled' | 'superseded';
  request_kind: 'create' | 'update' | 'w4' | 'termination' | 'rehire';
  /** Piece 2b: the client's raise, leaving or return, with the date they asked for. */
  people_request_kind?: 'raise' | 'termination' | 'rehire' | null;
  /** The request carries a contractor's W-9 details, which the firm checks. */
  carries_w9?: boolean;
  requested_effective_on?: string | null;
  /** A client's approved raise: the date staff put it on payroll from. */
  applied_effective_on?: string | null;
  /** A leaving or return asked for a later date: staff can finish it on this day. */
  finish_on?: string | null;
  /** key names the warning (kind, payroll, date); an approval sends back the keys staff saw. */
  approval_warnings?: { code: string; key: string; message: string }[];
  /** The date approval_warnings are for: the Raise starts date asked about, or the leaving or return date. */
  approval_warnings_for?: string | null;
  /** Set on a staff approval of a raise, leaving or return. */
  message?: string;
  apply_by_pay_date?: string | null;
  can_attach_w4_scan?: boolean;
  company_id?: number;
  due_on?: string | null;
  received_on?: string | null;
  employee_id: number;
  employee_name: string;
  requested_by_id: number;
  requested_by_name?: string | null;
  reviewed_by_id?: number | null;
  reviewed_by_name?: string | null;
  request_notes?: string | null;
  review_notes?: string | null;
  proposed_changes?: Record<string, unknown>;
  original_values?: Record<string, unknown>;
  direct_changes_applied?: Record<string, unknown>;
  created_at: string;
  reviewed_at?: string | null;
}

export interface Form500Fields {
  pay_period_id?: number | null;
  company_name: string;
  company_address_line1: string;
  company_address_line2: string;
  company_city: string;
  company_state: string;
  company_zip: string;
  employer_identification_number: string;
  total_taxes_dollars: string;
  total_taxes_cents: string;
  tax_year: string;
  tax_period_quarter: number;
  notes?: string;
  pay_date?: string | null;
  period_label?: string | null;
  income_tax_withholding_on_wages: boolean;
  tax_withholding_30_percent: boolean;
  corporate_estimated_tax: boolean;
  income_tax_withholding_1099: boolean;
}

// ============================================================
// Company Assignments (RBAC)
// ============================================================
export interface CompanyAssignment {
  client_management?: boolean;
  id: number;
  user_id: number;
  user_name: string;
  user_email: string;
  company_id: number;
  company_name: string;
  test_workspace: boolean;
  workspace_access_level?: 'operator' | 'reviewer' | 'workspace_admin' | null;
  expires_at?: string | null;
  granted_by_id?: number | null;
  granted_by_name?: string | null;
  created_at: string;
}

export const companyAssignmentsApi = {
  list: (userId?: number) =>
    api.get<{ data: CompanyAssignment[] }>(`/admin/company_assignments${userId ? `?user_id=${userId}` : ''}`),
  create: (data: { user_id: number; company_id: number; workspace_access_level?: 'operator' | 'reviewer' | 'workspace_admin'; expires_at?: string }) =>
    api.post<{ data: CompanyAssignment }>('/admin/company_assignments', { company_assignment: data }),
  updateClientManagement: (id: number, enabled: boolean): Promise<{ data: CompanyAssignment }> =>
    api.patch<{ data: CompanyAssignment }>(`/admin/company_assignments/${id}`, {
      company_assignment: { client_management: enabled },
    }),
  remove: (id: number) =>
    api.delete(`/admin/company_assignments/${id}`),
  bulkUpdate: (userId: number, companyIds: number[]) =>
    api.put<{ data: CompanyAssignment[] }>('/admin/company_assignments/bulk_update', {
      user_id: userId,
      company_ids: companyIds,
    }),
};

// ============================================================
// Payroll Parity Reports (PDF Downloads)
// ============================================================
export const payrollReportsApi = {
  payrollSummaryByEmployeePdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/payroll_summary_by_employee_pdf', { pay_period_id: payPeriodId }),
  payrollSummaryByEmployeeXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/payroll_summary_by_employee_xlsx', { pay_period_id: payPeriodId }),
  deductionsContributionsPdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/deductions_contributions_pdf', { pay_period_id: payPeriodId }),
  deductionsContributionsXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/deductions_contributions_xlsx', { pay_period_id: payPeriodId }),
  paycheckHistoryPdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/paycheck_history_pdf', { pay_period_id: payPeriodId }),
  paycheckHistoryXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/paycheck_history_xlsx', { pay_period_id: payPeriodId }),
  retirementPlansPdf: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/retirement_plans_pdf', { pay_period_id: payPeriodId }),
  retirementPlansXlsx: (payPeriodId: number) =>
    api.getBlobWithParams('/admin/reports/retirement_plans_xlsx', { pay_period_id: payPeriodId }),
  installmentLoansPdf: (asOfDate?: string, payPeriodId?: number) =>
    api.getBlobWithParams('/admin/reports/installment_loans_pdf', { as_of_date: asOfDate, pay_period_id: payPeriodId }),
  installmentLoansXlsx: (asOfDate?: string, payPeriodId?: number) =>
    api.getBlobWithParams('/admin/reports/installment_loans_xlsx', { as_of_date: asOfDate, pay_period_id: payPeriodId }),
  transmittalLogPdf: (payPeriodId: number, options?: TransmittalOptions) =>
    api.postBlob('/admin/reports/transmittal_log_pdf', {
      pay_period_id: payPeriodId,
      preparer_name: options?.preparerName,
      transmittal_date: options?.transmittalDate,
      notes: options?.notes,
      report_list: options?.reportList,
      check_number_first: options?.checkNumberFirst,
      check_number_last: options?.checkNumberLast,
      payroll_check_numbers: options?.payrollCheckNumbers,
      non_employee_check_numbers: options?.nonEmployeeCheckNumbers,
      custom_entries: options?.customEntries,
    }),
  fullPrintPackagePdf: (payPeriodId: number, options?: TransmittalOptions) =>
    api.postBlob('/admin/reports/full_print_package_pdf', {
      pay_period_id: payPeriodId,
      preparer_name: options?.preparerName,
      transmittal_date: options?.transmittalDate,
      notes: options?.notes,
      report_list: options?.reportList,
      check_number_first: options?.checkNumberFirst,
      check_number_last: options?.checkNumberLast,
      payroll_check_numbers: options?.payrollCheckNumbers,
      non_employee_check_numbers: options?.nonEmployeeCheckNumbers,
      custom_entries: options?.customEntries,
    }),
};

// ============================================================
// Employee Loans API
// ============================================================
import type { EmployeeLoan, LoanSchedule, NonEmployeeCheck, ReviewedCheck } from '../types';

export const employeeLoansApi = {
  list: (params?: { employee_id?: number; status?: string }) =>
    api.get<{
      loans: EmployeeLoan[];
      loan_schedules: LoanSchedule[];
      setup_gaps: LoanSchedule[];
      loan_schedules_enabled?: boolean;
      can_manage_loan_schedule_exceptions?: boolean;
    }>('/admin/employee_loans', params),
  get: (id: number) =>
    api.get<{ loan: EmployeeLoan }>(`/admin/employee_loans/${id}`),
  getLoanSchedule: (id: number) =>
    api.get<{ loan_schedule: import('@/types').EmployeeLoanScheduleDetail }>(`/admin/employee_loans/${id}/loan_schedule`),
  create: (data: {
    employee_id: number; name: string; tracking_mode: EmployeeLoan['tracking_mode']; original_amount?: number;
    opening_balance?: number; payment_amount?: number; start_date?: string; first_deduction_date?: string;
    balance_as_of?: string; balance_source?: EmployeeLoan['balance_source'];
    principal_amount_known?: boolean; balance_setup_mode?: 'new_loan' | 'existing_balance';
    schedule_kind?: LoanSchedule['kind'] | 'new'; schedule_id?: number; schedule_fingerprint?: string;
    deduction_type_id?: number; deduction_schedule?: import('@/types').LoanDeductionSchedule; notes?: string;
  }) =>
    api.post<{ loan: EmployeeLoan }>('/admin/employee_loans', { employee_loan: data }),
  update: (id: number, data: Partial<{ name: string; payment_amount: number; first_deduction_date: string; deduction_schedule: import('@/types').LoanDeductionSchedule; notes: string; deduction_type_id: number }>) =>
    api.patch<{ loan: EmployeeLoan }>(`/admin/employee_loans/${id}`, { employee_loan: data }),
  delete: (id: number) =>
    api.delete<{ message: string }>(`/admin/employee_loans/${id}`),
  recordPayment: (id: number, amount: number, date?: string, notes?: string, applyToCarriedAmount?: boolean) =>
    api.post<{ loan: EmployeeLoan; amount_applied: number }>(`/admin/employee_loans/${id}/record_payment`, {
      amount,
      date,
      notes,
      ...(applyToCarriedAmount === undefined ? {} : { apply_to_carried_amount: applyToCarriedAmount }),
    }),
  waiveScheduledCarry: (id: number, amount: number | undefined, reason: string) =>
    api.post<{
      waiver: { id: number; amount: string; reason: string };
      loan: EmployeeLoan;
      loan_schedule: import('@/types').EmployeeLoanScheduleDetail;
    }>(`/admin/employee_loans/${id}/waive_scheduled_carry`, {
      ...(amount === undefined ? {} : { amount: amount.toFixed(2) }),
      reason,
    }),
  recordAddition: (id: number, amount: number, date?: string, notes?: string) =>
    api.post<{ loan: EmployeeLoan }>(`/admin/employee_loans/${id}/record_addition`, { amount, date, notes }),
  markPaidOff: (id: number, date?: string, notes?: string) =>
    api.post<{ loan: EmployeeLoan }>(`/admin/employee_loans/${id}/mark_paid_off`, { date, notes }),
  undoPaidOff: (id: number, status: import('@/types').LoanPayoffUndoStatus, reason: string, version: string) =>
    api.post<{ loan: EmployeeLoan; affected_payrolls: import('@/types').LoanRecalculationPayroll[] | null }>(`/admin/employee_loans/${id}/undo_paid_off`, { status, reason, expected_version: version }),
  suspend: (id: number, notes?: string) =>
    api.post<{ loan: EmployeeLoan }>(`/admin/employee_loans/${id}/suspend`, { notes }),
  reactivate: (id: number, notes?: string) =>
    api.post<{ loan: EmployeeLoan; affected_payrolls: import('@/types').LoanRecalculationPayroll[] | null }>(`/admin/employee_loans/${id}/reactivate`, { notes }),
  stop: (id: number, reason: string) =>
    api.post<{ loan: EmployeeLoan }>(`/admin/employee_loans/${id}/stop`, { reason }),
};

export const clientDocumentsApi = {
  list: (params?: { category?: string; employee_id?: number; search?: string; attachable?: boolean } & BoundedListParams) =>
    api.get<{ data: ClientDocument[]; meta: ClientDocumentListMeta }>('/client/documents', params),
  upload: (formData: FormData, companyId?: number) =>
    api.postForm<ClientDocumentsUploadResponse>('/client/documents', formData, { companyId }),
  preview: (id: number) =>
    api.getBlobWithParams(`/client/documents/${id}/preview`, undefined, { notifyMaintenance: false }),
  opened: (id: number): Promise<void> => api.post<void>(`/client/documents/${id}/opened`, undefined, { notifyMaintenance: false }),
  activity: (id: number, page = 1): Promise<{ data: PortalActivityEvent[]; meta: BoundedListMeta }> => api.get<{ data: PortalActivityEvent[]; meta: BoundedListMeta }>(`/client/documents/${id}/activity`, { page }),
  download: (id: number) =>
    api.getBlobWithParams(`/client/documents/${id}/download`),
  delete: (id: number) =>
    api.delete<{ data: ClientDocument; message: string } | undefined>(`/client/documents/${id}`),
};

export const clientEmployeeDocumentRequirementsApi = {
  list: (employeeId: number) =>
    api.get<EmployeeDocumentReadinessResponse>(`/client/employees/${employeeId}/document_requirements`),
};

export const clientPortalThreadsApi = {
  unreadCount: (): Promise<{ data: { unread_count: number } }> => api.get<{ data: { unread_count: number } }>('/client/portal_threads/unread_count'),
  list: (params?: { status?: string } & BoundedListParams) =>
    api.get<{ data: ClientPortalThread[]; meta: BoundedListMeta }>('/client/portal_threads', params),
  get: (id: number) =>
    api.get<{ data: ClientPortalThread }>(`/client/portal_threads/${id}`),
  create: (data: { subject: string; body?: string; document_id?: number; document_ids?: number[]; idempotency_key: string }) =>
    api.post<{ data: ClientPortalThread }>('/client/portal_threads', data),
  update: (id: number, data: { subject?: string; status?: 'open' | 'resolved' }) =>
    api.patch<{ data: ClientPortalThread }>(`/client/portal_threads/${id}`, data),
  activity: (id: number, page = 1): Promise<{ data: PortalActivityEvent[]; meta: BoundedListMeta }> => api.get<{ data: PortalActivityEvent[]; meta: BoundedListMeta }>(`/client/portal_threads/${id}/activity`, { page }),
  markRead: (id: number, data: PortalReadDisplay): Promise<{ data: ClientPortalThread }> =>
    api.post<{ data: ClientPortalThread }>(`/client/portal_threads/${id}/mark_read`, data, { notifyMaintenance: false }),
  createMessage: (threadId: number, data: { body?: string; document_id?: number; document_ids?: number[]; idempotency_key: string }): Promise<{ data: ClientPortalMessage }> =>
    api.post<{ data: ClientPortalMessage }>(`/client/portal_threads/${threadId}/messages`, data),
};

export type ClientTeamAccessRequestType = 'add_user' | 'remove_user' | 'change_role';

export interface ClientTeamAccessMember {
  id: number;
  name: string;
  email: string;
  access_level: ClientAccessLevel;
  access_level_label: 'Manager' | 'View-only';
  status: 'active' | 'invited';
  status_label: 'Active' | 'Invited';
  last_sign_in_at: string | null;
  is_current_user: boolean;
}

export interface ClientTeamAccessResponse {
  company: {
    id: number;
    name: string;
  };
  members: ClientTeamAccessMember[];
  counts: {
    total: number;
    managers: number;
    viewers: number;
    active: number;
    invited: number;
  };
}

export interface ClientTeamAccessChangeRequestPayload {
  request_type: ClientTeamAccessRequestType;
  target_user_id?: number;
  target_name?: string;
  target_email?: string;
  requested_role?: ClientAccessLevel;
  notes?: string;
  idempotency_key: string;
}

export interface ClientTeamAccessChangeRequestResponse {
  thread_id: number;
  message_id: number;
  thread: ClientPortalThread;
  message: ClientPortalMessage;
  request: {
    request_type: ClientTeamAccessRequestType;
    target_user_id: number | null;
    target_name: string;
    target_email: string;
    current_role: ClientAccessLevel | null;
    requested_role: ClientAccessLevel | null;
    notes: string | null;
  };
}

export const clientTeamAccessApi = {
  get: (): Promise<ClientTeamAccessResponse> =>
    api.get<ClientTeamAccessResponse>('/client/team_access'),
  createChangeRequest: (data: ClientTeamAccessChangeRequestPayload): Promise<ClientTeamAccessChangeRequestResponse> =>
    api.post<ClientTeamAccessChangeRequestResponse>('/client/team_access/change_requests', data),
};

export const adminClientDocumentsApi = {
  list: (params?: { category?: string; employee_id?: number; uploaded_by_id?: number; search?: string; attachable?: boolean; sent_by?: 'client' | 'firm' } & BoundedListParams) =>
    api.get<{ data: ClientDocument[]; meta: AdminClientDocumentListMeta }>('/admin/client_documents', params),
  get: (id: number) => api.get<{ data: ClientDocument }>(`/admin/client_documents/${id}`),
  review: (id: number) => api.post<{ data: ClientDocument }>(`/admin/client_documents/${id}/review`),
  upload: (formData: FormData, companyId?: number) =>
    api.postForm<ClientDocumentsUploadResponse>('/admin/client_documents', formData, { companyId }),
  preview: (id: number) =>
    api.getBlobWithParams(`/admin/client_documents/${id}/preview`, undefined, { notifyMaintenance: false }),
  opened: (id: number): Promise<void> => api.post<void>(`/admin/client_documents/${id}/opened`, undefined, { notifyMaintenance: false }),
  activity: (id: number, page = 1): Promise<{ data: PortalActivityEvent[]; meta: BoundedListMeta }> => api.get<{ data: PortalActivityEvent[]; meta: BoundedListMeta }>(`/admin/client_documents/${id}/activity`, { page }),
  download: (id: number, companyId?: number) =>
    api.getBlobWithParams(`/admin/client_documents/${id}/download`, undefined, { companyId }),
  unarchive: (id: number) =>
    api.post<{ data: ClientDocument; message: string }>(`/admin/client_documents/${id}/unarchive`),
  delete: (id: number) =>
    api.delete<{ data: ClientDocument; message: string } | undefined>(`/admin/client_documents/${id}`),
};

export const adminEmployeeDocumentRequirementsApi = {
  list: (employeeId: number) =>
    api.get<EmployeeDocumentReadinessResponse>(`/admin/employees/${employeeId}/document_requirements`),
  update: (
    employeeId: number,
    requirementId: number,
    data: {
      status: Exclude<EmployeeDocumentRequirementStatus, 'missing'>;
      client_document_id?: number;
      review_note?: string;
      lock_version: number;
    },
  ) => api.patch<EmployeeDocumentReadinessResponse>(
    `/admin/employees/${employeeId}/document_requirements/${requirementId}`,
    { document_requirement: data },
  ),
};

export const adminPortalThreadsApi = {
  unreadCount: (): Promise<{ data: { unread_count: number } }> => api.get<{ data: { unread_count: number } }>('/admin/portal_threads/unread_count'),
  list: (params?: { status?: string } & BoundedListParams) =>
    api.get<{ data: ClientPortalThread[]; meta: BoundedListMeta }>('/admin/portal_threads', params),
  get: (id: number) =>
    api.get<{ data: ClientPortalThread }>(`/admin/portal_threads/${id}`),
  create: (data: { subject: string; body?: string; document_id?: number; document_ids?: number[]; idempotency_key: string }) =>
    api.post<{ data: ClientPortalThread }>('/admin/portal_threads', data),
  update: (id: number, data: { subject?: string; status?: 'open' | 'resolved' }) =>
    api.patch<{ data: ClientPortalThread }>(`/admin/portal_threads/${id}`, data),
  activity: (id: number, page = 1): Promise<{ data: PortalActivityEvent[]; meta: BoundedListMeta }> => api.get<{ data: PortalActivityEvent[]; meta: BoundedListMeta }>(`/admin/portal_threads/${id}/activity`, { page }),
  markRead: (id: number, data: PortalReadDisplay): Promise<{ data: ClientPortalThread }> =>
    api.post<{ data: ClientPortalThread }>(`/admin/portal_threads/${id}/mark_read`, data, { notifyMaintenance: false }),
  createMessage: (threadId: number, data: { body?: string; document_id?: number; document_ids?: number[]; idempotency_key: string }): Promise<{ data: ClientPortalMessage }> =>
    api.post<{ data: ClientPortalMessage }>(`/admin/portal_threads/${threadId}/messages`, data),
};

export const clientPortalFileRequestsApi = {
  respond: (id: number, data: PortalMessagePayload): Promise<PortalFileRequestStep> =>
    api.post<PortalFileRequestStep>(`/client/portal_file_requests/${id}/respond`, data),
  markWrongFile: (id: number, data: { response_message_id: number; idempotency_key: string }): Promise<PortalFileRequestStep> =>
    api.post<PortalFileRequestStep>(`/client/portal_file_requests/${id}/mark_wrong_file`, data),
};

export type NewPortalFileRequest = {
  title: string; category: string; employee_id?: number; payroll_submission_period_ref?: string; due_on?: string;
  body?: string; thread_id?: number; idempotency_key: string;
};

export const adminPortalFileRequestsApi = {
  /** Requests still open for the selected client, newest first. */
  list: (params?: BoundedListParams): Promise<{ data: PortalFileRequest[]; meta: BoundedListMeta }> =>
    api.get<{ data: PortalFileRequest[]; meta: BoundedListMeta }>('/admin/portal_file_requests', params),
  create: (data: NewPortalFileRequest): Promise<{ data: PortalFileRequest; thread: ClientPortalThread }> =>
    api.post<{ data: PortalFileRequest; thread: ClientPortalThread }>('/admin/portal_file_requests', data),
  accept: (id: number, data: { response_message_id: number; body?: string; idempotency_key: string }): Promise<PortalFileRequestStep> =>
    api.post<PortalFileRequestStep>(`/admin/portal_file_requests/${id}/accept`, data),
  askAgain: (id: number, data: { response_message_id: number; body: string; idempotency_key: string }): Promise<PortalFileRequestStep> =>
    api.post<PortalFileRequestStep>(`/admin/portal_file_requests/${id}/ask_again`, data),
  withdraw: (id: number, data: { body?: string; idempotency_key: string }): Promise<PortalFileRequestStep> =>
    api.post<PortalFileRequestStep>(`/admin/portal_file_requests/${id}/withdraw`, data),
};

export interface EmployeeContactActivity {
  id: number;
  employee_id: number;
  employee_name: string;
  changed_by_name: string | null;
  change_kind: 'contact' | 'address' | 'delivery_consent';
  before_values: Record<string, unknown>;
  after_values: Record<string, unknown>;
  created_at: string;
  confirmed_at?: string | null;
  confirmed_by_name?: string | null;
}

export type ContactActivityFilters = {
  search?: string;
  kind?: 'contact' | 'address' | 'delivery_consent';
  status?: 'unconfirmed' | 'confirmed';
};

type EmployeeContactActivityResponse = {
  data: EmployeeContactActivity[];
  meta: BoundedListMeta & { through_id?: number | null };
};

export const clientEmployeeChangeRequestsApi = {
  list: (params?: { status?: string; search?: string } & BoundedListParams) =>
    api.get<{ data: EmployeeChangeRequest[]; meta?: BoundedListMeta & { profile_requests_enabled?: boolean } }>('/client/employee_change_requests', params),
  get: (id: number) =>
    api.get<{ data: EmployeeChangeRequest }>(`/client/employee_change_requests/${id}`),
  decide: (id: number, decision: 'approve' | 'reject', reviewNotes?: string) =>
    api.patch<{ data: EmployeeChangeRequest }>(`/client/employee_change_requests/${id}/${decision}`, { review_notes: reviewNotes }),
  contactChanges: (page: number) =>
    api.get<EmployeeContactActivityResponse>('/client/employee_change_requests/contact_changes', { page, per_page: 25 }),
  ask: (body: PeopleRequestInput) =>
    api.post<{ data: EmployeeChangeRequest; message: string }>('/client/employee_change_requests', body),
};

export interface PeopleRequestInput {
  employee_id: number;
  kind: 'raise' | 'termination' | 'rehire';
  requested_effective_on: string;
  pay_rate?: string;
  reason_category?: string;
  note?: string;
  expected_lifecycle_mode?: string;
}

export const staffEmployeeContactChangesApi = {
  list: (companyId: number, filters: ContactActivityFilters, page: number) =>
    api.get<EmployeeContactActivityResponse>('/admin/employee_contact_changes_to_confirm', { ...filters, page, per_page: 25 }, { companyId }),
  confirm: (companyId: number, id: number) =>
    api.patch<{ confirmed_count: number }>(`/admin/employee_contact_changes_to_confirm/${id}/confirm`, {}, { companyId }),
  confirmAll: (companyId: number, filters: ContactActivityFilters, throughId: number) =>
    api.patch<{ confirmed_count: number }>('/admin/employee_contact_changes_to_confirm/confirm_all', {
      ...filters, through_id: throughId,
    }, { companyId }),
};

export const adminEmployeeChangeRequestsApi = {
  list: (params?: { status?: string }) =>
    api.get<{ data: EmployeeChangeRequest[] }>('/admin/employee_change_requests', params),
  /** effectiveOn: a Raise starts date to get the approval warnings for. */
  get: (id: number, effectiveOn?: string) =>
    api.get<{ data: EmployeeChangeRequest }>(`/admin/employee_change_requests/${id}`, effectiveOn ? { effective_on: effectiveOn } : undefined),
  /** seenWarnings: for a raise, leaving or return, the keys of the warnings on screen when staff approved. */
  approve: (id: number, reviewNotes?: string, effectiveOn?: string, seenWarnings?: string[], raise?: { revision: string; jobIds: number[] }) =>
    api.patch<{ data: EmployeeChangeRequest }>(`/admin/employee_change_requests/${id}/approve`, {
      review_notes: reviewNotes, effective_on: effectiveOn, seen_warnings: seenWarnings,
      raise_plan_revision: raise?.revision, raise_job_ids: raise?.jobIds,
    }),
  reject: (id: number, reviewNotes?: string) =>
    api.patch<{ data: EmployeeChangeRequest }>(`/admin/employee_change_requests/${id}/reject`, { review_notes: reviewNotes }),
};

export const form500Api = {
  defaults: (payPeriodId?: number) =>
    api.get<{ data: Form500Fields; saved_at?: string | null }>('/form_500s/defaults', { pay_period_id: payPeriodId }),
  save: (form: Form500Fields) =>
    api.post<{ data: Form500Fields; saved_at?: string | null }>('/form_500s/save', { form_500: form }),
  preview: (form: Form500Fields) =>
    api.postBlob('/form_500s/preview', { form_500: form }),
  download: (form: Form500Fields) =>
    api.postBlob('/form_500s/download', { form_500: form }),
};

// ============================================================
// General Transmittals API
// ============================================================
export type GeneralTransmittalStatus = 'draft' | 'generated';
export type GeneralTransmittalSourceKind = 'standalone' | 'pay_period';
export type GeneralTransmittalItemType = 'check' | 'payment' | 'document' | 'report' | 'tax_obligation' | 'manual' | 'other';

export interface GeneralTransmittalItem {
  id?: number;
  source_type?: string | null;
  source_id?: number | null;
  item_type: GeneralTransmittalItemType;
  title: string;
  payable_to?: string | null;
  check_number?: string | null;
  amount?: number | null;
  details: string[];
  position: number;
  included: boolean;
  source_key?: string | null;
  metadata?: Record<string, unknown>;
  created_at?: string;
  updated_at?: string;
}

export interface GeneralTransmittal {
  id: number;
  company_id: number;
  pay_period_id?: number | null;
  source_kind: GeneralTransmittalSourceKind;
  title: string;
  transmittal_date: string;
  preparer_name?: string | null;
  recipient_name?: string | null;
  notes: string[];
  status: GeneralTransmittalStatus;
  generated_at?: string | null;
  created_by_id?: number | null;
  created_by_name?: string | null;
  updated_by_id?: number | null;
  updated_by_name?: string | null;
  item_count: number;
  total_amount: number;
  artifact_count: number;
  pay_period?: {
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: string;
  } | null;
  items?: GeneralTransmittalItem[];
  artifacts?: GeneralTransmittalArtifact[];
  created_at: string;
  updated_at: string;
}

export interface GeneralTransmittalArtifact {
  id: number;
  version_number: number;
  filename: string;
  content_type: string;
  byte_size: number;
  sha256: string;
  template_version: string;
  created_by_id?: number | null;
  created_by_name?: string | null;
  created_at: string;
}

export interface GeneralTransmittalPayload {
  title: string;
  transmittal_date: string;
  preparer_name?: string | null;
  recipient_name?: string | null;
  notes?: string[];
  items?: Array<Partial<GeneralTransmittalItem> & {
    id?: number;
    _destroy?: boolean;
  }>;
}

export const generalTransmittalsApi = {
  list: () =>
    api.get<{ general_transmittals: GeneralTransmittal[] }>('/admin/general_transmittals'),
  get: (id: number) =>
    api.get<{ general_transmittal: GeneralTransmittal }>(`/admin/general_transmittals/${id}`),
  create: (data: GeneralTransmittalPayload) =>
    api.post<{ general_transmittal: GeneralTransmittal }>('/admin/general_transmittals', { general_transmittal: data }),
  update: (id: number, data: GeneralTransmittalPayload, markDraft = false) =>
    api.patch<{ general_transmittal: GeneralTransmittal }>(
      `/admin/general_transmittals/${id}`,
      { general_transmittal: data, ...(markDraft ? { mark_draft: 'true' } : {}) }
    ),
  delete: (id: number) =>
    api.delete<{ message: string }>(`/admin/general_transmittals/${id}`),
  previewPdf: (id: number) =>
    api.postBlob(`/admin/general_transmittals/${id}/preview_pdf`, {}),
  generatePdf: (id: number) =>
    api.postBlob(`/admin/general_transmittals/${id}/generate_pdf`, {}),
  fromPayPeriod: (payPeriodId: number) =>
    api.post<{ general_transmittal: GeneralTransmittal }>('/admin/general_transmittals/from_pay_period', { pay_period_id: payPeriodId }),
  refreshFromPayPeriod: (id: number) =>
    api.post<{ general_transmittal: GeneralTransmittal }>(`/admin/general_transmittals/${id}/refresh_from_pay_period`, {}),
  artifactPdf: (id: number, artifactId: number, download = false) =>
    api.getBlobWithParams(`/admin/general_transmittals/${id}/artifacts/${artifactId}`, download ? { download: 'true' } : undefined),
};

// ============================================================
// Invoice Maker API
// ============================================================
export type InvoiceStatus = 'draft' | 'open' | 'partially_paid' | 'paid' | 'overdue' | 'voided' | 'uncollectible' | 'generated' | 'sent' | 'archived';
export type InvoiceOrigin = 'native' | 'imported';
export type InvoiceDiscountType = 'none' | 'percent' | 'amount';
export type InvoiceTemplateType = 'standard' | 'hourly' | 'project' | 'tuition';

export interface InvoiceService { name: string; description_template: string; line_kind: 'service_fee' | 'reimbursement'; }

export type InvoiceTheme = 'classic' | 'modern' | 'professional' | 'banner';
export type InvoiceLogoSize = 'small' | 'medium' | 'large';

export interface InvoiceStyleSettings {
  invoice_theme: InvoiceTheme;
  accent_color: string | null;
  logo_size: InvoiceLogoSize;
  show_service_period: boolean;
  show_item_column: boolean;
  show_how_to_pay: boolean;
  footer_note: string | null;
  payment_instructions: string | null;
}

export interface InvoiceBillingProfile {
  invoice_theme?: InvoiceTheme;
  accent_color?: string | null;
  effective_accent_color?: string;
  logo_size?: InvoiceLogoSize;
  show_service_period?: boolean;
  show_item_column?: boolean;
  show_how_to_pay?: boolean;
  numbering_style?: 'yearly' | 'continuing';
  next_invoice_number?: number;
  invoice_number_width?: number | null;
  next_invoice_number_preview?: string;
  service_catalog?: InvoiceService[];
  id: number;
  organization_id: number;
  name: string;
  legal_name?: string | null;
  website?: string | null;
  phone?: string | null;
  email?: string | null;
  address?: string | null;
  payment_instructions?: string | null;
  default_payment_terms?: string | null;
  invoice_prefix?: string | null;
  remit_to?: string | null;
  footer_note?: string | null;
  has_logo?: boolean;
  logo_content_type?: string | null;
  logo_byte_size?: number | null;
  active: boolean;
  is_default: boolean;
  created_at?: string;
  updated_at?: string;
}

export interface InvoiceRecipient {
  id: number;
  organization_id: number;
  company_id?: number | null;
  name: string;
  email?: string | null;
  address?: string | null;
  default_rate?: number | null;
  invoice_prefix?: string | null;
  payment_terms?: string | null;
  template_type: InvoiceTemplateType;
  notes?: string | null;
  active: boolean;
  created_at?: string;
  updated_at?: string;
}

export interface InvoiceLineItem {
  item_name?: string;
  description_template?: string | null;
  reimbursement_review_required?: boolean;
  line_kind?: 'service_fee' | 'reimbursement';
  id?: number;
  description: string;
  quantity: number;
  rate: number;
  amount?: number;
  service_date?: string | null;
  position: number;
  created_at?: string;
  updated_at?: string;
}

export interface InvoicePdfTextIssue {
  field: string;
  characters: string[];
}

export interface Invoice {
  pdf_unprintable_text?: InvoicePdfTextIssue[];
  due_date_manual?: boolean;
  service_period_manual?: boolean;
  company_name?: string | null;
  service_fee_amount?: number;
  id: number;
  organization_id: number;
  company_id?: number | null;
  invoice_recipient_id: number;
  invoice_billing_profile_id: number;
  recipient_name?: string | null;
  billing_profile_name?: string | null;
  invoice_number: string;
  invoice_date: string;
  due_date?: string | null;
  currency: string;
  customer_reference?: string | null;
  origin: InvoiceOrigin;
  service_period_start?: string | null;
  service_period_end?: string | null;
  discount_type: InvoiceDiscountType;
  discount_value: number;
  subtotal_amount: number;
  discount_amount: number;
  total_amount: number;
  amount_paid: number;
  credit_total: number;
  balance_due: number;
  status: InvoiceStatus;
  base_status: 'draft' | 'open' | 'voided' | 'uncollectible';
  archived: boolean;
  notes?: string | null;
  payment_terms?: string | null;
  email_subject?: string | null;
  email_body?: string | null;
  generated_at?: string | null;
  sent_at?: string | null;
  paid_at?: string | null;
  voided_at?: string | null;
  archived_at?: string | null;
  created_by_id?: number | null;
  created_by_name?: string | null;
  updated_by_id?: number | null;
  updated_by_name?: string | null;
  line_item_count: number;
  has_snapshot?: boolean;
  has_artifact?: boolean;
  legacy_artifact_missing?: boolean;
  artifacts?: InvoiceArtifact[];
  payments?: InvoicePayment[];
  credit_notes?: InvoiceCreditNote[];
  deliveries?: InvoiceDelivery[];
  events?: InvoiceEvent[];
  /** The email that would be sent now, and its defaults. Delivery content, not invoice evidence. */
  email?: InvoiceEmailContent;
  /** Customer terms that set recurring drafts' due dates (continuing senders), or null. */
  recurring_terms?: InvoiceRecurringTerms | null;
  invoice_billing_profile?: InvoiceBillingProfile | null;
  invoice_recipient?: InvoiceRecipient | null;
  line_items?: InvoiceLineItem[];
  created_at: string;
  updated_at: string;
  lock_version?: number;
}

export interface InvoiceRecipientPayload {
  company_id?: number | null;
  name: string;
  email?: string | null;
  address?: string | null;
  default_rate?: number | null;
  invoice_prefix?: string | null;
  payment_terms?: string | null;
  template_type?: InvoiceTemplateType;
  notes?: string | null;
  active?: boolean;
}

export interface InvoicePayload {
  company_id?: number | null;
  due_date_manual?: boolean;
  service_period_manual?: boolean;
  invoice_recipient_id: number;
  invoice_billing_profile_id?: number;
  invoice_number?: string | null;
  invoice_date: string;
  due_date?: string | null;
  currency?: string;
  customer_reference?: string | null;
  service_period_start?: string | null;
  service_period_end?: string | null;
  discount_type?: InvoiceDiscountType;
  discount_value?: number;
  notes?: string | null;
  payment_terms?: string | null;
  email_subject?: string | null;
  email_body?: string | null;
  line_items?: Array<Partial<InvoiceLineItem> & {
    id?: number;
    _destroy?: boolean;
  }>;
}

export interface InvoiceArtifact {
  id: number;
  kind: string;
  filename: string;
  content_type: string;
  byte_size: number;
  sha256: string;
  renderer_version?: string | null;
  template_version?: string | null;
  created_by_name?: string | null;
  created_at: string;
}

export interface InvoicePayment {
  id: number;
  amount: number;
  received_on: string;
  payment_method: string;
  reference_number?: string | null;
  notes?: string | null;
  currency: string;
  recorded_by_name?: string | null;
  reversed: boolean;
  reversed_at?: string | null;
  reversed_by_name?: string | null;
  reversal_reason?: string | null;
  system_generated: boolean;
  created_at: string;
}

export interface InvoiceCreditNote {
  id: number;
  credit_number: string;
  issue_date: string;
  reason: string;
  total_amount: number;
  currency: string;
  status: 'issued' | 'voided';
  issued_by_name?: string | null;
  voided_at?: string | null;
  voided_by_name?: string | null;
  void_reason?: string | null;
  created_at: string;
}

export interface InvoiceEmailContent {
  subject: string;
  body: string;
  default_subject: string;
  default_body: string;
  subject_customized: boolean;
  body_customized: boolean;
}

export interface InvoiceRecurringTerms {
  payment_terms: string;
  due_after_days: number;
}

export interface InvoiceDelivery {
  id: number;
  channel: string;
  recipient?: string | null;
  delivered_at: string;
  provider_reference?: string | null;
  /** What a provider send said; blank for deliveries recorded by hand. */
  email_subject?: string | null;
  email_body?: string | null;
  notes?: string | null;
  artifact_id?: number | null;
  recorded_by_name?: string | null;
  correctable?: boolean;
  created_at: string;
}

export interface InvoiceEvent {
  id: number;
  event_type: string;
  occurred_at: string;
  actor_name?: string | null;
  metadata: Record<string, unknown>;
  created_at: string;
}

export interface InvoiceRecurrence {
  id: number;
  organization_id: number;
  source_invoice_id: number;
  start_on: string;
  next_on: string;
  ends_on?: string | null;
  interval_unit: 'week' | 'month';
  interval_count: number;
  occurrence_index: number;
  due_after_days: number;
  /** Set when the customer's terms decide due dates instead of due_after_days. */
  due_terms?: InvoiceRecurringTerms | null;
  active: boolean;
  created_at: string;
}

export interface InvoiceSendSchedule {
  id: number;
  organization_id: number;
  invoice_id: number;
  recipients: string[];
  send_at: string;
  status: 'pending' | 'queued' | 'sending' | 'sent' | 'failed' | 'cancelled';
  attempts: number;
  provider_reference?: string | null;
  last_error?: string | null;
  claimed_at?: string | null;
  /** When the provider first got this send; a failed one can be tried again for a day after. */
  first_claimed_at?: string | null;
  /** Failed after the email service had it, or stopped mid-send: it may have gone out. */
  delivery_unknown?: boolean;
  sent_at?: string | null;
  /** Text reviewed before sending; null sends the invoice's email as it stands when claimed. */
  subject?: string | null;
  body?: string | null;
  created_at: string;
}

export interface InvoiceReceivablesSummary {
  as_of: string;
  totals: {
    billed_service_fees?: number;
    outstanding: number;
    overdue: number;
    paid: number;
    credits: number;
    draft_count: number;
    open_count: number;
    overdue_count: number;
  };
  aging: {
    current: number;
    days_1_30: number;
    days_31_60: number;
    days_61_90: number;
    days_91_plus: number;
  };
  by_recipient: Array<{
    recipient_id: number;
    recipient_name: string;
    invoice_count: number;
    outstanding: number;
    oldest_due_date?: string | null;
  }>;
}

export interface InvoiceBillingProfilePayload extends Partial<Omit<InvoiceStyleSettings, 'footer_note' | 'payment_instructions'>> {
  numbering_style?: 'yearly' | 'continuing';
  next_invoice_number?: number;
  invoice_number_width?: number | null;
  service_catalog?: InvoiceService[];
  name: string;
  legal_name?: string | null;
  website?: string | null;
  phone?: string | null;
  email?: string | null;
  address?: string | null;
  payment_instructions?: string | null;
  default_payment_terms?: string | null;
  invoice_prefix?: string | null;
  remit_to?: string | null;
  footer_note?: string | null;
  active?: boolean;
  is_default?: boolean;
}

export interface InvoiceAiPreview {
  status: 'preview' | 'clarification_needed';
  message?: string | null;
  invoice_billing_profile_id?: number | null;
  invoice_billing_profile_name?: string | null;
  invoice_recipient_id?: number | null;
  invoice_recipient_name?: string | null;
  new_recipient?: {
    name: string;
    email?: string | null;
    address?: string | null;
    default_rate?: number | null;
    invoice_prefix?: string | null;
    payment_terms?: string | null;
    template_type?: InvoiceTemplateType | null;
    notes?: string | null;
  } | null;
  invoice_date?: string | null;
  service_period_start?: string | null;
  service_period_end?: string | null;
  payment_terms?: string | null;
  notes?: string | null;
  email_subject?: string | null;
  email_body?: string | null;
  line_items?: Array<{
    item_name?: string;
    line_kind?: 'service_fee' | 'reimbursement';
    description: string;
    quantity: number;
    rate?: number | null;
    service_date?: string | null;
  }>;
}

export interface InvoiceChatMessage {
  id: number;
  role: 'user' | 'assistant';
  content: string;
  image_urls: string[];
  preview: InvoiceAiPreview | Record<string, never>;
  preview_version?: number | null;
  has_preview: boolean;
  created_at: string;
}

export interface InvoiceChatSession {
  id: number;
  organization_id: number;
  company_id?: number | null;
  invoice_recipient_id?: number | null;
  invoice_id?: number | null;
  title: string;
  status: 'active' | 'invoice_created' | 'archived';
  current_preview: InvoiceAiPreview | Record<string, never>;
  current_preview_version: number;
  archived: boolean;
  recipient_name?: string | null;
  invoice_number?: string | null;
  message_count: number;
  messages?: InvoiceChatMessage[];
  created_at: string;
  updated_at: string;
}

export interface FinanceBook {
  id: number;
  organization_id: number;
  company_id: number | null;
  name: string;
  legal_name: string;
  kind: 'organization' | 'client' | 'personal';
  is_default: boolean;
  active?: boolean;
}

export const financeBooksApi = {
  list: () => api.get<{ finance_books: FinanceBook[]; effective_finance_book_id: number | null }>('/admin/finance_books'),
  create: (data: { name: string; legal_name: string; kind: FinanceBook['kind']; company_id?: number }) =>
    api.post<{ finance_book: FinanceBook }>('/admin/finance_books', { finance_book: data }),
  update: (id: number, data: { name: string; legal_name: string }) =>
    api.patch<{ finance_book: FinanceBook }>(`/admin/finance_books/${id}`, { finance_book: data }),
};

/** A payroll client the signed-in person can open, with what is on file for billing (nothing saved). */
export interface InvoicePayrollClient {
  company_id: number;
  name: string;
  email: string | null;
  address: string | null;
  /** The customer already made from this client, reused as saved instead of a second one. */
  customer: InvoiceRecipient | null;
  /** That customer was archived; choosing the client brings it back unchanged. */
  customer_removed?: boolean;
  /** Why this one, when the client has several: the one last billed, else the newest. */
  customer_choice?: 'last_billed' | 'newest' | null;
  customer_count?: number;
}

/** The answer when a payroll client's customer is added or brought back. */
export interface InvoicePayrollClientCustomerResult {
  invoice_recipient: InvoiceRecipient;
  /** An existing customer, returned exactly as saved. */
  reused: boolean;
  /** It had been archived and is back, unchanged. */
  restored?: boolean;
  customer_choice?: 'last_billed' | 'newest' | null;
  customer_count?: number;
}

/** What the firm already saved about itself, to fill in its first sender. */
export interface InvoiceFirmDetails {
  name: string;
  email: string | null;
  phone: string | null;
  address: string | null;
}

/**
 * What has happened to a saved invoice's email, decided on the server from all
 * of its sends (InvoiceEmailState). The page draws only this, never a copy.
 */
export interface InvoiceEmailState {
  /** The plain sentence: what happened to its email and what to do now. */
  sentence: string;
  tone: 'success' | 'info' | 'warning' | 'error';
  /** send: a new email, confirmed first. send_again: the stopped one again. none: nothing to do. */
  next_action: 'send' | 'send_again' | 'none';
  /** Send again repeats the stopped send itself, so it can go without asking again. */
  repeat: boolean;
  /** Said in the confirmation of a new email while an earlier one may have gone. */
  confirm_note: string | null;
  /** Where the next email goes unless the person corrects it. */
  send_to: string[];
  /** The newest send, as the person sees it now. */
  seen_send_id: number | null;
  deleted: boolean;
  /** An email is waiting or being sent: the page checks again until it settles. */
  sending: boolean;
}

/** The answer to Save and send: the saved invoice, its newest email and its email state. */
export interface InvoiceSaveAndSendResult {
  /** False when nothing was saved, or the invoice was deleted. */
  saved: boolean;
  invoice: Invoice;
  send_schedule: InvoiceSendSchedule | null;
  email_state: InvoiceEmailState;
  /**
   * Which step stopped, when one did: confirm (something changed after it was
   * confirmed), issue (no PDF), email, or deleted (deleted in Invoices).
   */
  step?: 'confirm' | 'issue' | 'email' | 'deleted';
  error?: string;
  /** The email already went (or is going) somewhere other than the address asked for. */
  notice?: string;
}

export interface InvoiceSaveAndSendRequest {
  request_key: string;
  invoice: InvoicePayload;
  draft_only?: boolean;
  /** What the person confirmed: the email it goes to, the customer, the total and the amount due. */
  recipients?: string[];
  confirmed_recipient_id?: number;
  confirmed_total?: string;
  confirmed_amount_due?: string;
  /** The newest send the person saw when confirming; a newer failed or cancelled one isn't repeated. */
  seen_send_id?: number | null;
  /** The confirmation said an earlier email may have gone, and the person sent anyway. */
  unknown_acknowledged?: boolean;
}

export const invoiceRecipientsApi = {
  /** Payroll clients this person can open, checked on the server. */
  payrollClients: (): Promise<{ payroll_clients: InvoicePayrollClient[] }> =>
    api.get<{ payroll_clients: InvoicePayrollClient[] }>('/admin/invoice_recipients/payroll_clients'),
  /** The customer for a payroll client: made once, then returned exactly as saved. */
  forPayrollClient: (companyId: number, data: { name?: string; email?: string | null; address?: string | null }): Promise<InvoicePayrollClientCustomerResult> =>
    api.post<InvoicePayrollClientCustomerResult>('/admin/invoice_recipients/for_payroll_client', { company_id: companyId, invoice_recipient: data }),
  list: (params?: { active?: boolean }, options: { financeBookId?: number; signal?: AbortSignal } = {}) =>
    api.get<{ invoice_recipients: InvoiceRecipient[] }>('/admin/invoice_recipients', params, options),
  get: (id: number) =>
    api.get<{ invoice_recipient: InvoiceRecipient }>(`/admin/invoice_recipients/${id}`),
  create: (data: InvoiceRecipientPayload) =>
    api.post<{ invoice_recipient: InvoiceRecipient }>('/admin/invoice_recipients', { invoice_recipient: data }),
  update: (id: number, data: InvoiceRecipientPayload) =>
    api.patch<{ invoice_recipient: InvoiceRecipient }>(`/admin/invoice_recipients/${id}`, { invoice_recipient: data }),
  delete: (id: number) =>
    api.delete<{ message: string; invoice_recipient?: InvoiceRecipient }>(`/admin/invoice_recipients/${id}`),
};

export const invoiceBillingProfilesApi = {
  firmDetails: (): Promise<{ firm_details: InvoiceFirmDetails }> =>
    api.get<{ firm_details: InvoiceFirmDetails }>('/admin/invoice_billing_profiles/firm_details'),
  list: (params?: { active?: boolean }) =>
    api.get<{ invoice_billing_profiles: InvoiceBillingProfile[] }>('/admin/invoice_billing_profiles', params),
  get: (id: number) =>
    api.get<{ invoice_billing_profile: InvoiceBillingProfile }>(`/admin/invoice_billing_profiles/${id}`),
  create: (data: InvoiceBillingProfilePayload) =>
    api.post<{ invoice_billing_profile: InvoiceBillingProfile }>('/admin/invoice_billing_profiles', { invoice_billing_profile: data }),
  update: (id: number, data: InvoiceBillingProfilePayload) =>
    api.patch<{ invoice_billing_profile: InvoiceBillingProfile }>(`/admin/invoice_billing_profiles/${id}`, { invoice_billing_profile: data }),
  uploadLogo: (id: number, file: File) => {
    const form = new FormData();
    form.append('file', file);
    return api.postForm<{ invoice_billing_profile: InvoiceBillingProfile }>(`/admin/invoice_billing_profiles/${id}/logo`, form);
  },
  removeLogo: (id: number) =>
    api.delete<{ invoice_billing_profile: InvoiceBillingProfile }>(`/admin/invoice_billing_profiles/${id}/logo`),
  updateStyle: (id: number, style: InvoiceStyleSettings) =>
    api.patch<{ invoice_billing_profile: InvoiceBillingProfile }>(`/admin/invoice_billing_profiles/${id}`, { invoice_billing_profile: style }),
  // Renders a made-up invoice in the given (possibly unsaved) style. Nothing is stored.
  samplePdf: (id: number, style: InvoiceStyleSettings, options: { logo?: File | null; removeLogo?: boolean; download?: boolean } = {}) => {
    const form = new FormData();
    Object.entries(style).forEach(([key, value]) => form.append(`invoice_billing_profile[${key}]`, value === null ? '' : String(value)));
    if (options.logo) form.append('logo', options.logo);
    if (options.removeLogo) form.append('remove_logo', 'true');
    if (options.download) form.append('disposition', 'attachment');
    return api.postFormBlob(`/admin/invoice_billing_profiles/${id}/sample_pdf`, form);
  },
  delete: (id: number) =>
    api.delete<{ message: string; invoice_billing_profile?: InvoiceBillingProfile }>(`/admin/invoice_billing_profiles/${id}`),
};

export const invoicesApi = {
  list: (params?: { status?: InvoiceStatus; billing_profile_id?: number; recipient_id?: number; origin?: InvoiceOrigin; archived?: boolean }) =>
    api.get<{ invoices: Invoice[] }>('/admin/invoices', params),
  get: (id: number) =>
    api.get<{ invoice: Invoice }>(`/admin/invoices/${id}`),
  create: (data: InvoicePayload) =>
    api.post<{ invoice: Invoice }>('/admin/invoices', { invoice: data }),
  update: (id: number, data: InvoicePayload, markDraft = false) =>
    api.patch<{ invoice: Invoice }>(
      `/admin/invoices/${id}`,
      { invoice: data, ...(markDraft ? { mark_draft: 'true' } : {}) }
    ),
  delete: (id: number) =>
    api.delete<{ message: string }>(`/admin/invoices/${id}`),
  updateStatus: (id: number, status: InvoiceStatus | 'restored', reason?: string) =>
    api.patch<{ invoice: Invoice }>(`/admin/invoices/${id}/update_status`, { status, reason }),
  previewPdf: (id: number) =>
    api.postBlob(`/admin/invoices/${id}/preview_pdf`, {}),
  generatePdf: (id: number) =>
    api.postBlob(`/admin/invoices/${id}/generate_pdf`, {}),
  issue: (id: number) =>
    api.post<{ invoice: Invoice; artifact_id: number }>(`/admin/invoices/${id}/issue`, {}),
  /** Save, issue and email in one step. The same requestKey never makes or sends a second invoice. */
  saveAndSend: (data: InvoiceSaveAndSendRequest): Promise<InvoiceSaveAndSendResult> =>
    api.post<InvoiceSaveAndSendResult>('/admin/invoices/save_and_send', data),
  /** The invoice saved from this page's key, as it is now (404 when nothing was saved yet). */
  saveAndSendState: (requestKey: string): Promise<InvoiceSaveAndSendResult> =>
    api.get<InvoiceSaveAndSendResult>('/admin/invoices/save_and_send_state', { request_key: requestKey }),
  import: (data: {
    file: File;
    invoice_recipient_id: number;
    invoice_billing_profile_id: number;
    invoice_number?: string;
    invoice_date: string;
    due_date?: string;
    total_amount: number;
    subtotal_amount?: number;
    discount_type?: InvoiceDiscountType;
    discount_value?: number;
    customer_reference?: string;
    notes?: string;
    issued_at?: string;
    delivery_channel?: string;
    delivered_at?: string;
  }) => {
    const form = new FormData();
    Object.entries(data).forEach(([key, value]) => {
      if (value !== undefined && value !== null && value !== '') form.append(key, value instanceof File ? value : String(value));
    });
    return api.postForm<{ invoice: Invoice }>('/admin/invoices/import', form);
  },
  downloadArtifact: (id: number, disposition: 'inline' | 'attachment' = 'attachment') =>
    api.getBlobWithParams(`/admin/invoices/${id}/download_artifact`, { disposition }),
  recordDelivery: (id: number, data: { channel: string; recipient?: string; delivered_at?: string; provider_reference?: string; notes?: string }) =>
    api.post<{ invoice: Invoice }>(`/admin/invoices/${id}/record_delivery`, data),
  correctDelivery: (invoiceId: number, deliveryId: number, data: { delivered_at: string; reason: string }) =>
    api.patch<{ invoice: Invoice }>(`/admin/invoices/${invoiceId}/deliveries/${deliveryId}`, data),
  /** Saves the invoice's email (also after issue; the issued PDF is unchanged). Blank returns to the default. */
  updateEmail: (id: number, data: { email_subject?: string | null; email_body?: string | null }) =>
    api.patch<{ invoice: Invoice }>(`/admin/invoices/${id}/email`, data),
  recordPayment: (id: number, data: { amount: number; received_on: string; payment_method: string; reference_number?: string; notes?: string; request_key?: string }) =>
    api.post<{ payment_id: number; repeated?: boolean; invoice: Invoice }>(`/admin/invoices/${id}/payments`, data),
  reversePayment: (invoiceId: number, paymentId: number, reason: string) =>
    api.post<{ invoice: Invoice }>(`/admin/invoices/${invoiceId}/payments/${paymentId}/reverse`, { reason }),
  issueCredit: (id: number, data: { amount: number; issue_date: string; reason: string }) =>
    api.post<{ credit_note_id: number; invoice: Invoice }>(`/admin/invoices/${id}/credit_notes`, data),
  voidCredit: (invoiceId: number, creditId: number, reason: string) =>
    api.post<{ invoice: Invoice }>(`/admin/invoices/${invoiceId}/credit_notes/${creditId}/void`, { reason }),
};

export const invoiceRecurrencesApi = {
  list: () => api.get<{ invoice_recurrences: InvoiceRecurrence[] }>('/admin/invoice_recurrences'),
  create: (data: { source_invoice_id: number; start_on: string; ends_on?: string | null; interval_unit: 'week' | 'month'; interval_count: number; due_after_days?: number }) =>
    api.post<{ invoice_recurrence: InvoiceRecurrence }>('/admin/invoice_recurrences', data),
  update: (id: number, active: boolean) =>
    api.patch<{ invoice_recurrence: InvoiceRecurrence }>(`/admin/invoice_recurrences/${id}`, { active }),
};

export const invoiceSendSchedulesApi = {
  list: (params?: { invoice_id?: number }): Promise<{ invoice_send_schedules: InvoiceSendSchedule[] }> => api.get<{ invoice_send_schedules: InvoiceSendSchedule[] }>('/admin/invoice_send_schedules', params),
  create: (data: { invoice_id: number; recipients: string[]; send_at?: string; send_now?: boolean; subject?: string; body?: string }) =>
    api.post<{ invoice_send_schedule: InvoiceSendSchedule }>('/admin/invoice_send_schedules', data),
  update: (id: number, data: { recipients?: string[]; send_at?: string; cancel?: boolean; retry?: boolean; subject?: string; body?: string }) =>
    api.patch<{ invoice_send_schedule: InvoiceSendSchedule }>(`/admin/invoice_send_schedules/${id}`, data),
};

export const invoiceReceivablesApi = {
  summary: (params?: { billing_profile_id?: number; as_of?: string }) =>
    api.get<InvoiceReceivablesSummary>('/admin/invoice_receivables', params),
  statement: (recipientId: number, billingProfileId?: number) =>
    api.get<{ recipient: Pick<InvoiceRecipient, 'id' | 'name' | 'email' | 'address'>; invoices: Invoice[]; outstanding: number }>(
      '/admin/invoice_receivables/statement',
      { recipient_id: recipientId, billing_profile_id: billingProfileId }
    ),
};

export const invoiceChatSessionsApi = {
  list: (params?: { include_archived?: boolean }) =>
    api.get<{ invoice_chat_sessions: InvoiceChatSession[] }>('/admin/invoice_chat_sessions', params),
  get: (id: number) =>
    api.get<{ invoice_chat_session: InvoiceChatSession }>(`/admin/invoice_chat_sessions/${id}`),
  create: (data?: { title?: string; invoice_recipient_id?: number | null }) =>
    api.post<{ invoice_chat_session: InvoiceChatSession }>('/admin/invoice_chat_sessions', { invoice_chat_session: data || {} }),
  update: (id: number, data: { title?: string; invoice_recipient_id?: number | null }) =>
    api.patch<{ invoice_chat_session: InvoiceChatSession }>(`/admin/invoice_chat_sessions/${id}`, { invoice_chat_session: data }),
  delete: (id: number) =>
    api.delete<{ invoice_chat_session: InvoiceChatSession }>(`/admin/invoice_chat_sessions/${id}`),
  restore: (id: number) =>
    api.post<{ invoice_chat_session: InvoiceChatSession }>(`/admin/invoice_chat_sessions/${id}/restore`, {}),
  restorePreview: (id: number, messageId: number) =>
    api.post<{ invoice_chat_session: InvoiceChatSession }>(`/admin/invoice_chat_sessions/${id}/restore_preview`, { message_id: messageId }),
  message: (id: number, content: string, images?: File[]) => {
    if (images?.length) {
      const formData = new FormData();
      formData.append('content', content);
      images.forEach((image) => formData.append('images[]', image));
      return api.postForm<{
        invoice_chat_session: InvoiceChatSession;
        user_message: InvoiceChatMessage;
        assistant_message: InvoiceChatMessage;
      }>(`/admin/invoice_chat_sessions/${id}/message`, formData);
    }

    return api.post<{
      invoice_chat_session: InvoiceChatSession;
      user_message: InvoiceChatMessage;
      assistant_message: InvoiceChatMessage;
    }>(`/admin/invoice_chat_sessions/${id}/message`, { content });
  },
  confirm: (id: number) =>
    api.post<{ invoice: Invoice; invoice_chat_session: InvoiceChatSession }>(`/admin/invoice_chat_sessions/${id}/confirm`, {}),
};

// ============================================================
// Non-Employee Checks API
// ============================================================
/**
 * Answers a payment save carries to the server's questions: the suggested
 * check number the person kept, a reason to create a possible duplicate
 * anyway, and a confirmed move of the next check number.
 */
export interface PaymentSaveOptions {
  suggested_check_number?: string;
  duplicate_override_reason?: string;
  /** The question the reason answers: its matches and the payment details they were found for. */
  duplicate_override_token?: string;
  confirm_next_check_number_advance?: true;
  expected_next_check_number?: number;
  confirmed_next_check_number?: number;
}

/** Member routes: the number and saved version the page showed for this check. */
const reviewedCheckParams = (check: ReviewedCheck) => ({
  expected_check_number: check.check_number ?? '',
  expected_version: check.version,
});

/** Batch routes: the number and saved version the page showed for every check in the batch. */
const reviewedCheckEntries = (checks: ReviewedCheck[]) =>
  checks.map((check) => ({ id: check.id, check_number: check.check_number ?? '', version: check.version }));

/**
 * Every call that prints, renders a PDF, marks printed or edits a check sends
 * what the page showed for it (ReviewedCheck); the server refuses the whole
 * request with 409 check_changed if any of those checks moved since.
 */
export const nonEmployeeChecksApi = {
  list: (params?: {
    pay_period_id?: number;
    check_type?: string;
    active?: string;
    standalone?: string;
    payment_period_type?: string;
    tax_year?: number;
    tax_quarter?: number;
    tax_month?: number;
    from?: string;
    to?: string;
    q?: string;
    status?: string;
    issued_outside_app?: string;
    page?: number;
    per_page?: number;
  }) =>
    api.get<{
      non_employee_checks: NonEmployeeCheck[];
      // Only with page: the count and total of every payment the filters match.
      summary?: import('@/types').PaymentListSummary;
      pagination?: import('@/types').ListPagination;
    }>('/admin/non_employee_checks', params),
  /** Every payment the same filters match, as CSV (never just one page). */
  exportCsv: (params: { check_type?: string; active?: string; q?: string; status?: string; issued_outside_app?: string; from?: string; to?: string }) =>
    api.getBlobWithParams('/admin/non_employee_checks/export', params),
  get: (id: number) =>
    api.get<{ non_employee_check: NonEmployeeCheck }>(`/admin/non_employee_checks/${id}`),
  create: (data: {
    pay_period_id?: number | null; payable_to: string; amount: number; check_type: string;
    memo?: string; description?: string; reference_number?: string; check_number?: string;
    payment_period_type?: string; tax_year?: number | null; tax_quarter?: number | null;
    tax_month?: number | null; due_date?: string | null; payment_date?: string | null;
    confirmation_number?: string | null;
    payment_method?: import('@/types').OutgoingPaymentMethod;
    liability_entry_ids?: number[];
    line_items_attributes?: Array<{
      description: string; reference_number?: string | null; service_period?: string | null;
      amount: number; position: number;
    }>;
  }, options?: PaymentSaveOptions) =>
    api.post<{ non_employee_check: NonEmployeeCheck }>('/admin/non_employee_checks', { non_employee_check: data, ...options }),
  /** The number a new paper payment is offered before saving; nothing is reserved. */
  nextCheckNumber: () =>
    api.get<{ suggested_check_number: string | null; next_check_number: number }>('/admin/non_employee_checks/next_check_number'),
  /** Edits the check as the form showed it (its saved number and version); a check saved since is refused (409 check_changed). */
  update: (reviewed: ReviewedCheck, data: Partial<{
    pay_period_id: number | null; payable_to: string; amount: number; check_type: string;
    memo: string; description: string; reference_number: string;
    payment_period_type: string; tax_year: number | null; tax_quarter: number | null;
    tax_month: number | null; due_date: string | null; payment_date: string | null;
    confirmation_number: string | null; payment_method: import('@/types').OutgoingPaymentMethod;
    line_items_attributes: Array<{
      id?: number; description?: string; reference_number?: string | null;
      service_period?: string | null; amount?: number; position?: number; _destroy?: boolean;
    }>;
    // `check_number` is nullable so the modal can clear an existing one.
    // Sending `null` (or omitting the key) keeps the partial unique index
    // on (company_id, check_number) WHERE check_number IS NOT NULL from
    // tripping when multiple checks in the same company have no number.
    check_number: string | null;
  }>, reason?: string, options?: PaymentSaveOptions) =>
    api.patch<{ non_employee_check: NonEmployeeCheck }>(
      `/admin/non_employee_checks/${reviewed.id}`,
      { non_employee_check: data, ...reviewedCheckParams(reviewed), ...(reason ? { reason } : {}), ...options }
    ),
  history: (id: number) =>
    api.get<{ history: import('@/types').NonEmployeeCheckEdit[] }>(`/admin/non_employee_checks/${id}/history`),
  delete: (id: number) =>
    api.delete<{ message: string }>(`/admin/non_employee_checks/${id}`),
  /** Marks printed only the check as reviewed: its number and saved version must still match (409 otherwise). */
  markPrinted: (reviewed: ReviewedCheck) =>
    api.post<{ non_employee_check: NonEmployeeCheck }>(`/admin/non_employee_checks/${reviewed.id}/mark_printed`, reviewedCheckParams(reviewed)),
  /** Records the payment of the check as the Confirm Paid dialog showed it: a check renumbered or saved since is refused (409 check_changed). */
  markPaid: (reviewed: ReviewedCheck, data: { payment_date: string; confirmation_number?: string }) =>
    api.post<{ non_employee_check: NonEmployeeCheck }>(`/admin/non_employee_checks/${reviewed.id}/mark_paid`, { ...data, ...reviewedCheckParams(reviewed) }),
  payrollMatches: (id: number): Promise<{ payroll_matches: Array<{ payroll_item_id: number; employee_name: string; pay_period_id: number; pay_date: string; check_number: string; net_pay: number }> }> => api.get<{ payroll_matches: Array<{ payroll_item_id: number; employee_name: string; pay_period_id: number; pay_date: string; check_number: string; net_pay: number }> }>(`/admin/non_employee_checks/${id}/payroll_matches`),
  supersedeWithPayrollItem: (id: number, payrollItemId: number, reason: string, recipientVerified: boolean): Promise<{ non_employee_check: NonEmployeeCheck }> =>
    api.post<{ non_employee_check: NonEmployeeCheck }>(`/admin/non_employee_checks/${id}/supersede_with_payroll_item`, { payroll_item_id: payrollItemId, reason, recipient_verified: recipientVerified }),
  voidCheck: (id: number, options: {
    expected_check_number: string | null;
    released_reason?: import('@/types').PaymentReleaseReason;
    confirmed_destroyed_or_unsent?: boolean;
  } & ({ reason: string } | { purpose: 'lost_check'; bank_stop_payment: BankStopPaymentAnswer })) =>
    api.post<{ non_employee_check: NonEmployeeCheck; replacement_check?: NonEmployeeCheck }>(`/admin/non_employee_checks/${id}/void_check`, options),
  /** The PDF of the check as reviewed: a check renumbered or saved since is refused (409 check_changed). */
  checkPdf: (reviewed: ReviewedCheck, options?: { startingSlot?: number }) =>
    api.getBlob(`/admin/non_employee_checks/${reviewed.id}/check_pdf`, {
      ...reviewedCheckParams(reviewed),
      starting_slot: options?.startingSlot,
    }),
  /** One PDF of exactly these checks as reviewed (a pay run's, when payPeriodId is given). */
  batchPdf: (checks: ReviewedCheck[], options: { payPeriodId?: number; startingSlot?: number } = {}) =>
    api.postBlob('/admin/non_employee_checks/batch_pdf', {
      ...(options.payPeriodId ? { pay_period_id: options.payPeriodId } : { ids: checks.map((check) => check.id) }),
      reviewed: reviewedCheckEntries(checks),
      starting_slot: options.startingSlot,
    }),
  /** Marks exactly these checks printed as reviewed; one changed check refuses the whole batch (409 check_changed). */
  markAllPrinted: (checks: ReviewedCheck[], options: { payPeriodId?: number } = {}) =>
    api.post<{ marked_printed: number }>('/admin/non_employee_checks/mark_all_printed', {
      ...(options.payPeriodId ? { pay_period_id: options.payPeriodId } : { ids: checks.map((check) => check.id) }),
      reviewed: reviewedCheckEntries(checks),
    }),
  /** The voucher of the payment as reviewed: one renumbered or saved since is refused (409 check_changed). */
  voucherPdf: (reviewed: ReviewedCheck) =>
    api.getBlob(`/admin/non_employee_checks/${reviewed.id}/voucher_pdf`, reviewedCheckParams(reviewed)),
};

export const payrollLiabilityCenterApi = {
  get: () => api.get<{ payroll_liability_center: import('@/types').PayrollLiabilityCenter }>(
    '/admin/payroll_liability_center'
  ),
  updateDueDate: (data: {
    pay_period_id: number; authority: string; due_date: string; reason?: string; estimate_shown_on?: string;
    tax_date_activation_id?: number;
  }, companyId?: number) =>
    api.post<{ payroll_liability_center: import('@/types').PayrollLiabilityCenter }>(
      '/admin/payroll_liability_center/due_date',
      { payroll_liability_obligation: data },
      { companyId }
    ),
};

// ============================================================
// Payroll Reminder Config API
// ============================================================
export interface PayrollReminderConfig {
  id: number | null;
  enabled: boolean;
  recipients: string[];
  days_before_due: number;
  send_overdue_alerts: boolean;
  /** payroll.firm_ops: Files due / Approve by replace Create Payroll / Upcoming. */
  firm_ops_enabled?: boolean;
  /** Why a saved address gets less than the full reminder, or nothing (gets_nothing). */
  recipient_notes?: { email: string; note: string; gets_nothing: boolean }[];
  /** Set when nobody on the saved list gets reminders: shown at the top of the page. */
  reach_warning?: string | null;
  created_at: string | null;
  updated_at: string | null;
}

export interface PayrollReminderLog {
  id: number;
  reminder_type: string;
  sent_at: string;
  recipients_snapshot: string[];
  /** A "next pay period not ready" email is attempted once per recipient and never resent. */
  not_delivered_recipients?: string[];
  /** The send's answer was lost, so the email may or may not have arrived. */
  delivery_unknown_recipients?: string[];
  /** Not sent: the period became ready, or the address was removed, before its turn. */
  skipped_recipients?: { not_needed?: string[]; removed?: string[]; no_access?: string[] };
  expected_pay_date: string | null;
  /** Payday a files_due / approval_due reminder was sent for; kept if the pay period's payday changes later. */
  scheduled_pay_date?: string | null;
  cycle_start_date?: string | null;
  cycle_end_date?: string | null;
  pay_period?: {
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: string;
  };
}

export const payrollReminderApi = {
  getConfig: () =>
    api.get<{ payroll_reminder_config: PayrollReminderConfig }>('/admin/payroll_reminder_config'),
  updateConfig: (config: Partial<PayrollReminderConfig>) =>
    api.put<{ payroll_reminder_config: PayrollReminderConfig }>('/admin/payroll_reminder_config', { payroll_reminder_config: config }),
  sendTest: () =>
    api.post<{ message: string }>('/admin/payroll_reminder_config/test'),
  getLogs: () =>
    api.get<{ logs: PayrollReminderLog[] }>('/admin/payroll_reminder_config/logs'),
};

// Legacy dashboard (for migration)
export const dashboardApi = {
  stats: (companyId: number) => api.get<DashboardStats>(`/companies/${companyId}/dashboard`),
};

export const HISTORICAL_IMPORT_ACKNOWLEDGEMENT =
  'I understand this imports authoritative source snapshots and does not recalculate payroll.';

export interface HistoricalImportProvider {
  key: string;
  label: string;
  description: string;
  importer_version: string;
  accepted_extensions: string[];
  max_files: number;
  max_file_bytes: number;
  max_bundle_bytes: number;
  capabilities: {
    source_file_retention: boolean;
    cutover_verification: boolean;
    client_bootstrap: boolean;
    ytd_bridge: boolean;
  };
  limitations: string[];
}

export interface HistoricalMoneyTotals {
  gross_pay: string;
  adjusted_gross: string;
  pretax_deductions: string;
  employee_taxes: string;
  federal_income_tax: string;
  social_security_tax: string;
  medicare_tax: string;
  after_tax_deductions: string;
  net_pay: string;
  employer_taxes: string;
  employer_contributions: string;
  total_payroll_cost: string;
}

export interface HistoricalCutoverEvidence {
  version: number;
  generated_at: string;
  passed: boolean;
  batch_id: number;
  bundle_digest: string;
  importer_version: string;
  verification_parser_version: string;
  checks: Array<{ key: string; label: string; passed: boolean }>;
  counts: { worker_count: number; period_count: number; paycheck_count: number };
  totals: HistoricalMoneyTotals;
  years: Array<{
    year: string;
    paycheck_count: number;
    detailed_paycheck_count: number;
    opening_summary_count: number;
    totals: HistoricalMoneyTotals;
  }>;
  ledger_digests: Record<'workers' | 'periods' | 'paychecks', { source: string; stored: string }>;
  source_files: Array<{ filename: string; sha256: string; byte_size: number; report_type: string; verified: boolean }>;
  exceptions: Array<{ key: string; message: string }>;
  fresh_source_label: string;
}

export interface HistoricalCutoverReview {
  id: number;
  status: 'pending' | 'verified' | 'approved' | 'failed';
  evidence?: Partial<HistoricalCutoverEvidence>;
  evidence_digest?: string | null;
  verified_at?: string | null;
  verified_by_name?: string | null;
  verification_started_at?: string | null;
  verification_error?: string | null;
  exception_dispositions: Record<string, string>;
  attestations: Record<string, boolean>;
  attestation_labels: Record<string, string>;
  approval_notes?: string | null;
  ready_for_approval: boolean;
  approved_at?: string | null;
  approved_by_name?: string | null;
  approval_acknowledgement: string;
  updated_at: string;
}

export interface HistoricalEvidenceManifest {
  version: number;
  batch_id: number;
  source_system: string;
  source_label: string;
  bundle_digest: string;
  batch_status: HistoricalImportBatch['status'];
  generated_at: string;
  summary: {
    file_count: number;
    verified_file_count: number;
    required_report_count: number;
    required_present_count: number;
    required_headers_validated_count: number;
    tax_wage_report_count: number;
    tax_wage_years: number[];
    first_detailed_pay_date?: string | null;
    last_detailed_pay_date?: string | null;
    source_retention_ready: boolean;
    paycheck_reconciliation_ready: boolean;
    ytd_evidence_ready: boolean;
  };
  taxonomy: {
    paycheck_reconciliation: string;
    tax_wage_ytd: string;
    privacy: string;
  };
  rows: Array<{
    position: number;
    filename: string;
    report_type: string;
    report_label: string;
    evidence_layer: string;
    evidence_role: string;
    description: string;
    required: boolean;
    required_headers: string[];
    header_validation: 'validated' | 'classified' | 'failed' | 'not_applicable';
    row_count?: number | null;
    coverage_start?: string | null;
    coverage_end?: string | null;
    coverage_scope?: string | null;
    retention_status: string;
    verified_at?: string | null;
    byte_size: number;
    sha256: string;
  }>;
}

export interface HistoricalImportBatch {
  id: number;
  company_id: number;
  source_system: string;
  source_label: string;
  bundle_digest: string;
  importer_version: string;
  status: 'previewed' | 'applied' | 'locked' | 'failed';
  source_file_manifest: Array<{
    position: number;
    filename: string;
    sha256: string;
    byte_size: number;
    report_type: string;
    row_count?: number;
    parse_error?: string;
  }>;
  source_retention_summary: {
    expected_file_count: number;
    retained_file_count: number;
    verified_file_count: number;
    failed_file_count: number;
    ready: boolean;
    last_verified_at?: string | null;
  };
  source_files?: HistoricalImportSourceFile[];
  evidence_manifest?: HistoricalEvidenceManifest;
  preview_summary: {
    file_count: number;
    worker_count: number;
    period_count: number;
    paycheck_count: number;
    first_pay_date?: string;
    last_pay_date?: string;
    opening_summary_count?: number;
    check_number_count?: number;
    totals: HistoricalMoneyTotals;
  };
  reconciliation_summary: {
    passed: boolean;
    payroll_detail_rows?: number;
    native_paycheck_rows?: number;
    opening_summary_rows?: number;
    paycheck_history_rows?: number;
    payroll_summary_rows?: number;
    matched_native_rows?: number;
    matched_summary_rows?: number;
    unmatched_detail_rows?: number;
    unmatched_history_rows?: number;
    unmatched_summary_detail_rows?: number;
    unmatched_summary_rows?: number;
    mismatched_summary_rows?: number;
    errors: string[];
  };
  tax_wage_reconciliation?: {
    passed: boolean;
    report_count: number;
    not_available?: boolean;
    checks: Array<{
      key: string;
      year?: number;
      label: string;
      source?: string;
      source_amount?: string;
      calculated_amount?: string;
      passed: boolean;
    }>;
    errors: string[];
  };
  worker_review_summary: {
    total: number;
    needs_review: number;
    linked: number;
    archive_only: number;
  };
  warnings: string[];
  errors: string[];
  applied_at?: string | null;
  applied_by_name?: string | null;
  locked_at?: string | null;
  locked_by_name?: string | null;
  cutover_review?: HistoricalCutoverReview | null;
  client_bootstrap?: HistoricalClientBootstrapSummary | null;
  ytd_bridge?: HistoricalYtdBridgeSummary | null;
  created_at: string;
}

export interface HistoricalYtdBridgeSummary {
  id: number;
  revision: number;
  supersedes_historical_ytd_bridge_id?: number | null;
  status: 'previewed' | 'applied';
  plan_digest: string;
  preview_summary: {
    employee_count: number;
    balance_count: number;
    tax_years: number[];
    through_pay_date: string;
    through_period_end?: string | null;
    gross_pay: string;
    net_pay: string;
    adjustment_ids?: number[];
    adjustments?: Array<{
      id: number;
      historical_paycheck_id: number;
      historical_pay_period_id: number;
      effective_pay_date: string;
      kind: string;
      reason: string;
      gross_pay: string;
      net_pay: string;
      filing_review_state: string;
      downstream_impact_acknowledged: boolean;
    }>;
    adjustment_digest?: string;
    source_snapshot_totals?: Record<string, string>;
    adjustment_deltas?: Record<string, string>;
    adjusted_totals?: Record<string, string>;
  };
  reconciliation_summary: {
    passed: boolean;
    checks: Array<{
      key: string;
      year: number;
      label: string;
      source_amount: string | null;
      bridge_amount: string | null;
      passed: boolean;
    }>;
    errors: string[];
  };
  ready_to_apply: boolean;
  applied_at?: string | null;
  applied_by_name?: string | null;
  acknowledgement: string;
  created_at: string;
  updated_at: string;
}

export interface HistoricalYtdBridge extends HistoricalYtdBridgeSummary {
  warnings: string[];
  errors: string[];
}

export interface HistoricalClientBootstrapSummary {
  id: number;
  status: 'previewed' | 'pending' | 'applied' | 'failed';
  plan_digest: string;
  preview_summary: {
    worker_count: number;
    active_employee_count: number;
    inactive_employee_count: number;
    hourly_employee_count: number;
    variable_pay_employee_count: number;
    wage_rate_count: number;
    payroll_field_assignment_count: number;
    employees_with_recurring_setup_count: number;
    employees_needing_review_count: number;
    error_count: number;
  };
  ready_to_apply: boolean;
  apply_started_at?: string | null;
  apply_error?: string | null;
  applied_at?: string | null;
  applied_by_name?: string | null;
  acknowledgement: string;
  created_at: string;
  updated_at: string;
}

export interface HistoricalClientBootstrap extends HistoricalClientBootstrapSummary {
  warnings: Array<{ message: string; worker_count: number }>;
  errors: string[];
  review_items: Array<{
    code: string;
    message: string;
    worker_count: number;
    historical_worker_ids: number[];
  }>;
}

export interface HistoricalImportSourceFile {
  id: number;
  original_filename: string;
  content_type: string;
  byte_size: number;
  sha256: string;
  report_type: string;
  position: number;
  verification_status: 'verified' | 'failed';
  verified_at?: string | null;
  verification_error?: string | null;
}

export interface HistoricalPayPeriod {
  id: number;
  period_type: 'regular' | 'opening_summary';
  start_date: string;
  end_date: string;
  pay_date: string;
  source_label: string;
  paycheck_count: number;
  totals: HistoricalMoneyTotals;
}

export interface HistoricalWorker {
  id: number;
  source_name: string;
  source_status: 'active' | 'inactive' | 'unknown';
  hire_date?: string | null;
  employee_id?: number | null;
  employee_name?: string | null;
  mapping_status: 'needs_review' | 'exact_match' | 'manual_match' | 'archive_only';
  match_method?: string | null;
  match_confidence?: number | null;
}

export interface HistoricalBreakdownLine {
  label: string;
  amount: string;
}

export interface HistoricalPaycheck {
  id: number;
  historical_pay_period_id: number;
  historical_worker_id: number;
  employee_id?: number | null;
  employee_name?: string | null;
  source_employee_name: string;
  pay_date: string;
  period_start: string;
  period_end: string;
  period_type: 'regular' | 'opening_summary';
  payment_method?: string | null;
  check_number?: string | null;
  provider_payment_reference?: string | null;
  source_status: string;
  reconciliation_status: 'matched' | 'opening_summary' | 'unmatched';
  hours_total: string;
  gross_pay: string;
  adjusted_gross: string;
  pretax_deductions: string;
  employee_taxes: string;
  federal_income_tax: string;
  social_security_tax: string;
  medicare_tax: string;
  after_tax_deductions: string;
  net_pay: string;
  employer_taxes: string;
  employer_contributions: string;
  total_payroll_cost: string;
  hours_breakdown: HistoricalBreakdownLine[];
  earnings_breakdown: HistoricalBreakdownLine[];
  pretax_deduction_breakdown: HistoricalBreakdownLine[];
  after_tax_deduction_breakdown: HistoricalBreakdownLine[];
  employee_tax_breakdown: HistoricalBreakdownLine[];
  employer_tax_breakdown: HistoricalBreakdownLine[];
  employer_contribution_breakdown: HistoricalBreakdownLine[];
}

export interface HistoricalPaycheckAdjustmentEvent {
  id: number;
  event_type: string;
  note?: string | null;
  metadata: Record<string, unknown>;
  historical_ytd_bridge_id?: number | null;
  created_at: string;
  created_by_name?: string | null;
}

export interface HistoricalPaycheckAdjustment {
  id: number;
  historical_paycheck_id: number;
  reverses_adjustment_id?: number | null;
  kind: 'correction' | 'void' | 'reversal';
  effective_pay_date: string;
  filing_year: number;
  filing_quarter: number;
  reason: string;
  external_reference?: string | null;
  evidence_metadata: Record<string, unknown>;
  idempotency_key: string;
  created_at: string;
  created_by_name?: string | null;
  filing_review_state: 'unreviewed' | 'no_amendment_required' | 'amendment_required' | 'amendment_filed_external';
  downstream_impact_required: boolean;
  downstream_impact_acknowledged: boolean;
  values: Record<string, string | HistoricalBreakdownLine[]>;
  events: HistoricalPaycheckAdjustmentEvent[];
}

export interface HistoricalAdjustmentInput {
  kind: 'correction' | 'void';
  effective_pay_date: string;
  reason: string;
  external_reference?: string;
  idempotency_key: string;
  gross_pay?: number;
  pretax_deductions?: number;
  federal_income_tax?: number;
  social_security_tax?: number;
  medicare_tax?: number;
  after_tax_deductions?: number;
  employer_taxes?: number;
  employer_contributions?: number;
}

export interface HistoricalAdjustmentPreview {
  attributes: Record<string, unknown>;
  errors: string[];
  warnings: string[];
  downstream_pay_period_ids: number[];
  digest: string;
  ready: boolean;
}

export interface PayrollHistoryCapabilities {
  view: boolean;
  edit: boolean;
  delete: boolean;
  enter_hours: boolean;
  run: boolean;
  approve: boolean;
  commit: boolean;
}

export interface PayrollGoLiveGateState {
  required: boolean;
  approved: boolean;
  comparison_only: boolean;
  effective_on: string | null;
  review_status: 'draft' | 'setup_applied' | 'approved' | null;
  blockers: string[];
}

export interface PayrollHistoryRecord {
  key: string;
  record_type: 'native' | 'imported';
  id: number;
  company_id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  status: 'draft' | 'calculated' | 'approved' | 'committed' | 'locked';
  client_review_status?: string;
  can_decide_payroll_review?: boolean;
  client_payroll_approval_required?: boolean;
  payroll_review?: import('@/types').PayrollReviewApproval | null;
  cycle?: 'regular' | 'supplemental' | null;
  run_purpose: import('@/types').PayRunPurpose;
  includes_base_salary: boolean;
  includes_recurring_items: boolean;
  correction_status?: import('@/types').CorrectionStatus | null;
  parallel_run?: boolean;
  test_workspace_role?: 'baseline' | 'practice' | null;
  notes?: string | null;
  compliance_warnings?: string[];
  annual_fica_review_note?: string | null;
  employee_count: number;
  total_gross: number;
  total_net: number;
  processed_at?: string | null;
  processed_by_name?: string | null;
  source: {
    system: 'cornerstone' | 'quickbooks_online' | 'prior_provider';
    label: string;
    detail: string;
    locked: boolean;
    import_batch_id?: number;
    importer_version?: string;
    locked_at?: string | null;
    locked_by_name?: string | null;
  };
  capabilities: PayrollHistoryCapabilities;
}

export interface ImportedPayPeriodDetail extends PayrollHistoryRecord {
  record_type: 'imported';
  paychecks: HistoricalPaycheck[];
}

export interface ClientOpenPayrollPeriod {
  ref: string;
  start_date: string;
  end_date: string;
  pay_date: string | null;
  review_pay_period_id?: number;
  client_payroll_status: string;
  client_state?: string;
  pay_date_expected?: boolean;
  opens_on?: string;
  last_submitted_at?: string | null;
}

export interface ClientPayrollHistoryResponse {
  open_period?: ClientOpenPayrollPeriod | null;
  pay_periods: PayrollHistoryRecord[];
  meta: PaginationMeta & {
    statuses: Record<string, number>;
    sources: Record<string, number>;
    years: number[];
    payroll_go_live?: PayrollGoLiveGateState;
  };
}

export const payrollHistoryApi = {
  list: (
    params: { page?: number; per_page?: number; status?: string; year?: number; search?: string; sort?: string; direction?: 'asc' | 'desc'; source?: 'all' | 'cornerstone' | 'quickbooks' | 'prior_provider'; register_eligible?: boolean },
    companyId: number,
  ): Promise<{ data: PayrollHistoryRecord[]; meta: PaginationMeta & { statuses: Record<string, number>; sources: Record<string, number>; years: number[]; payroll_go_live?: PayrollGoLiveGateState; unconfirmed_contact_changes?: number | null; prior_provider_history_available?: boolean; prior_provider_history_recorded?: { period_count: number } } }> =>
    api.get<{ data: PayrollHistoryRecord[]; meta: PaginationMeta & { statuses: Record<string, number>; sources: Record<string, number>; years: number[]; payroll_go_live?: PayrollGoLiveGateState; unconfirmed_contact_changes?: number | null; prior_provider_history_available?: boolean; prior_provider_history_recorded?: { period_count: number } } }>('/admin/payroll_history', params, { companyId }),
  importedPayPeriod: (
    id: number,
    params: { page?: number; per_page?: number },
    companyId: number,
  ): Promise<{ data: ImportedPayPeriodDetail; meta: PaginationMeta }> =>
    api.get<{ data: ImportedPayPeriodDetail; meta: PaginationMeta }>(`/admin/imported_pay_periods/${id}`, params, { companyId }),
};

export interface PayrollGoLiveParallelRun {
  id: number;
  pay_period_id: number;
  period_start: string;
  period_end: string;
  pay_date: string;
  result: 'pass' | 'fail';
  source_employee_count: number;
  cornerstone_employee_count: number;
  source_gross_pay: string;
  source_net_pay: string;
  source_taxes: string;
  source_deductions: string;
  cornerstone_gross_pay: string;
  cornerstone_net_pay: string;
  cornerstone_taxes: string;
  cornerstone_deductions: string;
  differences: Record<string, string | number>;
  notes: string;
  recorded_by_name?: string | null;
  recorded_at: string;
}

export interface PayrollGoLiveReview {
  id: number;
  status: 'draft' | 'setup_applied' | 'approved';
  source_company: { id: number; name: string };
  historical_import_batch_id: number;
  effective_on: string;
  plan_digest: string;
  setup_summary: Record<string, number>;
  setup_plan: {
    company_field_proposals?: Array<{
      field: string;
      source_value: unknown;
      current_value: unknown;
      proposed_value: unknown;
      decision: 'already_matches' | 'retain_successor' | 'fill_blank_from_predecessor' | 'missing_in_both';
      requires_review: boolean;
    }>;
    employee_matches?: Array<{
      source_employee_id: number;
      employee_id: number;
      employee_name: string;
      match_method: 'ssn' | 'business_ein';
    }>;
  };
  warnings: string[];
  errors: string[];
  setup_applied_at?: string | null;
  setup_applied_by_name?: string | null;
  attestations: Record<string, boolean>;
  attestation_labels: Record<string, string>;
  review_notes?: string | null;
  ready_for_signoff: boolean;
  blockers: string[];
  readiness: Record<string, boolean | number>;
  company_setup: {
    status: 'missing_required' | 'needs_review' | 'stale' | 'current';
    current: boolean;
    missing_required_fields: string[];
    sections: Array<{
      key: string;
      label: string;
      description: string;
      fields: Record<string, boolean>;
      missing_required_fields: string[];
      complete: boolean;
    }>;
    reviewed_at?: string | null;
    reviewed_by_name?: string | null;
    review_notes?: string | null;
    acknowledgement: string;
  };
  parallel_runs: PayrollGoLiveParallelRun[];
  technical_signed_at?: string | null;
  technical_signed_by_name?: string | null;
  operations_signed_at?: string | null;
  operations_signed_by_name?: string | null;
  approved_at?: string | null;
  created_at: string;
  updated_at: string;
}

export interface PayrollGoLivePayload {
  data: PayrollGoLiveReview | null;
  source_companies: Array<{ id: number; name: string; active: boolean; employee_count: number }>;
  historical_imports: Array<{ id: number; source_label: string; status: string; bootstrap_applied: boolean; ytd_bridge_applied: boolean }>;
  eligible_pay_periods: Array<{
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: string;
    parallel_run: boolean;
    employee_count: number;
    gross_pay: string;
    net_pay: string;
  }>;
  permissions: {
    can_preview_setup: boolean;
    can_apply_setup: boolean;
    can_record_parallel: boolean;
    can_review_company_setup: boolean;
    can_sign_technical: boolean;
    can_sign_operations: boolean;
  };
  acknowledgements: { apply_setup: string; technical: string; operations: string };
}

export const payrollGoLiveApi = {
  show: (companyId: number): Promise<PayrollGoLivePayload> =>
    api.get<PayrollGoLivePayload>('/admin/payroll_go_live', undefined, { companyId }),
  preview: (input: { source_company_id: number; historical_import_batch_id: number; effective_on: string }, companyId: number): Promise<PayrollGoLivePayload> =>
    api.post<PayrollGoLivePayload>('/admin/payroll_go_live/preview_setup', input, { companyId }),
  apply: (acknowledgement: string, companyId: number): Promise<PayrollGoLivePayload> =>
    api.post<PayrollGoLivePayload>('/admin/payroll_go_live/apply_setup', { acknowledgement }, { companyId }),
  recordParallel: (input: { pay_period_id: number; source_totals: Record<string, string | number>; notes: string }, companyId: number): Promise<PayrollGoLivePayload> =>
    api.post<PayrollGoLivePayload>('/admin/payroll_go_live/record_parallel_run', input, { companyId }),
  reviewCompanySetup: (input: { acknowledgement: string; notes: string }, companyId: number): Promise<PayrollGoLivePayload> =>
    api.post<PayrollGoLivePayload>('/admin/payroll_go_live/review_company_setup', input, { companyId }),
  updateReview: (input: { attestations: Record<string, boolean>; review_notes: string }, companyId: number): Promise<PayrollGoLivePayload> =>
    api.patch<PayrollGoLivePayload>('/admin/payroll_go_live/update_review', input, { companyId }),
  signTechnical: (acknowledgement: string, companyId: number): Promise<PayrollGoLivePayload> =>
    api.post<PayrollGoLivePayload>('/admin/payroll_go_live/sign_technical', { acknowledgement }, { companyId }),
  signOperations: (acknowledgement: string, companyId: number): Promise<PayrollGoLivePayload> =>
    api.post<PayrollGoLivePayload>('/admin/payroll_go_live/sign_operations', { acknowledgement }, { companyId }),
};

export const historicalAdjustmentsApi = {
  list: (historicalPaycheckId: number, companyId: number): Promise<{ data: HistoricalPaycheckAdjustment[] }> =>
    api.get<{ data: HistoricalPaycheckAdjustment[] }>(`/admin/historical_paychecks/${historicalPaycheckId}/adjustments`, undefined, { companyId }),
  preview: (historicalPaycheckId: number, adjustment: HistoricalAdjustmentInput, companyId: number): Promise<{ data: HistoricalAdjustmentPreview }> =>
    api.post<{ data: HistoricalAdjustmentPreview }>(`/admin/historical_paychecks/${historicalPaycheckId}/adjustments/preview`, { adjustment }, { companyId }),
  create: (historicalPaycheckId: number, adjustment: HistoricalAdjustmentInput, previewDigest: string, acknowledgement: string, companyId: number): Promise<{ data: HistoricalPaycheckAdjustment }> =>
    api.post<{ data: HistoricalPaycheckAdjustment }>(`/admin/historical_paychecks/${historicalPaycheckId}/adjustments`, { adjustment, preview_digest: previewDigest, acknowledgement }, { companyId }),
  event: (id: number, eventType: string, note: string, companyId: number): Promise<{ data: HistoricalPaycheckAdjustmentEvent }> =>
    api.post<{ data: HistoricalPaycheckAdjustmentEvent }>(`/admin/historical_paycheck_adjustments/${id}/event`, { event_type: eventType, note }, { companyId }),
  reverse: (id: number, reason: string, idempotencyKey: string, acknowledgement: string, companyId: number): Promise<{ data: HistoricalPaycheckAdjustment }> =>
    api.post<{ data: HistoricalPaycheckAdjustment }>(`/admin/historical_paycheck_adjustments/${id}/reverse`, { reason, idempotency_key: idempotencyKey, acknowledgement }, { companyId }),
};

export interface HistoricalImportDetail extends HistoricalImportBatch {
  client_bootstrap?: HistoricalClientBootstrap | null;
  ytd_bridge?: HistoricalYtdBridge | null;
  periods: HistoricalPayPeriod[];
  workers: HistoricalWorker[];
  paychecks: HistoricalPaycheck[];
}

export interface HistoricalArchiveSummary {
  applied_batch_count: number;
  paycheck_count: number;
  worker_count: number;
  first_pay_date?: string | null;
  last_pay_date?: string | null;
  gross_pay: string;
  net_pay: string;
}

export type HistoricalReportType = 'register' | 'employee_summary' | 'taxes' | 'deductions' | 'checks';

export interface HistoricalReportColumn {
  key: string;
  label: string;
  format: 'date' | 'text' | 'number' | 'money';
}

export interface HistoricalReportMoneyTotals {
  gross_pay: string;
  pretax_deductions: string;
  employee_taxes: string;
  after_tax_deductions: string;
  net_pay: string;
  employer_taxes: string;
  employer_contributions: string;
  total_payroll_cost: string;
}

export interface HistoricalReport {
  report_type: HistoricalReportType;
  title: string;
  description: string;
  generated_at: string;
  source_statement: string;
  filters: { year: number | null; worker_key: string | null };
  available_years: number[];
  available_workers: Array<{ key: string; name: string }>;
  columns: HistoricalReportColumn[];
  rows: Array<Record<string, string | number | null>>;
  summary: {
    row_count: number;
    paycheck_count: number;
    detailed_paycheck_count: number;
    opening_summary_count: number;
    totals: HistoricalReportMoneyTotals;
    detailed_paycheck_totals: HistoricalReportMoneyTotals;
    opening_summary_totals: HistoricalReportMoneyTotals;
    missing_check_number_count: number;
  };
  coverage: {
    first_detailed_pay_date: string | null;
    last_detailed_pay_date: string | null;
    opening_summary_start: string | null;
    opening_summary_end: string | null;
  };
  warnings: string[];
  provenance: Array<{
    batch_id: number;
    source_label: string;
    status: 'applied' | 'locked';
    bundle_digest: string;
    importer_version: string;
    applied_at: string | null;
    locked_at: string | null;
    retained_file_count: number;
    verified_file_count: number;
  }>;
}

export interface HistoricalReportResponse {
  data: HistoricalReport;
  meta: PaginationMeta;
}

export type QuickbooksStubPreviewPage =
  | {
      page: number;
      status: 'matched' | 'image_review' | 'possible_ssn';
      has_image?: boolean;
      employee_name: string;
      pay_date: string;
      net_pay: string;
      check_number: string | null;
      review_token: string;
    }
  | { page: number; status: 'full_ssn' | 'unreadable' | 'ambiguous' | 'duplicate_page' | 'unmatched' | 'already_posted' | 'conflicting_original' };

export interface QuickbooksCheckWarning {
  employee_id: number;
  employee_name: string;
  row_count: number;
  payday_count: number;
  duplicate_groups: number;
}

export const quickbooksStubUploadsApi = {
  preview(companyId: number, file: File) {
    const form = new FormData();
    form.append('upload', file);
    return api.postForm<{ data: QuickbooksStubPreviewPage[] }>('/admin/quickbooks_stub_upload/preview', form, { companyId });
  },
  viewPage(companyId: number, file: File, token: string) {
    const form = new FormData();
    form.append('upload', file);
    form.append('review_token', token);
    return api.postFormBlob('/admin/quickbooks_stub_upload/view_page', form, { companyId });
  },
  confirm(companyId: number, file: File, tokens: string[], imageTokens: string[], numberTokens: string[]) {
    const form = new FormData();
    form.append('upload', file);
    tokens.forEach((token) => form.append('review_tokens[]', token));
    imageTokens.forEach((token) => form.append('image_review_tokens[]', token));
    numberTokens.forEach((token) => form.append('number_review_tokens[]', token));
    return api.postForm<{ data: Array<{ document_id: number; historical_paycheck_id: number }> }>(
      '/admin/quickbooks_stub_upload/confirm', form, { companyId },
    );
  },
};

export const historicalImportsApi = {
  list: (params?: { page?: number; per_page?: number; exclude_source_system?: string }): Promise<{ data: HistoricalImportBatch[]; meta: PaginationMeta & { archive: HistoricalArchiveSummary; original_stub_upload_enabled?: boolean; quickbooks_check_warnings?: QuickbooksCheckWarning[]; import_providers: HistoricalImportProvider[] } }> =>
    api.get<{ data: HistoricalImportBatch[]; meta: PaginationMeta & { archive: HistoricalArchiveSummary; import_providers: HistoricalImportProvider[] } }>('/admin/historical_imports', params),
  show: (id: number, params?: { page?: number; per_page?: number; period_id?: number; year?: number; search?: string }): Promise<{ data: HistoricalImportDetail; meta: PaginationMeta }> =>
    api.get<{ data: HistoricalImportDetail; meta: PaginationMeta }>(`/admin/historical_imports/${id}`, params),
  preview: (files: File[], sourceSystem = 'quickbooks_online'): Promise<{ data: HistoricalImportBatch; meta: { idempotent: boolean } }> => {
    const form = new FormData();
    form.append('source_system', sourceSystem);
    files.forEach((file) => form.append('files[]', file));
    return api.postForm<{ data: HistoricalImportBatch; meta: { idempotent: boolean } }>('/admin/historical_imports/preview', form);
  },
  apply: (id: number): Promise<{ data: HistoricalImportBatch }> => api.post<{ data: HistoricalImportBatch }>(`/admin/historical_imports/${id}/apply`, {
    acknowledgement: HISTORICAL_IMPORT_ACKNOWLEDGEMENT,
  }),
  lock: (id: number): Promise<{ data: HistoricalImportBatch }> => api.post<{ data: HistoricalImportBatch }>(`/admin/historical_imports/${id}/lock`),
  verifySourceFiles: (id: number): Promise<{ data: HistoricalImportBatch; meta: { all_verified: boolean } }> =>
    api.post<{ data: HistoricalImportBatch; meta: { all_verified: boolean } }>(`/admin/historical_imports/${id}/verify_source_files`),
  downloadSourceFile: (batchId: number, sourceFileId: number): Promise<Blob> =>
    api.getBlob(`/admin/historical_imports/${batchId}/source_files/${sourceFileId}/download`),
  downloadEvidenceManifest: (batchId: number): Promise<BlobDownload> =>
    api.getBlobWithParams(`/admin/historical_imports/${batchId}/download_evidence_manifest`),
  mapWorker: (batchId: number, workerId: number, employeeId: number): Promise<{ data: HistoricalWorker }> =>
    api.patch<{ data: HistoricalWorker }>(`/admin/historical_imports/${batchId}/workers/${workerId}`, { employee_id: employeeId }),
  keepWorkerArchiveOnly: (batchId: number, workerId: number): Promise<{ data: HistoricalWorker }> =>
    api.patch<{ data: HistoricalWorker }>(`/admin/historical_imports/${batchId}/workers/${workerId}`, { archive_only: true }),
  archiveUnlinkedWorkers: (batchId: number): Promise<{ data: HistoricalImportBatch; meta: { reviewed_count: number } }> =>
    api.post<{ data: HistoricalImportBatch; meta: { reviewed_count: number } }>(`/admin/historical_imports/${batchId}/archive_unlinked_workers`),
  previewClientBootstrap: (batchId: number): Promise<{ data: HistoricalClientBootstrap }> =>
    api.post<{ data: HistoricalClientBootstrap }>(`/admin/historical_imports/${batchId}/preview_client_bootstrap`),
  applyClientBootstrap: (batchId: number, acknowledgement: string): Promise<{ data: HistoricalImportBatch; meta: { enqueued: boolean } }> =>
    api.post<{ data: HistoricalImportBatch; meta: { enqueued: boolean } }>(`/admin/historical_imports/${batchId}/apply_client_bootstrap`, { acknowledgement }),
  previewYtdBridge: (batchId: number): Promise<{ data: HistoricalYtdBridge }> =>
    api.post<{ data: HistoricalYtdBridge }>(`/admin/historical_imports/${batchId}/preview_ytd_bridge`),
  applyYtdBridge: (batchId: number, acknowledgement: string): Promise<{ data: HistoricalImportBatch }> =>
    api.post<{ data: HistoricalImportBatch }>(`/admin/historical_imports/${batchId}/apply_ytd_bridge`, { acknowledgement }),
  verifyCutover: (batchId: number): Promise<{ data: HistoricalImportBatch; meta: { enqueued: boolean; status: HistoricalCutoverReview['status'] } }> =>
    api.post<{ data: HistoricalImportBatch; meta: { enqueued: boolean; status: HistoricalCutoverReview['status'] } }>(`/admin/historical_imports/${batchId}/verify_cutover`),
  updateCutoverReview: (
    batchId: number,
    payload: { exception_dispositions: Record<string, string>; attestations: Record<string, boolean>; approval_notes: string },
  ): Promise<{ data: HistoricalImportBatch }> =>
    api.patch<{ data: HistoricalImportBatch }>(`/admin/historical_imports/${batchId}/update_cutover_review`, payload),
  approveCutover: (batchId: number, acknowledgement: string): Promise<{ data: HistoricalImportBatch }> =>
    api.post<{ data: HistoricalImportBatch }>(`/admin/historical_imports/${batchId}/approve_cutover`, { acknowledgement }),
  downloadCutoverEvidence: (batchId: number): Promise<BlobDownload> =>
    api.getBlobWithParams(`/admin/historical_imports/${batchId}/download_cutover_evidence`),
};

export const historicalReportsApi = {
  show: (
    reportType: HistoricalReportType,
    params?: { page?: number; per_page?: number; year?: number; worker_key?: string },
    signal?: AbortSignal,
  ): Promise<HistoricalReportResponse> =>
    api.get<HistoricalReportResponse>(`/admin/historical_reports/${reportType}`, params, { signal }),
  download: (
    reportType: HistoricalReportType,
    format: 'csv' | 'xlsx' | 'pdf',
    params?: { year?: number; worker_key?: string },
  ): Promise<BlobDownload> =>
    api.getBlobWithParams(`/admin/historical_reports/${reportType}/${format}`, params),
};

export interface ExpenseVendor {
  id: number;
  organization_id: number;
  name: string;
  email?: string | null;
  notes?: string | null;
  active: boolean;
}

export interface ExpensePayment {
  id: number;
  amount: string;
  paid_on: string;
  payment_method: string;
  reference_number?: string | null;
  notes?: string | null;
  reversed_at?: string | null;
  reversal_reason?: string | null;
}

export interface ExpenseArtifact {
  id: number;
  filename: string;
  content_type: string;
  byte_size: number;
  sha256: string;
  created_at: string;
}

export interface Expense {
  id: number;
  organization_id: number;
  expense_vendor_id: number;
  vendor_name: string;
  reference_number?: string | null;
  source_key?: string | null;
  category: string;
  entry_kind: 'bill' | 'purchase';
  description: string;
  expense_on: string;
  due_on?: string | null;
  total_amount: string;
  amount_paid: string;
  balance_due: string;
  payment_status: 'open' | 'partial' | 'paid' | 'overdue' | 'voided';
  currency: string;
  voided_at?: string | null;
  void_reason?: string | null;
  artifact_count: number;
  payments?: ExpensePayment[];
  artifacts?: ExpenseArtifact[];
}

export interface ExpenseSummary {
  currencies: { currency: string; total_amount: string; amount_paid: string; balance_due: string }[];
  overdue_count: number;
}

export interface FinanceOverview {
  finance_book_id: number;
  as_of: string;
  currencies: Array<{
    currency: string;
    receivables: string;
    overdue_receivables: string;
    payments_received: string;
    payables: string;
    overdue_payables: string;
    payments_made: string;
    open_invoice_count: number;
    overdue_invoice_count: number;
    open_expense_count: number;
    overdue_expense_count: number;
  }>;
}

export const financeOverviewApi = {
  show: (asOf?: string): Promise<FinanceOverview> => api.get<FinanceOverview>('/admin/finance_overview', asOf ? { as_of: asOf } : undefined),
};

export interface FinanceApiToken {
  id: number;
  organization_id: number;
  finance_book_id: number;
  name: string;
  scopes: string[];
  expires_at: string;
  revoked_at: string | null;
  last_used_at: string | null;
  created_at: string;
}

export const financeApiTokensApi = {
  list: (): Promise<{ finance_book_id: number; tokens: FinanceApiToken[] }> =>
    api.get('/admin/finance_api_tokens'),
  create: (name: string, draftWrite = false): Promise<{ token: FinanceApiToken; secret: string }> =>
    api.post('/admin/finance_api_tokens', { name, draft_write: draftWrite }),
  revoke: (id: number): Promise<{ token: FinanceApiToken }> =>
    api.delete(`/admin/finance_api_tokens/${id}`),
};

export const expenseVendorsApi = {
  list: (active = false) => api.get<{ expense_vendors: ExpenseVendor[] }>('/admin/expense_vendors', { active }),
  create: (data: { name: string; email?: string; notes?: string }) =>
    api.post<{ expense_vendor: ExpenseVendor }>('/admin/expense_vendors', { expense_vendor: data }),
  update: (id: number, data: Partial<Pick<ExpenseVendor, 'name' | 'email' | 'notes' | 'active'>>) =>
    api.patch<{ expense_vendor: ExpenseVendor }>(`/admin/expense_vendors/${id}`, { expense_vendor: data }),
};

export const expensesApi = {
  list: (params?: { page?: number; per_page?: number; vendor_id?: number; category?: string; from?: string; to?: string; include_voided?: boolean; q?: string; status?: string; kind?: 'bill' | 'purchase' }): Promise<{ expenses: Expense[]; meta: { page: number; per_page: number; total_count: number }; summary: ExpenseSummary }> =>
    api.get<{ expenses: Expense[]; meta: { page: number; per_page: number; total_count: number }; summary: ExpenseSummary }>('/admin/expenses', params),
  show: (id: number) => api.get<{ expense: Expense }>(`/admin/expenses/${id}`),
  create: (data: {
    expense_vendor_id: number; category: string; description: string; expense_on: string; due_on?: string;
    total_amount: string; currency: string; reference_number?: string; source_key?: string;
  }, payment?: { paid_on: string; payment_method: string; reference_number?: string; notes?: string }): Promise<{ expense: Expense; already_exists?: boolean }> =>
    api.post<{ expense: Expense; already_exists?: boolean }>('/admin/expenses', { expense: data, ...(payment ? { payment } : {}) }),
  update: (id: number, data: Partial<Expense>) => api.patch<{ expense: Expense }>(`/admin/expenses/${id}`, { expense: data }),
  recordPayment: (id: number, data: { amount: string; paid_on: string; payment_method: string; reference_number?: string; notes?: string }) =>
    api.post<{ payment_id: number; expense: Expense }>(`/admin/expenses/${id}/payments`, data),
  reversePayment: (id: number, paymentId: number, reason: string) =>
    api.post<{ expense: Expense }>(`/admin/expenses/${id}/payments/${paymentId}/reverse`, { reason }),
  void: (id: number, reason: string) => api.post<{ expense: Expense }>(`/admin/expenses/${id}/void`, { reason }),
  uploadArtifact: (id: number, file: File) => {
    const form = new FormData();
    form.append('file', file);
    return api.postForm<{ artifact: ExpenseArtifact }>(`/admin/expenses/${id}/upload_artifact`, form);
  },
  downloadArtifact: (id: number, artifactId: number) =>
    api.getBlobWithParams(`/admin/expenses/${id}/artifacts/${artifactId}`),
  export: (params?: { vendor_id?: number; category?: string; from?: string; to?: string; include_voided?: boolean; q?: string; status?: string; kind?: 'bill' | 'purchase' }): Promise<BlobDownload> =>
    api.getBlobWithParams('/admin/expenses/export', params),
};

const STAFF_DRAFT_STORAGE_PREFIXES = [
  'prior-provider-history:',
  'pay-item-draft:',
  'shared-pay-field-draft:',
  // Tax Practice drafts and saved searches, so a shared office computer keeps none after sign-out.
  'tax-practice:',
  'company-package-draft:',
  'organization-package-draft:',
  'firm-defaults-draft:',
  'firm-checklist-draft:',
  'company-checklist-draft:',
  // Unsaved Website editor drafts (pages, brand and search details).
  'website-draft:',
  // The one-page new invoice (signed-in person, organization and book in the key).
  'invoice-new:',
] as const;

// Auth
export function clearPriorProviderDrafts(): void {
  try {
    for (let index = sessionStorage.length - 1; index >= 0; index -= 1) {
      const key = sessionStorage.key(index);
      if (key && STAFF_DRAFT_STORAGE_PREFIXES.some((prefix) => key.startsWith(prefix))) {
        sessionStorage.removeItem(key);
      }
    }
  } catch { /* Storage can be unavailable in restricted browser contexts. */ }
}

type AuthMeResponse =
  | {
    user: AuthApiUser; mfa_required?: boolean; mfa_verified?: boolean; code?: never; error?: never;
    /**
     * tax_staff: an active Tax staff grant, never true in a support (View-As) session.
     * tax_workspace_active: tax_staff and the organization's Tax Practice workspace switch is on.
     */
    roles?: { tax_staff?: boolean; tax_workspace_active?: boolean; tax_client_links_count?: number };
    entitlements?: AuthEntitlements | null;
    /** Each firm's branded Tax Client Portal where this login has a profile (#990); empty in a support (View-As) session. */
    tax_portal_workspaces?: { organization_id: number; organization_name: string; portal_host_label: string | null; portal_url: string | null; links_count: number }[];
  }
  /** The 200 bootstrap for a session MFA turns away: code says what to do next, as on every MFA 403. */
  | { user?: never; mfa_required: true; mfa_verified: false; code?: 'mfa_required' | 'mfa_enrollment_required'; error?: string };

// Prefetched reads are keyed by the user /auth/me names, so a different person never receives them.
function rememberSignedInUser(response: AuthMeResponse): AuthMeResponse {
  const user = response?.user;
  api.setUserId(typeof user?.id === 'number' ? user.id : null, user?.role === 'client');
  return response;
}

export const authApi = {
  me: (authToken?: string | null, companyId?: number) =>
    api.get<AuthMeResponse>('/auth/me', undefined, { notifyMaintenance: false, authToken, ...(companyId === undefined ? {} : { companyId }) })
      .then(rememberSignedInUser),
  createCableTicket: (companyId: number) => api.post<{ ticket: string; expires_in: number }>('/cable_ticket', undefined, { companyId, notifyMaintenance: false }),
  login: (token: string) => {
    api.setAuthToken(token);
    return api.get<AuthMeResponse>('/auth/me', undefined, { notifyMaintenance: false }).then(rememberSignedInUser);
  },
  logout: () => {
    clearPriorProviderDrafts();
    api.setAuthToken(null);
    api.setUserId(null);
    companiesApi.clearActiveCompanyId();
  },
};

export interface PayrollCorrectionPreflight {
  later_committed_run_ids?: number[];
  eligible: boolean;
  blockers: string[];
  employee_checks: PayrollCorrectionPayment[];
  other_payments: PayrollCorrectionPayment[];
  requires_unpaid_acknowledgement: boolean;
}
export interface PayrollCorrectionPayment {
  number_release_review?: CheckNumberReleaseReview;
  id: number; check_number: string | null; payee: string; amount: number; status: string; already_voided: boolean;
}

export interface TippedOccupation {
  id: number;
  occupation_code: string;
  effective_from: string;
  effective_to: string | null;
}

type TippedOccupationHistory = { data: TippedOccupation[]; codes: Record<string, string> };
type TippedOccupationInput = { occupation_code: string; effective_from: string; effective_to?: string; replace_id?: number };

export const tippedOccupationsApi = {
  catalog: (companyId: number) =>
    api.get<{ codes: Record<string, string> }>('/admin/tipped_occupation_codes', undefined, { companyId }),
  history: (employeeId: number, companyId: number) =>
    api.get<TippedOccupationHistory>(`/admin/employees/${employeeId}/tipped_occupations`, undefined, { companyId }),
  save: (employeeId: number, companyId: number, input: TippedOccupationInput) =>
    api.post<TippedOccupationHistory>(`/admin/employees/${employeeId}/tipped_occupations`, input, { companyId }),
  end: (employeeId: number, occupationId: number, companyId: number, effectiveTo: string) =>
    api.patch<TippedOccupationHistory>(`/admin/employees/${employeeId}/tipped_occupations/${occupationId}`, { effective_to: effectiveTo }, { companyId }),
  remove: (employeeId: number, occupationId: number, companyId: number) =>
    api.delete<TippedOccupationHistory>(`/admin/employees/${employeeId}/tipped_occupations/${occupationId}`, { companyId }),
  bulkSet: (companyId: number, input: { tax_year: number; employee_ids: number[]; effective_from: string; occupation_code?: string; use_role_code?: boolean; overrides?: Record<number, string>; expected_role_codes?: Record<number, string> }) =>
    api.post<{ count: number; capped_count: number }>('/admin/year_end/tipped_occupations', input, { companyId }),
};
