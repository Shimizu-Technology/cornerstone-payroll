import api from '@/services/api';
import type { TaxDocument } from '@/services/tax-practice';

// The Intake Match Review queue (/api/v1/tax_practice/intake_submissions,
// #987/#991): staged Public Personal Tax Intake submissions. Birth dates and
// bank numbers come back masked, and the upload token never leaves the
// server. Every review revokes the visitor's upload token first.

const base = '/tax_practice/intake_submissions';

export type IntakeSubmissionStatus = 'pending_review' | 'approved_new' | 'merged' | 'kept_separate' | 'rejected';
export type IntakeSubmissionSource = 'public_intake' | 'kiosk';
export type IntakeReviewOutcome = 'approve_new' | 'merge' | 'keep_separate' | 'reject';

export interface IntakeSubmissionSummary {
  id: string;
  status: IntakeSubmissionStatus;
  source: IntakeSubmissionSource;
  first_name: string | null;
  last_name: string | null;
  email: string | null;
  tax_year: number | null;
  submitted_at: string;
  /** The existing client whose email matched; only staff ever see it. */
  matched_tax_client: { id: number; display_name: string } | null;
  tax_client_id: number | null;
  tax_return_id: number | null;
  upload_files_count: number;
  upload_bytes_total: number;
  upload_open: boolean;
  reviewed_at: string | null;
  reviewed_by_id: number | null;
}

export interface IntakeDependentAnswer {
  name?: string;
  relationship?: string;
  /** Masked when set. */
  date_of_birth?: string;
}

/** The questionnaire as staged, with birth dates and bank numbers masked. */
export interface IntakeAnswers {
  first_name?: string;
  last_name?: string;
  email?: string;
  phone?: string;
  date_of_birth?: string;
  mailing_address?: string;
  spouse_name?: string;
  spouse_dob?: string;
  filing_status?: string;
  notification_preference?: string;
  tax_year?: number;
  dependents?: IntakeDependentAnswer[];
  has_prior_year_return?: boolean;
  has_crypto_transactions?: boolean;
  wants_direct_deposit?: boolean;
  bank_account_type?: string;
  bank_routing_number?: string;
  bank_account_number?: string;
  other_income?: string;
  changes_from_prior_year?: string;
  comments?: string;
  notice_acknowledged_at?: string;
  bank_details_scrubbed?: boolean;
}

export type IntakeDocument = Omit<TaxDocument, 'tax_return_id' | 'tax_client_id'> & {
  tax_return_id: number | null;
  tax_client_id: number | null;
  tax_intake_submission_id: string | null;
};

export interface IntakeSubmissionDetail extends IntakeSubmissionSummary {
  answers: IntakeAnswers;
  documents: IntakeDocument[];
}

export interface IntakeSubmissionPage {
  items: IntakeSubmissionSummary[];
  page: number;
  perPage: number;
  hasMore: boolean;
}

export interface IntakeReviewResult {
  submission: IntakeSubmissionDetail;
  /** Reject only: whether the uploaded files are already gone (false: the nightly cleanup finishes it). */
  storage_purged?: boolean;
}

export const taxIntakeReviewApi = {
  list: async (status: IntakeSubmissionStatus | 'all', page: number, signal?: AbortSignal): Promise<IntakeSubmissionPage> => {
    const response = await api.get<{ submissions: IntakeSubmissionSummary[]; meta: { page: number; per_page: number; has_more: boolean } }>(
      base, { status, page, per_page: 25 }, { signal });
    return { items: response.submissions, page: response.meta.page, perPage: response.meta.per_page, hasMore: response.meta.has_more };
  },
  get: (id: string, signal?: AbortSignal) =>
    api.get<{ submission: IntakeSubmissionDetail }>(`${base}/${encodeURIComponent(id)}`, undefined, { signal }).then((response) => response.submission),
  approveNew: (id: string) => api.post<IntakeReviewResult>(`${base}/${encodeURIComponent(id)}/approve_new`),
  keepSeparate: (id: string) => api.post<IntakeReviewResult>(`${base}/${encodeURIComponent(id)}/keep_separate`),
  /** Merges into taxClientId (the matched client by default); bank details replace the client's only when asked. */
  merge: (id: string, input: { tax_client_id?: number; replace_bank_details: boolean }) =>
    api.post<IntakeReviewResult>(`${base}/${encodeURIComponent(id)}/merge`, input),
  reject: (id: string) => api.post<IntakeReviewResult>(`${base}/${encodeURIComponent(id)}/reject`),
};
