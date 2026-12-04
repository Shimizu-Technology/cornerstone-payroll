import api, { ApiError, getApiBaseUrl } from '@/services/api';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import type { W4Copy, W4Entries, W4Review, W4Step } from '@/employee/w4-contracts';

export interface AssistedW4IdTypeOption {
  value: string;
  label: string;
}

export interface AssistedW4Eligibility {
  eligible: boolean;
  reasons: string[];
  ssn_on_file: boolean;
  second_reviewer_available: boolean;
  ceremony_available: boolean;
  has_open_session: boolean;
  offered_years: number[];
  id_types: AssistedW4IdTypeOption[];
  client_w4_pdf_access_enabled: boolean;
}

export interface AssistedW4LaunchPayload {
  form_year: number;
  assisted_id_type: string;
  attestation_confirmed: boolean;
}

export interface AssistedW4LaunchResult {
  launch_grant: string;
  launch_grant_expires_at: string;
  form_year: number;
  employee_name: string;
  company_name: string;
  facilitator_name: string;
  assisted_id_type: string;
  assisted_id_type_label: string;
}

export interface AssistedW4RedeemedSession {
  session_token: string;
  company_name: string;
  legal_name: string;
  ssn_on_file: boolean;
  facilitator_name: string;
  assisted_id_type: string;
  assisted_id_type_label: string;
  identity_note: string;
  assisted_notice: string;
  form_year: number;
  edition: { year: number; source_url: string; text: W4Copy };
  suggested_entries: W4Entries;
  ack_expires_at?: string;
  idle_expires_at: string;
  expires_at: string;
}

export interface AssistedW4AckResult {
  acknowledged_at: string;
  idle_expires_at: string;
  expires_at: string;
}

export interface AssistedW4StepResult {
  step: W4Step;
  year: number;
  entries: W4Entries;
  steps: W4Step[];
  ssn_verified: boolean;
  ssn_last4: string | null;
  idle_expires_at: string;
  expires_at: string;
  review?: W4Review;
  ceremony?: { id: string; digest: string; text: string };
  legal_name?: string;
  identity_note?: string;
  assisted_notice?: string;
}

export interface AssistedW4Receipt {
  received_on: string;
  facilitator_name: string;
  expected_pay_date: string | null;
  apply_by_pay_date: string | null;
  due_on: string;
}

export interface AssistedW4CopyItem {
  id: number;
  copy_kind?: 'electronic' | 'paper';
  signature_id?: number | null;
  election_id?: number | null;
  form_year: number;
  received_on: string;
  signing_mode: 'self_service' | 'assisted_in_person' | 'paper';
  status: string;
}

export interface AssistedW4CopiesResponse {
  copies: AssistedW4CopyItem[];
  id_types: AssistedW4IdTypeOption[];
}

export type AssistedW4Audience = 'admin' | 'client';

const ASSISTED_W4_PATH = '/assisted-w4';
const HANDOFF_FRAGMENT = '#handoff=';
const SAME_ORIGIN_API = '/api/v1';

export function assistedW4HandoffPath(grant: string): string {
  return `${ASSISTED_W4_PATH}${HANDOFF_FRAGMENT}${encodeURIComponent(grant)}`;
}

export function takePendingLaunchGrant(): string | null {
  const { pathname, hash } = window.location;
  if (pathname.replace(/\/$/, '') !== ASSISTED_W4_PATH || !hash.startsWith(HANDOFF_FRAGMENT)) return null;

  // Carry only the handle in the fragment. It is never sent on navigation,
  // and it cannot redeem without the matching host-only HttpOnly cookie.
  window.history.replaceState(window.history.state, '', ASSISTED_W4_PATH);
  const grant = hash.slice(HANDOFF_FRAGMENT.length);
  return /^[A-Za-z0-9_-]{43}$/.test(grant) ? grant : null;
}

/**
 * Full-document transition helper used when entering or leaving `/assisted-w4`
 * so analytics and auth runtime state always start fresh in both directions.
 */
export const assistedW4Navigation = {
  assign: (path: string): void => {
    window.location.assign(path);
  },
  replace: (path: string): void => {
    window.location.replace(path);
  },
};

export class AssistedW4Error extends Error {
  readonly code: string;
  readonly status: number;

  constructor(code: string, message: string, status: number) {
    super(message);
    this.name = 'AssistedW4Error';
    this.code = code;
    this.status = status;
  }
}

function basePath(audience: AssistedW4Audience, employeeId: number): string {
  return audience === 'admin'
    ? `/admin/employees/${employeeId}/w4_assisted_sessions`
    : `/client/employees/${employeeId}/w4_assisted_sessions`;
}

async function assistedRequest<T>(
  path: string,
  options: {
    method?: 'POST' | 'PATCH';
    headers: Record<string, string>;
    body?: Record<string, unknown>;
    keepalive?: boolean;
    signal?: AbortSignal;
    sameOrigin?: boolean;
    credentials?: 'same-origin';
  },
): Promise<T> {
  // The staff origin keeps the handoff cookie first-party and lets exit
  // cleanup issue keepalive requests without a CORS preflight.
  const baseUrl = options.sameOrigin ? SAME_ORIGIN_API : getApiBaseUrl();
  const response = await fetch(`${baseUrl}${path}`, {
    method: options.method ?? 'POST',
    credentials: options.credentials ?? 'omit',
    cache: 'no-store',
    redirect: 'error',
    keepalive: options.keepalive,
    signal: options.signal,
    headers: {
      Accept: 'application/json',
      ...(options.body ? { 'Content-Type': 'application/json' } : {}),
      ...options.headers,
    },
    ...(options.body ? { body: JSON.stringify(options.body) } : {}),
  });

  if (response.status === 204) {
    return undefined as T;
  }

  const parsed = await response.json().catch(() => null) as {
    data?: T;
    error?: string;
    code?: string;
  } | null;

  if (!response.ok) {
    throw new AssistedW4Error(
      parsed?.code || `http_${response.status}`,
      parsed?.error || 'Could not complete this step.',
      response.status,
    );
  }

  if (parsed === null) {
    throw new AssistedW4Error(
      'invalid_response',
      'Could not read the server response. Ask your manager to start a new session.',
      response.status,
    );
  }

  return (parsed?.data ?? parsed) as T;
}

