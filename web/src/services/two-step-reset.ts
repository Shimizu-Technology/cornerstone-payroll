import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';

export type IdentityCheckMethod = 'phone_call_on_file' | 'in_person';

export interface TwoStepResetRequest {
  identity_verified: true;
  identity_check_method: IdentityCheckMethod;
  sign_out: boolean;
  /** Names one reset; sending it again finishes that reset instead of starting another. */
  operation_id: string;
}

export type TwoStepFactor = 'text_codes' | 'authenticator_app' | 'backup_codes' | 'passkeys';

/** What Clerk's read-back after the reset showed for one kind of factor. */
export type TwoStepFactorStatus = 'removed' | 'still_present' | 'set_up_again' | 'not_set_up' | 'unverified';

export interface TwoStepResetResult {
  operation_id: string;
  outcome: 'completed' | 'incomplete';
  factors: Record<TwoStepFactor, TwoStepFactorStatus>;
  sessions: 'signed_out' | 'kept' | 'failed';
  passkeys_removed: number;
  sessions_revoked: number;
  resumed: boolean;
  /** retry: send the same operation again. new_reset: only a new reset can finish it. */
  next_step: 'retry' | 'new_reset' | null;
}

/** The reset as a raw request, for useStepUpRequest to retry after Clerk's second-factor prompt. */
export function sendTwoStepReset(token: string, userId: number, body: TwoStepResetRequest): Promise<Response> {
  return sendPayrollApprovalRequest(token, null, `/admin/users/${userId}/reset_two_step`, 'POST', body);
}
