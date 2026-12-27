import { apiClient } from '@/services/api';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';

/** One worker's W-4 (W-2 employees) or W-9 (contractors) on the forms tracker. Viewers get only the first six fields. */
export interface FormsTrackerRow {
  employee_id: number;
  name: string;
  form: 'w4' | 'w9';
  status: string;
  status_label: string;
  due_on: string | null;
  next_action?: string | null;
  /** The latest request's state, open or not: Sent Dec 3, Signed, ready to review, Paper received, Request cancelled… */
  request_line?: string | null;
  has_email?: boolean;
  masked_email?: string | null;
  app_state?: string;
  /** No email on file and no app login. */
  no_email?: boolean;
  /** A staff decision item. Withholding never changes because of it. */
  never_received?: boolean;
  /** The company asks everyone for a new form, and this one hasn't arrived since. */
  redo_needed?: boolean;
  /** Why this person can't be sent an emailed request now. */
  send_block?: string | null;
  open_request_on?: string | null;
  /** A request is out and still waiting on the worker (not answered, closed, or on file). */
  awaiting_worker?: boolean;
  /**
   * W-4 rows: where the latest request stands, for the "whose turn" line. Separate from awaiting_worker, which
   * drives the Open request count. Left out while a signed W-4 waits for review or an IRS letter set withholding.
   */
  w4_turn?: 'sending' | 'not_delivered' | 'not_emailed' | 'not_confirmed' | 'link' | 'app' | 'app_not_signed_up' | null;
  /** The signed W-4 or W-9 waiting for review, for the review screen. */
  review_id?: number | null;
  default_selected?: boolean;
  wording?: 'please_complete' | 'optional_update' | 'redo_requested' | 'exempt_renewal' | 'w9_required' | null;
  /** W-4 rows: how an invite would reach them now, an emailed one-time link or the employee app. */
  w4_route?: 'link' | 'app' | null;
  search?: { id: number; reason: string; recorded_at: string; recorded_by: string } | null;
}

export interface FormsBatch {
  id: number;
  /** Which form the batch sent: W-4 invites to employees, or W-9 links to contractors. */
  form_kind?: 'w4' | 'w9';
  status: 'running' | 'finished' | 'cancelled';
  started_at: string;
  finished_at: string | null;
  started_by: string;
  counts: { selected: number; excluded: number; sent: number; queued: number; skipped: number; failed: number; cancelled: number; revoked: number;
    // revoke_pending: invites a cancel is still closing (retried on its own).
    revoke_pending?: number; revoke_failed: number };
  excluded: Array<{ employee_id: number; name: string; reason: string }>;
  results: Array<{ employee_id: number; name: string; status: string; email_status?: string; message?: string }>;
}

export interface FormsTracker {
  company_id: number;
  rows: FormsTrackerRow[];
  counts: {
    w4: number; w9: number; missing: number; no_email: number; never_received: number; never_received_searched?: number; redo_needed: number; open_request: number;
    by_status: Record<string, number>;
  };
  setting: { redo_all: boolean; redo_all_since: string | null };
  batch: FormsBatch | null;
  /** The other form's latest batch (W-4 when `batch` is a W-9 batch, and the reverse), so its results stay on the page. */
  other_batch?: FormsBatch | null;
  app_enabled: boolean;
  online_w4_open: boolean;
  /** W-4 invites to workers not on the app go out as an emailed link they sign without a login. */
  w4_link_enabled?: boolean;
  w4_form_year: number | null;
  max_batch_size: number;
  daily_remaining?: number; // Not sent to viewers.
  /** Bulk W-9 sends left today (their own limit; single W-9s from a contractor's page aren't held to it). Not sent to viewers. */
  daily_remaining_w9?: number;
  /** Why W-9 invites can't go out now (digital W-9 off, wording not approved), or null. */
  w9_unavailable?: string | null;
  permissions: {
    view_only: boolean; can_send: boolean; can_record_search: boolean; can_change_setting: boolean; can_print_codes: boolean; staff: boolean;
    /** The W-4 and W-9 review screens open for this person (the server applies the screens' own checks). */
    can_review_w4?: boolean; can_review_w9?: boolean;
    /** May also send Form W-9 invites (a client manager, or staff with payroll operations). */
    can_send_w9?: boolean;
  };
}

