import { ApiError } from '@/services/api';
import { trackedFetch } from '@/lib/tracked-fetch';
import type { W4Confirmation, W4Draft, W4DraftState, W4Entries, W4Step } from '@/employee/w4-contracts';

const API_BASE = (import.meta.env.VITE_API_URL || '/api/v1').replace(/\/+$/, '');

/** What a W-2 employee's emailed W-4 link shows once its code is verified. */
export interface PublicW4Request {
  company_name: string;
  demo_company: boolean;
  paper_alternative_notice: string;
}

export interface W4LinkReceipt {
  year: number;
  received_on: string;
  expected_pay_date: string | null;
  apply_by_pay_date: string | null;
  due_on: string;
}

type W4LinkCredential = { 'X-W4-Link-Session': string } | { 'X-W4-Session-Token': string };

async function publicRequest<T>(action: string, body: unknown, credential?: W4LinkCredential): Promise<T> {
  const response = await trackedFetch(`${API_BASE}/public/w4_invites/${action}`, {
    method: 'POST',
    cache: 'no-store',
    referrerPolicy: 'no-referrer',
    headers: { 'Content-Type': 'application/json', Accept: 'application/json', ...credential },
    body: JSON.stringify(body),
  });
  const payload = await response.json().catch(() => null) as Record<string, unknown> | null;
  if (!response.ok) {
    const message = typeof payload?.error === 'string' ? payload.error : 'The request could not be completed.';
    throw new ApiError(message, response.status, undefined, payload ?? undefined);
  }
  return payload as T;
}

const session = (token: string): W4LinkCredential => ({ 'X-W4-Session-Token': token });
const linkSession = (token: string): W4LinkCredential => ({ 'X-W4-Link-Session': token });

// The same order as the W-9 link: the emailed token is sent once, by
// `exchange`, in the body. Its link session sends and checks the code, and the
// code's session fills in and signs the form.
export const publicW4Api = {
  exchange: (token: string) =>
    publicRequest<{ data: { state: 'ready'; link_session: string } }>('exchange', { token }),
  sendOtp: (link: string) =>
    publicRequest<{ data: { state: 'code_sent' } }>('send_otp', {}, linkSession(link)),
  verifyOtp: (link: string, code: string) =>
    publicRequest<{ data: { session_token: string; verified_at: string; session_expires_at: string; request: PublicW4Request } }>(
      'verify_otp', { code }, linkSession(link),
    ),
  notMeantForMe: (link: string) =>
    publicRequest<{ data: { state: 'stopped' } }>('not_meant_for_me', {}, linkSession(link)),
  draft: (token: string) => publicRequest<{ data: W4DraftState }>('draft', {}, session(token)),
  saveStep: (token: string, body: {
    step: W4Step; year: number; draft_id?: string; w4_entries: W4Entries; ssn?: string; payload_sha256?: string;
  }) => publicRequest<{ data: W4Draft }>('save_step', body, session(token)),
  confirm: (token: string, body: { draft_id: string; payload_sha256: string }) =>
    publicRequest<{ data: W4Confirmation }>('confirm', body, session(token)),
  sign: (token: string, body: {
    draft_id: string; w4_entries: W4Entries; payload_sha256: string; ceremony_version_id: string; ceremony_digest: string; typed_name: string;
  }) => publicRequest<{ data: W4LinkReceipt }>('sign', body, session(token)),
};

export function w4LinkErrorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError)) return undefined;
  const code = (error.data as { code?: unknown } | undefined)?.code;
  return typeof code === 'string' ? code : undefined;
}
