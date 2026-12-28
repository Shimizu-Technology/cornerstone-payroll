import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import { apiClient } from '@/services/api';
import type { EmployeeAgreements } from '@/services/employee-app-status-api';

export type EmployeeAppStatus = 'not_invited' | 'invited' | 'active' | 'locked' | 'former' | 'revoked';
export type InviteDelivery = 'email' | 'code';
export type EmailStatus = 'sent' | 'captured' | 'skipped' | 'failed';
/**
 * Replace phone login, sent with a fresh token so the staff member's own
 * second factor can be asked for first (useOptionalStepUpRequest).
 */
export function sendReplacePhoneLogin(
  token: string,
  companyId: number,
  employeeId: number,
  body: { access_id: number | null; reason: string; identity_check_method: 'in_person' },
): Promise<Response> {
  return sendPayrollApprovalRequest(token, companyId, `/admin/employees/${employeeId}/employee_app/replace_phone_login`, 'POST', body);
}

export type EmployeeAppOperation = 'invite' | 'resend' | 'unlock' | 'revoke' | 'reset_sign_up' | 'replace_phone_login';

interface EmployeeName {
  id: number;
  name: string;
}

export interface EmployeeAppAccess extends EmployeeName {
  email: string | null;
  status: EmployeeAppStatus;
  enabled: boolean;
  can_manage_invites: boolean;
  staff_actions: boolean;
  /** Printed sign-up codes are for Cornerstone staff only; clients invite by email. */
  can_print_codes?: boolean;
  /** Staff and client managers unlock sign-ups and turn off access. Older responses omit these. */
  can_unlock?: boolean;
  can_revoke?: boolean;
  /** Their own app login would be turned off, so only Cornerstone can invite them again. */
  reinvite_needs_staff?: boolean;
  access_id: number | null;
  activated_at?: string | null;
  invited_by_name?: string | null;
  former_access_until: string | null;
  invite_expires_at: string | null;
  invite_delivery: InviteDelivery | null;
  /** How the link's login signs in; a phone login shows only its last 4 digits. */
  sign_in_method?: 'email' | 'phone' | null;
  sign_in_phone_last4?: string | null;
  /** Organization admins only (the people who can reset two-step sign-in). */
  can_replace_phone_login?: boolean;
  locked_until: string | null;
  reset_pending: boolean;
  can_invite: boolean;
  /** Terms, paperless answers and app use; older API responses may omit it. */
  agreements?: EmployeeAgreements;
}

export interface PrintedInvite {
  name: string;
  code: string;
  url: string;
  expires_at: string;
  /** The company lets employees sign up with a phone number instead of an email. */
  phone_sign_in?: boolean;
  /** What sign-up asks for: a business's EIN, or date of birth and SSN last 4. Older responses omit it. */
  identity_check?: 'ein' | 'dob_ssn';
}

export interface InviteOutcome {
  email_status?: EmailStatus;
  print?: PrintedInvite;
}

export interface WaveOutcome extends InviteOutcome {
  id: number;
  error?: string;
}

export type RolloutCount = 'ready_to_invite' | 'needs_info' | 'invited' | 'active' | 'needs_contact_details' | 'locked' | 'former';

/** Where one active employee is with the app (EmployeeAppRollout#person). */
export type PersonState = 'set_up' | 'invited' | 'not_invited' | 'needs_info' | 'missing_email' | 'locked' | 'turned_off';
export type EmailProblem = 'missing' | 'invalid' | 'shared_inbox' | 'placeholder' | 'placeholder_pattern' | 'shared_with_coworker';

export interface RolloutPerson extends EmployeeName {
  email: string | null;
  contact_revision: string | null;
  state: PersonState;
  access_id: number | null;
  email_problem: EmailProblem | null;
  /** needs_info: why an invite would be refused (the same rule the invite uses). Older responses omit it. */
  needs_info_reason?: string | null;
  email_review_required: boolean;
  invite_expires_at: string | null;
  invite_expired: boolean;
  invite_delivery: InviteDelivery | null;
  reset_pending: boolean;
  can_invite: boolean;
  can_resend: boolean;
  needs_attention: boolean;
  /** A client manager's own record: Cornerstone reviews changes to it. */
  own_record: boolean;
}

export type InviteOutcomeCode = EmailStatus | 'error' | 'already_sent';

