import api, { ApiError } from '@/services/api';
import type { FormReviewAudience, FormReviewPermissions } from '@/services/w4-reviews';
import type { ContractorOnboardingState } from '@/services/onboarding-requests';
import { trackedFetch } from '@/lib/tracked-fetch';

const API_BASE = (import.meta.env.VITE_API_URL || '/api/v1').replace(/\/+$/, '');

export type W9TaxClassification =
  | 'individual_sole_proprietor'
  | 'c_corporation'
  | 's_corporation'
  | 'partnership'
  | 'trust_estate'
  | 'llc'
  | 'other';

export type W9TinType = 'ssn' | 'ein' | 'itin' | 'applied_for';

export interface W9Ceremony {
  id: number;
  version: string;
  form_revision: string;
  certification_text: string;
  program_notice: string;
  digest: string;
  status: 'draft' | 'approved';
}

/** What the emailed code unlocks. Nothing here is returned before it. */
export interface PublicW9Request {
  company_name: string;
  demo_company: boolean;
  form_revision: string;
  form_label: string;
  official_form_url: string;
  paper_alternative_notice: string;
  ceremony: W9Ceremony;
}

export interface W9EntryInput {
  line1_name: string;
  line2_business_name?: string;
  line3a_tax_classification: W9TaxClassification;
  line3a_llc_tax_code?: 'C' | 'S' | 'P' | '';
  line3a_other_description?: string;
  line3b_foreign_partners: boolean;
  line4_exempt_payee_code?: string;
  line4_fatca_exemption_code?: string;
  line5_address: string;
  line6_city: string;
  line6_state: string;
  line6_zip: string;
  line7_account_numbers?: string;
  tin_type: W9TinType;
  tin?: string;
  backup_withholding_item2_struck: boolean;
  us_person_certified?: boolean;
}

export interface W9PreviewData {
  canonical_payload: Record<string, unknown>;
  preview_token: string;
  payload_sha256: string;
  masked_tin: string | null;
  ceremony: W9Ceremony;
}

export interface W9SignReceipt {
  submission_id: number;
  received_on: string;
  tin_type: W9TinType;
  masked_tin: string | null;
  backup_withholding_item2_struck: boolean;
  applied_for: boolean;
  status: string;
}

export type W9InviteDeliveryStatus =
  | 'unknown'
  | 'sent'
  | 'captured'
  | 'skipped'
  | 'failed'
  | 'delivered'
  | 'delayed'
  | 'bounced'
  | 'complained';

export interface W9InviteSummary {
  id: number;
  status: 'pending' | 'completed' | 'revoked' | 'expired';
  masked_email: string;
  email_binding_confirmed_at: string;
  expires_at: string;
  completed_at: string | null;
  access_events_count: number;
  revoke_reason: string | null;
  created_at: string;
  delivery_status?: W9InviteDeliveryStatus;
  delivery_status_at?: string | null;
  bounce_type?: string | null;
  blocks_current_email?: boolean;
  /** Set on a demo company's send. The one-time link is only in the email. */
  demo?: boolean;
}

export interface W9SubmissionSummary {
  id: number;
  source: 'contractor_esigned' | 'paper_upload';
  form_revision: string;
  received_on: string;
  tin_type: W9TinType | null;
  masked_tin: string | null;
  backup_withholding_item2_struck: boolean;
  applied_for: boolean;
  signed_form_upload_id: number | null;
  original_filename: string | null;
  review_request_id: number | null;
  review_status: W9ReviewRow['status'] | null;
  tin_follow_up_due_on: string | null;
  created_at: string;
}

export interface ContractorW9Overview {
  employee_id: number;
  w9_on_file: boolean;
  recipient_email_default: string | null;
  delivery_blocked?: boolean;
  delivery_blocked_status?: 'bounced' | 'complained' | null;
  delivery_blocked_at?: string | null;
  paper_uploads_enabled: boolean;
  can_invite: boolean;
  ceremony_gate_blocked: boolean;
  can_upload_paper: boolean;
  can_download_paper: boolean;
  /** Set during a support session (View As or Sign in as): why sending and uploading are hidden. */
  read_only_reason?: string | null;
  paper_retention_notice: string;
  invites: W9InviteSummary[];
  submissions: W9SubmissionSummary[];
  /** Onboarding requests state; absent while hr.form_requests is off. */
  onboarding?: ContractorOnboardingState;
}