export interface FormsBatchPreview {
  recipients: Array<{
    employee_id: number; name: string; masked_email: string; wording: FormsTrackerRow['wording']; status_label: string;
    /** W-4 only: an emailed one-time link, or an invite to the employee app. */
    route?: 'link' | 'app' | null;
  }>;
  excluded: Array<{ employee_id: number; name: string; reason: string }>;
  max_size: number;
  daily_remaining: number;
  online_open?: boolean;
  form_kind?: 'w4' | 'w9';
  /** W-9: the sender confirms these exact addresses, and the start sends this key back. */
  email_confirmation_required?: boolean;
  confirmation_key?: string;
}

/** The body that starts a batch. A W-9 batch also carries the sender's email confirmation and the preview's key. */
export interface StartFormsBatchBody {
  employee_ids: number[];
  request_key: string;
  form_kind?: 'w4' | 'w9';
  email_binding_confirmed?: boolean;
  confirmation_key?: string;
}

export type FormsAudience = 'admin' | 'client';

export function formsTrackerPath(audience: FormsAudience, companyId: number): string {
  return `/${audience}/forms_tracker/${companyId}`;
}

export function onboardingFormsApi(companyId: number, audience: FormsAudience) {
  const path = formsTrackerPath(audience, companyId);
  const options = { companyId };
  return {
    get: (signal?: AbortSignal) => apiClient.get<{ data: FormsTracker }>(path, undefined, { ...options, ...(signal ? { signal } : {}) }),
    preview: (employeeIds: number[]) => apiClient.post<{ data: FormsBatchPreview }>(`${path}/preview`, { employee_ids: employeeIds }, options),
    previewW9: (employeeIds: number[]) => apiClient.post<{ data: FormsBatchPreview }>(
      `${path}/preview`, { employee_ids: employeeIds, form_kind: 'w9' }, options,
    ),
    batch: (batchId: number, signal?: AbortSignal) => apiClient.get<{ data: FormsBatch }>(
      `${path}/batches/${batchId}`, undefined, { ...options, ...(signal ? { signal } : {}) },
    ),
    cancelBatch: (batchId: number) => apiClient.post<{ data: FormsBatch }>(`${path}/batches/${batchId}/cancel`, {}, options),
    sendW4Invite: (employeeId: number) => apiClient.post<{ data: { status: string; email_status: string; channel: string } }>(
      `${path}/employees/${employeeId}/w4_invite`, {}, options,
    ),
    recordSearch: (employeeId: number, formKind: 'w4' | 'w9', reason: string) => apiClient.post<{ data: unknown }>(
      `${path}/employees/${employeeId}/paper_search`, { form_kind: formKind, reason }, options,
    ),
    updateSetting: (redoAll: boolean) => apiClient.put<{ data: FormsTracker['setting'] }>(`${path}/settings`, { redo_all: redoAll }, options),
    blankForms: (form: 'w4' | 'w9', employeeIds: number[]) => apiClient.getBlobWithParams(`${path}/blank_forms`, {
      form, employee_ids: employeeIds.join(','),
    }, options),
  };
}

/** Starting a batch needs the sender's fresh second factor, so it's sent with a fresh token (useStepUpRequest). */
export function sendStartFormsBatch(
  token: string,
  companyId: number,
  audience: FormsAudience,
  body: StartFormsBatchBody,
): Promise<Response> {
  return sendPayrollApprovalRequest(token, companyId, `${formsTrackerPath(audience, companyId)}/batches`, 'POST', body);
}
