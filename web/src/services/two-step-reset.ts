import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';

export type IdentityCheckMethod = 'phone_call_on_file' | 'in_person';

export interface TwoStepResetRequest {
  identity_verified: true;
  identity_check_method: IdentityCheckMethod;
  sign_out: boolean;
}

export type TwoStepResetStep = 'removed' | 'not_set_up' | 'signed_out' | 'kept' | 'failed';

export interface TwoStepResetResult {
  outcome: 'completed' | 'incomplete';
  steps: { second_factors?: TwoStepResetStep; passkeys?: TwoStepResetStep; sessions?: TwoStepResetStep };
  passkeys_removed: number;
  sessions_revoked: number;
}

/** The reset as a raw request, for useStepUpRequest to retry after Clerk's second-factor prompt. */
export function sendTwoStepReset(token: string, userId: number, body: TwoStepResetRequest): Promise<Response> {
  return sendPayrollApprovalRequest(token, null, `/admin/users/${userId}/reset_two_step`, 'POST', body);
}
