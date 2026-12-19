import { apiClient } from '@/services/api';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';

export type IdentityCheckMethod = 'phone_call_on_file' | 'in_person';

export type TwoStepFactor = 'text_codes' | 'phone_numbers' | 'authenticator_app' | 'backup_codes' | 'passkeys';

/** unknown: Clerk's answer was missing or malformed. Never read as not set up. */
export type TwoStepFactorState = 'set_up' | 'not_set_up' | 'unknown';

export interface LiveSession {
  id: string;
  status: string | null;
  last_active_at: string | null;
}

/** The person's live setup, read from Clerk when the dialog opens and on Check again. */
export interface TwoStepSetup {
  factors: Record<TwoStepFactor, { state: TwoStepFactorState; count?: number }>;
  /** partial: Clerk listed more sessions than Payroll reads in one pass. */
  sessions: { state: 'known' | 'partial' | 'unknown'; items: LiveSession[] };
  /** Names exactly what was shown; a reset runs only while Clerk still shows it. Null when part couldn't be read. */
  setup_token: string | null;
  read_at: string;
}

export interface TwoStepResetRequest {
  identity_verified: true;
  identity_check_method: IdentityCheckMethod;
  sign_out: boolean;
  setup_token: string;
  /** Ties this reset's audit events together. A new reset always gets a new one. */
  operation_id: string;
}

/** What Clerk's read after the reset showed for one kind of factor. */
export type TwoStepFactorResult = 'removed' | 'still_present' | 'not_set_up' | 'unknown';

export interface SessionResult extends LiveSession {
  result: 'ended' | 'still_live' | 'unknown';
}

export interface SignOutResult {
  /** failed: Clerk couldn't list the sessions, so none was tried. kept: not asked for. */
  status: 'signed_out' | 'incomplete' | 'unknown' | 'failed' | 'kept';
  sessions: SessionResult[];
}

export interface TwoStepActionResult {
  operation_id: string;
  action: 'reset' | 'sign_out';
  outcome: 'completed' | 'incomplete';
  /** Null for Sign them out everywhere on its own. */
  factors: Record<TwoStepFactor, TwoStepFactorResult> | null;
  phone_numbers_removed?: number;
  passkeys_removed: number;
  sign_out: SignOutResult;
}

export interface PhoneNumberLookupMatch {
  in_payroll: boolean;
  outside_scope: boolean;
  id?: number;
  name?: string | null;
  email?: string | null;
  role?: string;
  active?: boolean;
  can_reset_two_step?: boolean;
  reserved_for_second_factor?: boolean;
}

export interface PhoneNumberLookupResult {
  phone_number: string;
  matches: PhoneNumberLookupMatch[];
}

export function lookupPhoneNumber(phoneNumber: string): Promise<{ data: PhoneNumberLookupResult }> {
  return apiClient.post<{ data: PhoneNumberLookupResult }>('/admin/users/lookup_phone_number', {
    phone_number: phoneNumber,
  });
}

export function fetchTwoStepSetup(userId: number): Promise<{ data: TwoStepSetup }> {
  return apiClient.get<{ data: TwoStepSetup }>(`/admin/users/${userId}/two_step_setup`);
}

/** The reset as a raw request, for useStepUpRequest to retry after Clerk's second-factor prompt. */
export function sendTwoStepReset(token: string, userId: number, body: TwoStepResetRequest): Promise<Response> {
  return sendPayrollApprovalRequest(token, null, `/admin/users/${userId}/reset_two_step`, 'POST', body);
}

/** Ends every active and pending session. Always safe to send again. */
export function sendSignOutEverywhere(token: string, userId: number, body: { operation_id: string }): Promise<Response> {
  return sendPayrollApprovalRequest(token, null, `/admin/users/${userId}/sign_out_everywhere`, 'POST', body);
}
