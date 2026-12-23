import api from '@/services/api';

/**
 * Onboarding slice 2 (spec v5 §3.1, §8.2–§8.4): pre-engagement contractors,
 * W-9 requests and Engage. Every route answers 404 while the company's
 * hr.form_requests gate is off, except permissions, which answers
 * available: false; callers treat either as "not available".
 */
export type OnboardingAudience = 'staff' | 'client';

export type OnboardingAction =
  | 'add_contractor'
  | 'close_intake'
  | 'cancel_request'
  | 'request_w9_first'
  | 'engage'
  | 'quarantine';

export type OnboardingPermissions = Record<OnboardingAction, boolean>;

export const NO_ONBOARDING_PERMISSIONS: OnboardingPermissions = {
  add_contractor: false,
  close_intake: false,
  cancel_request: false,
  request_w9_first: false,
  engage: false,
  quarantine: false,
};

export interface OnboardingFormRequestRow {
  id: number;
  employee_id: number;
  form_kind: 'w4' | 'w9';
  channel: 'w9_link' | 'app_email' | 'app_code' | 'paper';
  status: 'open' | 'closed' | 'cancelled' | 'superseded';
  close_reason: 'signed' | 'paper_received' | null;
  cancel_reason: 'sender_cancelled' | 'intake_closed' | 'deactivated' | 'terminated' | 'reclassified' | null;
  requested_at: string;
  requested_by_id: number;
  due_on: string | null;
  closed_at: string | null;
  employee_w9_invite_id: number | null;
}

/** On the contractor W-9 overview only while the gate is on, and on its own route for when digital W-9 is off. */
export interface ContractorOnboardingState {
  permissions: OnboardingPermissions;
  w9_intake: { pending: true; closed_at: string | null; w9_applied: boolean } | null;
  open_request: OnboardingFormRequestRow | null;
  quarantined_at: string | null;
}

export interface W9IntakeContractor {
  id: number;
  first_name: string;
  last_name: string;
  business_name: string | null;
  contractor_type: 'individual' | 'business';
  email: string | null;
  w9_intake_pending: boolean;
  w9_intake_closed_at: string | null;
  status: string;
}

export interface NewContractorInput {
  first_name: string;
  middle_name?: string;
  last_name: string;
  contractor_type: 'individual' | 'business';
  business_name?: string;
  email: string;
}

export interface EngageInput {
  hire_date: string;
  contractor_pay_type: 'flat_fee' | 'hourly';
  pay_rate: string;
  pay_frequency: string;
  /** Only without an applied W-9: the TIN, its type, and why there's no W-9. */
  tin?: string;
  tin_type?: 'ssn' | 'itin' | 'ein';
  override_reason?: string;
  address_line1?: string;
  address_line2?: string;
  city?: string;
  state?: string;
  zip?: string;
}

function root(audience: OnboardingAudience): string {
  return audience === 'client' ? '/client' : '/admin';
}

export const onboardingApi = {
  permissions: (companyId: number, audience: OnboardingAudience, signal?: AbortSignal) =>
    api.get<{ data: OnboardingPermissions; available?: boolean }>(`${root(audience)}/onboarding_permissions`, undefined, { companyId, signal }),
  addContractor: (companyId: number, audience: OnboardingAudience, input: NewContractorInput) =>
    api.post<{ data: W9IntakeContractor }>(`${root(audience)}/w9_intake_contractors`, input, { companyId }),
  state: (companyId: number, audience: OnboardingAudience, employeeId: number, signal?: AbortSignal) =>
    api.get<{ data: ContractorOnboardingState }>(`${root(audience)}/employees/${employeeId}/w9_intake`, undefined, { companyId, signal }),
  engage: (companyId: number, audience: OnboardingAudience, employeeId: number, input: EngageInput) =>
    api.post<{ data: W9IntakeContractor & { w9_applied: boolean } }>(
      `${root(audience)}/employees/${employeeId}/w9_intake/engage`, input, { companyId },
    ),
  closeIntake: (companyId: number, audience: OnboardingAudience, employeeId: number) =>
    api.post<{ data: W9IntakeContractor }>(`${root(audience)}/employees/${employeeId}/w9_intake/close`, {}, { companyId }),
  requestW9First: (
    companyId: number,
    audience: OnboardingAudience,
    employeeId: number,
    input: { contractor_type: 'individual' | 'business'; business_name?: string },
  ) =>
    api.post<{ data: W9IntakeContractor }>(`${root(audience)}/employees/${employeeId}/request_w9_first`, input, { companyId }),
  requests: (companyId: number, audience: OnboardingAudience, employeeId: number, signal?: AbortSignal) =>
    api.get<{ data: OnboardingFormRequestRow[] }>(
      `${root(audience)}/employees/${employeeId}/onboarding_form_requests`, undefined, { companyId, signal },
    ),
  cancelRequest: (companyId: number, audience: OnboardingAudience, requestId: number) =>
    api.post<{ data: OnboardingFormRequestRow }>(`${root(audience)}/onboarding_form_requests/${requestId}/cancel`, {}, { companyId }),
};

/** Permissions, or null when the gate is off (available: false) or the call fails. */
export async function loadOnboardingPermissions(
  companyId: number,
  audience: OnboardingAudience,
  signal?: AbortSignal,
): Promise<OnboardingPermissions | null> {
  try {
    const { data, available } = await onboardingApi.permissions(companyId, audience, signal);
    if (available === false) return null;
    return { ...NO_ONBOARDING_PERMISSIONS, ...data };
  } catch {
    return null;
  }
}