export interface W9ReviewRow {
  id: number;
  employee_id: number;
  employee_name: string;
  company_name: string;
  status: 'pending' | 'applied' | 'applied_for_pending_tin' | 'rejected' | 'superseded' | 'quarantined';
  source: 'contractor_esigned' | 'paper_upload';
  form_revision: string;
  received_on: string;
  tin_type: W9TinType | null;
  masked_tin: string | null;
  backup_withholding_item2_struck: boolean;
  applied_for: boolean;
  tin_follow_up_due_on: string | null;
  follow_up_overdue: boolean;
  flags: string[];
  created_at: string;
}

export interface W9NameFields {
  first_name: string;
  middle_name: string | null;
  last_name: string;
  name_suffix: string | null;
}

export interface W9ReviewDetail extends W9ReviewRow {
  proposed_name?: W9NameFields | null;
  paper_profile?: { name: string; masked_tin: string | null; address: string; version: string } | null;
  can_review: boolean;
  /** "This reached the wrong person" is offered (pending, and allowed). */
  can_quarantine?: boolean;
  /** False when this reviewer may open the form but Cornerstone must apply it. */
  can_apply?: boolean;
  apply_blocked_reason?: string | null;
  /** Present when this W-9's taxpayer ID replaces a different one on file. */
  /** on_file_version: sent back with the confirmation, so it applies only to the TIN shown. */
  tin_replacement?: { current_masked_tin: string; proposed_masked_tin: string; on_file_version: string } | null;
  /** The TIN fingerprint key can't be read, so the review can't tell whether this W-9 replaces the TIN on file. */
  tin_replacement_unavailable?: boolean;
  /** IRS TIN Matching result for the current name and TIN (staff only). */
  tin_match_status?: 'match' | 'mismatch' | 'unavailable' | 'not_checked' | 'no_tin';
  can_download_agency_copy: boolean;
  /** False when this login may not open the signed paper scan (client full-copy rules). */
  can_download_scan?: boolean;
  signed_form_upload_id: number | null;
  typed_name: string | null;
  signer_title: string | null;
  signed_at: string | null;
  auth_method: string | null;
  verified_at: string | null;
  payload_sha256: string;
  ceremony_digest: string | null;
  access_events_count: number;
  reviewed_by_name: string | null;
  reviewed_at: string | null;
  applied_at: string | null;
  review_reason_code: string | null;
  review_reason_label: string | null;
  review_notes: string | null;
  form: {
    line1_name: string;
    line2_business_name: string | null;
    line3a_tax_classification: W9TaxClassification;
    line3a_tax_classification_label: string;
    line3a_llc_tax_code: string | null;
    line3a_other_description: string | null;
    line3b_foreign_partners: boolean;
    line4_exempt_payee_code: string | null;
    line4_fatca_exemption_code: string | null;
    line5_address: string;
    line6_city: string;
    line6_state: string;
    line6_zip: string;
    line7_account_numbers: string | null;
    tin_type: W9TinType;
    masked_tin: string | null;
    backup_withholding_item2_struck: boolean;
  } | null;
  comparison: { label: string; before: string; after: string }[];
}

type W9LinkCredential = { 'X-W9-Link-Session': string } | { 'X-W9-Session-Token': string };

async function publicRequest<T>(action: string, body: unknown, credential?: W9LinkCredential): Promise<T> {
  const response = await trackedFetch(`${API_BASE}/public/w9_invites/${action}`, {
    method: 'POST',
    cache: 'no-store',
    referrerPolicy: 'no-referrer',
    headers: { 'Content-Type': 'application/json', Accept: 'application/json', ...credential },
    body: JSON.stringify(body),
  });
  const payload = await response.json().catch(() => null) as Record<string, unknown> | null;
  if (!response.ok) {
    const msg = typeof payload?.error === 'string'
      ? payload.error
      : typeof payload?.message === 'string'
        ? payload.message
        : 'The request could not be completed.';
    throw new ApiError(msg, response.status, undefined, payload ?? undefined);
  }
  return payload as T;
}