/**
 * Browser-side confirmation that the manager's Clerk session is gone before
 * handing off to the isolated employee screen. The server also revokes and
 * reads back the bound Clerk session during grant redemption.
 */
export async function verifyManagerSignedOut(): Promise<boolean> {
  const clerkWindow = window as unknown as {
    Clerk?: { session?: unknown; user?: unknown };
  };
  if (clerkWindow.Clerk?.session || clerkWindow.Clerk?.user) {
    return false;
  }

  // Confirm an unauthenticated probe to /auth/me does NOT authenticate as the
  // facilitator (catches cookie-backed sessions or stuck Clerk auth state).
  try {
    const probe = await fetch(`${getApiBaseUrl()}/auth/me`, {
      method: 'GET',
      credentials: 'include',
      cache: 'no-store',
      headers: { Accept: 'application/json' },
    });
    return probe.status === 401 || probe.status === 403;
  } catch {
    return false;
  }
}

export const w4AssistedApi = {
  eligibility: (audience: AssistedW4Audience, companyId: number, employeeId: number, signal?: AbortSignal) =>
    api.get<{ data: AssistedW4Eligibility }>(
      `${basePath(audience, employeeId)}/eligibility`,
      undefined,
      { companyId, signal },
    ),

  launchWithToken: (
    token: string,
    audience: AssistedW4Audience,
    companyId: number,
    employeeId: number,
    payload: AssistedW4LaunchPayload,
  ) => sendPayrollApprovalRequest(
    token,
    companyId,
    basePath(audience, employeeId),
    'POST',
    payload,
    SAME_ORIGIN_API,
  ),

  copies: (audience: AssistedW4Audience, companyId: number, employeeId: number, signal?: AbortSignal) =>
    api.get<{ data: AssistedW4CopiesResponse }>(
      `${basePath(audience, employeeId)}/copies`,
      undefined,
      { companyId, signal },
    ),

  issueInPersonCopy: async (
    audience: AssistedW4Audience,
    companyId: number,
    employeeId: number,
    payload: { signature_id?: number; election_id?: number; assisted_id_type: string; id_checked_confirmed: boolean },
  ): Promise<{ blob: Blob; filename: string | null }> => {
    const response = await api.postBlob(
      `${basePath(audience, employeeId)}/in_person_copy`,
      payload,
      { companyId },
    );
    return { blob: response.blob, filename: response.filename ?? null };
  },

  abortGrant: (grant: string, reason: 'signout_failed' | 'cancelled' = 'signout_failed') =>
    assistedRequest<void>('/assisted_w4/sessions/abort', {
      headers: { 'X-Assisted-W4-Grant': grant },
      body: { reason },
      keepalive: true,
      sameOrigin: true,
      credentials: 'same-origin',
    }),

  redeemGrant: (grant: string, signal?: AbortSignal) =>
    assistedRequest<AssistedW4RedeemedSession>('/assisted_w4/sessions/redeem', {
      headers: { 'X-Assisted-W4-Grant': grant },
      signal,
      sameOrigin: true,
      credentials: 'same-origin',
    }),

  acknowledgeSession: (sessionToken: string, signal?: AbortSignal) =>
    assistedRequest<AssistedW4AckResult>('/assisted_w4/sessions/ack', {
      headers: { 'X-Assisted-W4-Session': sessionToken },
      signal,
    }),

  saveStep: (
    sessionToken: string,
    payload: { step: W4Step; w4_entries: W4Entries; ssn?: string },
    signal?: AbortSignal,
  ) => assistedRequest<AssistedW4StepResult>('/assisted_w4/sessions/step', {
    method: 'PATCH',
    headers: { 'X-Assisted-W4-Session': sessionToken },
    body: payload,
    signal,
  }),

  sign: (
    sessionToken: string,
    payload: {
      w4_entries: W4Entries;
      payload_sha256: string;
      ceremony_version_id: string;
      ceremony_digest: string;
      typed_name: string;
    },
    signal?: AbortSignal,
  ) => assistedRequest<AssistedW4Receipt>('/assisted_w4/sessions/sign', {
    headers: { 'X-Assisted-W4-Session': sessionToken },
    body: payload,
    signal,
  }),

  cancelSession: (sessionToken: string, options?: { keepalive?: boolean }) =>
    assistedRequest<void>('/assisted_w4/sessions/cancel', {
      headers: { 'X-Assisted-W4-Session': sessionToken },
      keepalive: options?.keepalive,
      sameOrigin: true,
    }),
};

export function isClientW4PdfAccessDenied(error: unknown): boolean {
  if (!(error instanceof ApiError) || error.status !== 403) return false;
  const data = error.data as { code?: string } | undefined;
  return data?.code === 'client_w4_pdf_access_disabled';
}