/** A group of email invites or resends sent in the background (EmployeeAppInviteBatch). */
export interface InviteBatch {
  id: number;
  operation: 'invite' | 'resend';
  state: 'running' | 'finished' | 'stopped';
  total: number;
  done: number;
  sent: number;
  problems: number;
  /** Skipped because a new invite had just gone out. Older responses omit it. */
  already_sent?: number;
  started_at: string;
  finished_at: string | null;
  started_by: string | null;
  results: { id: number; name: string; outcome: InviteOutcomeCode; message?: string }[];
}

export interface EmployeeAppRollout {
  enabled: boolean;
  can_manage_invites: boolean;
  can_print_codes?: boolean;
  /** Printed codes per wave; email invites have no wave limit. */
  max_wave_size: number;
  /** Older API responses may omit the fields below. */
  people?: RolloutPerson[];
  invite_batch?: InviteBatch | null;
  counts: Record<RolloutCount, number>;
  candidates: (EmployeeName & { email: string | null; email_ready: boolean; email_review_required: boolean })[];
  todo: {
    locked: (EmployeeName & { locked_until: string })[];
    needs_contact_details: EmployeeName[];
    expiring: (EmployeeName & { invite_expires_at: string; expired: boolean })[];
    reset_pending: EmployeeName[];
    cleanup: EmployeeName[];
  };
  lock_alert: string | null;
}

export function employeeAppRolloutApi(companyId: number, audience: 'admin' | 'client') {
  const path = `/${audience}/employee_app_rollout/${companyId}`;
  const employeePath = (employeeId: number) => `/${audience}/employees/${employeeId}/employee_app`;
  const options = { companyId };
  return {
    get: () => apiClient.get<{ data: EmployeeAppRollout }>(path, undefined, options),
    employee: (employeeId: number) => apiClient.get<{ data: EmployeeAppAccess }>(employeePath(employeeId), undefined, options),
    change: (employeeId: number, operation: EmployeeAppOperation, payload: {
      access_id: number | null;
      delivery?: InviteDelivery;
      reason?: string;
      confirm_same_person_email?: boolean;
      /** Replace phone login: only an in-person check counts. */
      identity_check_method?: 'in_person';
    }) => apiClient.post<{ data: EmployeeAppAccess } & InviteOutcome>(`${employeePath(employeeId)}/${operation}`, payload, options),
    inviteWave: (employeeIds: number[], delivery: InviteDelivery) => apiClient.post<{ data: WaveOutcome[] }>(
      `${path}/invite`, { employee_ids: employeeIds, delivery }, options,
    ),
    // The same request key returns the group it already started, so a
    // repeated click or a retry never sends twice.
    startGroup: (operation: InviteBatch['operation'], employeeIds: number[], requestKey: string) => apiClient.post<{ data: InviteBatch }>(
      `${path}/${operation}`, { employee_ids: employeeIds, delivery: 'email', request_key: requestKey }, options,
    ),
    group: (batchId: number, signal?: AbortSignal) => apiClient.get<{ data: InviteBatch }>(
      `${path}/batches/${batchId}`, undefined, { ...options, ...(signal ? { signal } : {}) },
    ),
  };
}

export function newRequestKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export const employeeAppOff = "The employee app isn't turned on for this company yet.";

export const inviteEmailMessages: Record<EmailStatus, string> = {
  sent: 'Invite email sent.',
  captured: 'Invite saved in the test outbox.',
  skipped: 'Invite created. No email was sent. Resend it from the employee record when email is available.',
  failed: 'Invite created, but the email could not be sent. Resend it from the employee record.',
};

/** The group can't be followed any more (too old, or no longer allowed): asking again won't help. */
export function groupGone(error: unknown): boolean {
  const status = (error as { status?: number } | null)?.status;
  return status === 403 || status === 404;
}

export function inviteOutcomeMessage(row: InviteBatch['results'][number]): string {
  if (row.message) return row.message;
  if (row.outcome === 'error' || row.outcome === 'already_sent') return 'Check this person’s app status.';
  return inviteEmailMessages[row.outcome];
}

export function formatEmployeeAppDate(value: string, includeTime = false): string {
  // Date-only values represent a calendar day. Timestamps use Guam time.
  const dateOnly = /^\d{4}-\d{2}-\d{2}$/.test(value);
  return new Date(value).toLocaleString('en-US', {
    timeZone: dateOnly ? 'UTC' : 'Pacific/Guam',
    dateStyle: 'medium',
    ...(!dateOnly && includeTime ? { timeStyle: 'short' } : {}),
  });
}