// The emailed token is only ever sent by `exchange`, in the body. Its link
// session sends and checks the code, and the code's session does the rest.
export const publicW9Api = {
  exchange: (token: string) =>
    publicRequest<{ data: { state: 'ready'; link_session: string } }>('exchange', { token }),
  sendOtp: (linkSession: string) =>
    publicRequest<{ data: { state: 'code_sent' } }>('send_otp', {}, { 'X-W9-Link-Session': linkSession }),
  verifyOtp: (linkSession: string, code: string) =>
    publicRequest<{ data: { session_token: string; verified_at: string; request: PublicW9Request; prefill: { line1_name: string | null } } }>(
      'verify_otp', { code }, { 'X-W9-Link-Session': linkSession },
    ),
  notMeantForMe: (linkSession: string) =>
    publicRequest<{ data: { state: 'stopped' } }>('not_meant_for_me', {}, { 'X-W9-Link-Session': linkSession }),
  recordStep: (sessionToken: string, step: string) =>
    publicRequest<{ data: { recorded: boolean } }>('step', { step }, { 'X-W9-Session-Token': sessionToken }),
  preview: (sessionToken: string, w9: W9EntryInput) =>
    publicRequest<{ data: W9PreviewData }>('preview', { w9 }, { 'X-W9-Session-Token': sessionToken }),
  sign: (
    sessionToken: string,
    payload: { w9: W9EntryInput; payload_sha256: string; preview_token: string; typed_name: string; signer_title?: string; ceremony_version_id: number },
  ) =>
    publicRequest<{ data: W9SignReceipt }>('sign', payload, { 'X-W9-Session-Token': sessionToken }),
};

export const contractorW9Api = {
  get: (companyId: number, employeeId: number, audience: 'staff' | 'client', signal?: AbortSignal) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    return api.get<{ data: ContractorW9Overview }>(`${prefix}/employees/${employeeId}/w9`, undefined, { companyId, signal });
  },
  sendInvite: (
    companyId: number,
    employeeId: number,
    audience: 'staff' | 'client',
    params: { recipient_email: string; email_binding_confirmed: boolean },
  ) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    return api.post<{ data: W9InviteSummary }>(`${prefix}/employees/${employeeId}/w9/invites`, params, { companyId });
  },
  uploadPaper: (
    companyId: number,
    employeeId: number,
    audience: 'staff' | 'client',
    params: { file: File; receivedOn: string; legibilityConfirmed: boolean; replacesUploadId?: number | null; notes?: string },
  ) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    const formData = new FormData();
    formData.append('file', params.file);
    formData.append('received_on', params.receivedOn);
    formData.append('legibility_confirmed', params.legibilityConfirmed ? 'true' : 'false');
    if (params.replacesUploadId) formData.append('replaces_upload_id', String(params.replacesUploadId));
    if (params.notes?.trim()) formData.append('notes', params.notes.trim());
    return api.postForm<{ data: { upload_id: number; submission: W9SubmissionSummary; review_request_id: number } }>(
      `${prefix}/employees/${employeeId}/w9/paper_upload`,
      formData,
      { companyId },
    );
  },
};

export interface W9ApplyBody {
  name?: W9NameFields;
  profile_matches_scan?: boolean;
  profile_version?: string;
  tin_replacement?: { confirmed: boolean; reason: string; on_file_version: string };
}

export function w9ReviewsApiFor(audience: FormReviewAudience) {
  const reviewsRoot = audience === 'client' ? '/client/w9_reviews' : '/admin/w9_reviews';
  return {
    list: (companyId: number, status: 'pending' | 'applied_for_pending_tin' | 'all', signal?: AbortSignal) =>
      api.get<{ data: W9ReviewRow[]; permissions?: FormReviewPermissions }>(reviewsRoot, { status }, { companyId, signal }),
    get: (companyId: number, id: number, signal?: AbortSignal) =>
      api.get<{ data: W9ReviewDetail }>(`${reviewsRoot}/${id}`, undefined, { companyId, signal }),
    apply: (companyId: number, id: number, body: W9ApplyBody) =>
      api.post<{ data: W9ReviewDetail }>(`${reviewsRoot}/${id}/apply`, body, { companyId }),
    invalid: (companyId: number, id: number, reason: string, note: string) =>
      api.post<{ data: W9ReviewDetail }>(`${reviewsRoot}/${id}/invalid`, { reason, note }, { companyId }),
    maskedCopy: (companyId: number, id: number) =>
      api.getBlobWithParams(`${reviewsRoot}/${id}/masked_copy`, undefined, { companyId }),
    /**
     * The full copy's request, for useStepUpDownload: it needs the person's own
     * fresh second factor. A client manager must give a reason; it is kept in
     * the audit log.
     */
    agencyCopyRequest: (id: number, reason?: string) => ({
      path: `${reviewsRoot}/${id}/agency_copy`,
      request: { method: 'POST' as const, body: reason ? { reason } : {} },
    }),
    /** "This reached the wrong person": closes the W-9 to everyone (spec v5 §8.4). */
    quarantine: (companyId: number, id: number) =>
      api.post<{ data: { id: number; employee_id: number; status: 'quarantined' } }>(`${reviewsRoot}/${id}/quarantine`, {}, { companyId }),
  };
}

export const w9ReviewsApi = w9ReviewsApiFor('staff');
