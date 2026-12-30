import api from '@/services/api';
import type {
  W2cAgency,
  W2cDrtSiblingChannel,
  W2cDrtSiblingStatus,
  W2cFurnishingMethod,
  W2cSsaChannel,
  W2cStatus,
  W2cValues,
} from '@/lib/w2c-corrections';

export interface W2cAccessMeta {
  switch_on: boolean;
  practice_copy: boolean;
  writable: boolean;
  batch_count: number;
  guam_today: string;
}

export interface W2cLinkedAgencyNotice {
  id: number;
  agency: string;
  agency_label?: string;
  notice_code: string;
  title: string;
  status: string;
  response_due_on: string | null;
}

export interface W2cBatchSummary {
  ssa_original_filing_record_id?: number | null;
  drt_original_filing_record_id?: number | null;
  id: number;
  tax_year: number;
  sequence_number: number;
  display_name: string;
  status: W2cStatus;
  target_agencies: W2cAgency[];
  reason_summary: string | null;
  item_count: number;
  furnished_count: number;
  ssa_original_complete_verified: boolean;
  ssa_submission_channel?: W2cSsaChannel | null;
  manual_ssa_review_required?: boolean;
  ssa_filing_record_id?: number | null;
  drt_filing_record_id?: number | null;
  baseline_verified: boolean;
  prepared_by_name: string | null;
  linked_agency_notices?: W2cLinkedAgencyNotice[];
  lock_version: number;
  created_at: string;
  updated_at: string;
}

export interface W2cFilingRecordSummary {
  id: number;
  filing_type: string;
  tax_year: number;
  agency: string;
  status: string;
  confirmation_number: string;
  submitted_at: string | null;
  sequence_number: number;
  proof_document_id?: number | null;
  proof_filename?: string | null;
}

export interface W2cExternalReference {
  provider_label?: string;
  confirmation_number?: string;
  original_filed_on?: string;
  original_medium?: 'electronic' | 'paper';
  efile_required_for_original?: boolean;
  notes?: string;
}

export interface W2cEvidenceEntry {
  agency: W2cAgency;
  document_id: number;
  title: string;
  file_name: string;
  previous_document_id: number | null;
  linked_at: string;
  linked_by_name: string | null;
  source: 'upload' | 'linked';
  active: boolean;
}

export interface W2cOriginal {
  source: 'in_app' | 'external' | null;
  filing_record: W2cFilingRecordSummary | null;
  external_reference: W2cExternalReference | null;
  external_document: { id: number; title: string; file_name: string; archived: boolean } | null;
  evidence_history: W2cEvidenceEntry[];
}

export interface W2cBaselineValues {
  ssn_masked: string | null;
  /** SHA-256 of the resolved baseline; sent back on save so a changed baseline is a 409. */
  baseline_fingerprint: string;
  values: W2cValues;
  source_batch_ids: number[];
  adjustment_count: number;
}

export interface W2cCumulativeBaseline extends W2cBaselineValues {
  mismatched_fields: string[];
}

export interface W2cEmployeeBaseline {
  employee_id: number;
  baselines: Partial<Record<W2cAgency, W2cBaselineValues | null>>;
}

export interface W2cItem {
  id: number;
  employee_id: number;
  employee_name: string | null;
  before_ssn_masked: string | null;
  after_ssn_masked: string | null;
  ssn_changed: boolean;
  before_values: W2cValues;
  after_values: W2cValues;
  delta_values: Record<string, unknown>;
  changed_fields: string[];
  correction_reason: string | null;
  touches_federal_fica: boolean;
  touches_guam_withholding: boolean;
  furnishing_method: W2cFurnishingMethod;
  furnished_at: string | null;
  furnished_by_name: string | null;
  cumulative_baselines: Partial<Record<W2cAgency, W2cCumulativeBaseline | null>>;
  divergent_shared_fields: string[];
}

export interface W2cTotalsRow {
  before: string;
  after: string;
  difference: string;
}

export interface W2cForm8508Waiver {
  reference: string;
  approved_on: string;
  notes?: string | null;
  recorded_by_id?: number | null;
  recorded_by_name?: string | null;
  recorded_at?: string | null;
}

export interface W2cManualSsaReview {
  attested: boolean;
  reviewed_on: string;
  exception_proof_reference: string;
  reason_codes?: string[];
  notes?: string | null;
  reviewed_by_id?: number | null;
  reviewed_by_name?: string | null;
  reviewed_at?: string | null;
}

export interface W2cChannelEligibility {
  targets_ssa: boolean;
  required_filing_year: number;
  threshold_applied: number;
  threshold_rule: string;
  original_medium: 'electronic' | 'paper' | null;
  efile_required_for_original: boolean | null;
  original_return_count: number | null;
  ssa_reportable_count: number;
  guam_only_excluded_count: number;
  recommended_channel: W2cSsaChannel | null;
  selected_channel: W2cSsaChannel | null;
  effective_channel: W2cSsaChannel | null;
  allowed_channels: W2cSsaChannel[];
  blocked_channels: Partial<Record<W2cSsaChannel, string>>;
  form_8508_waiver_documented: boolean;
  form_8508_waiver: W2cForm8508Waiver | null;
  wage_reduction_cutoff_date: string | null;
  wage_reduction_item_ids: number[];
  wage_reduction_outside_window: boolean;
  manual_ssa_review_required: boolean;
  manual_ssa_review_reasons: string[];
  manual_ssa_review_reason_codes?: string[];
  manual_ssa_review_attested: boolean;
  manual_ssa_review: W2cManualSsaReview | null;
  eligible: boolean;
  blockers: string[];
}

export interface W2cEfw2cDownloadInfo {
  recorded: boolean;
  latest_digest: string | null;
  downloaded_at: string | null;
  downloaded_by_name: string | null;
  rcw_count: number | null;
  rco_count: number | null;
}

export interface W2cAmendmentChainInfo {
  chain_head_id: number | null;
  effective_baseline_id: number | null;
  in_flight_amendment_id: number | null;
  linked_filing_record_id: number | null;
  linked_status: string | null;
  can_record_submission: boolean;
  event_type: 'submitted' | 'resubmitted';
}

export interface RecordW2cFilingInput {
  tax_year: number;
  agency: W2cAgency;
  correction_record_id: number;
  event_type: 'submitted' | 'resubmitted';
  expected_head_id?: number | null;
  expected_effective_baseline_id?: number | null;
  external_original_reference?: W2cExternalReference | null;
  external_original_document_id?: number | null;
  reference_number: string;
  preparer_name: string;
  occurred_at: string;
  notes: string;
  idempotency_key: string;
  file: File;
}

export interface W2cBatchDetail extends W2cBatchSummary {
  company_id: number;
  company_name: string;
  demo: boolean;
  originals: Partial<Record<W2cAgency, W2cOriginal>>;
  ssa_complete: {
    verified: boolean;
    verified_on: string | null;
    reference_or_note: string | null;
    verified_by_name: string | null;
    original_source: string | null;
  };
  channel_eligibility?: W2cChannelEligibility;
  efw2c_download?: W2cEfw2cDownloadInfo;
  filing_records?: {
    ssa: W2cFilingRecordSummary | null;
    drt: W2cFilingRecordSummary | null;
  };
  amendment_chains?: Partial<Record<W2cAgency, W2cAmendmentChainInfo>>;
  drt_sibling_tracking: {
    channel: W2cDrtSiblingChannel | null;
    status: W2cDrtSiblingStatus;
    reference: string | null;
    submitted_on: string | null;
    notes: string | null;
    updated_at: string | null;
    updated_by_name: string | null;
  } | null;
  baseline: { verified_at: string | null; verified_by_name: string | null };
  shared_baseline: {
    required: boolean;
    attested: boolean;
    verified_on: string | null;
    reference_or_note: string | null;
    verified_by_name: string | null;
  };
  reviewed_at: string | null;
  reviewed_by_name: string | null;
  inputs_fingerprint: string | null;
  evidence_history: W2cEvidenceEntry[];
  items: W2cItem[];
  w3c_totals: {
    employee_count: number;
    federal_fica_count: number;
    guam_withholding_count: number;
    boxes: Record<string, W2cTotalsRow>;
    box12: Record<string, W2cTotalsRow>;
  };
  readiness: { review_blockers: string[]; ready_blockers: string[]; efw2c_problems?: string[] };
  permissions: {
    writable: boolean;
    switch_on: boolean;
    editable: boolean;
    can_mark_ready: boolean;
    can_download_efw2c?: boolean;
    demo_efw2c_blocked?: boolean;
    can_attest_manual_ssa_review?: boolean;
  };
}

export interface W2cDetailResponse {
  data: W2cBatchDetail;
  meta: W2cAccessMeta;
}

export interface W2cEmployeeOption {
  id: number;
  name: string;
  first_name?: string | null;
  middle_name?: string | null;
  last_name?: string | null;
  ssn_masked: string | null;
  active: boolean | null;
  employment_type?: string | null;
}

export interface W2cSuggestion {
  after_values: W2cValues;
  employee_ssn_on_file: boolean;
  employee_ssn_masked: string | null;
  note: string;
}

export interface CreateW2cBatchInput {
  tax_year: number;
  target_agencies: W2cAgency[];
  reason_summary?: string;
  ssa_original_filing_record_id?: number;
  drt_original_filing_record_id?: number;
}

export interface UpdateW2cBatchInput {
  lock_version: number;
  reason_summary?: string | null;
  target_agencies?: W2cAgency[];
  ssa_submission_channel?: W2cSsaChannel | null;
  original_return_count?: number | null;
  ssa_original_filing_record_id?: number | null;
  drt_original_filing_record_id?: number | null;
  ssa_external_original_reference?: W2cExternalReference | null;
  drt_external_original_reference?: W2cExternalReference | null;
}

export interface UpsertW2cItemInput {
  lock_version: number;
  employee_id: number;
  before_ssn?: string;
  after_ssn?: string;
  use_employee_ssn_for_after?: boolean;
  clear_after_ssn?: boolean;
  use_cumulative_baseline?: W2cAgency;
  expected_baseline_fingerprint?: string;
  before_values?: W2cValues;
  after_values?: W2cValues;
  correction_reason?: string;
}

const base = '/admin/w2c_correction_batches';

export const w2cCorrectionsApi = {
  list(companyId: number, signal?: AbortSignal) {
    return api.get<{ data: W2cBatchSummary[]; meta: W2cAccessMeta }>(base, undefined, { companyId, signal });
  },
  show(companyId: number, id: number, signal?: AbortSignal) {
    return api.get<W2cDetailResponse>(`${base}/${id}`, undefined, { companyId, signal });
  },
  create(companyId: number, input: CreateW2cBatchInput) {
    return api.post<W2cDetailResponse>(base, input, { companyId });
  },
  update(companyId: number, id: number, input: UpdateW2cBatchInput) {
    return api.patch<W2cDetailResponse>(`${base}/${id}`, input, { companyId });
  },
  originalFilingRecords(companyId: number, taxYear: number, signal?: AbortSignal) {
    return api.get<{ data: W2cFilingRecordSummary[] }>(`${base}/original_filing_records`, { tax_year: taxYear }, { companyId, signal });
  },
  employeeOptions(companyId: number, signal?: AbortSignal) {
    return api.get<{ data: W2cEmployeeOption[] }>(`${base}/employee_options`, undefined, { companyId, signal });
  },
  linkableDocuments(companyId: number, search?: string, signal?: AbortSignal) {
    return api.get<{ data: { id: number; title: string; file_name: string }[] }>(
      `${base}/linkable_documents`,
      search?.trim() ? { search: search.trim() } : undefined,
      { companyId, signal },
    );
  },
  employeeBaseline(companyId: number, id: number, employeeId: number) {
    return api.get<{ data: W2cEmployeeBaseline }>(`${base}/${id}/employee_baseline`, { employee_id: employeeId }, { companyId });
  },
  suggestions(companyId: number, id: number, employeeId: number) {
    return api.get<{ data: W2cSuggestion }>(`${base}/${id}/suggestions`, { employee_id: employeeId }, { companyId });
  },
  upsertItem(companyId: number, id: number, input: UpsertW2cItemInput) {
    return api.post<W2cDetailResponse>(`${base}/${id}/items`, input, { companyId });
  },
  removeItem(companyId: number, id: number, itemId: number, lockVersion: number) {
    return api.delete<W2cDetailResponse>(`${base}/${id}/items/${itemId}`, { companyId, data: { lock_version: lockVersion } });
  },
  updateFurnishing(companyId: number, id: number, itemId: number, furnishingMethod: W2cFurnishingMethod, furnishedOn?: string) {
    return api.patch<W2cDetailResponse>(
      `${base}/${id}/items/${itemId}/furnishing`,
      { furnishing_method: furnishingMethod, furnished_on: furnishedOn || undefined },
      { companyId },
    );
  },
  step(companyId: number, id: number, step: 'verify_baseline' | 'review' | 'ready', lockVersion: number) {
    return api.post<W2cDetailResponse>(`${base}/${id}/${step}`, { lock_version: lockVersion }, { companyId });
  },
  void(companyId: number, id: number, lockVersion: number, reason: string) {
    return api.post<W2cDetailResponse>(`${base}/${id}/void`, { lock_version: lockVersion, reason }, { companyId });
  },
  attestSharedBaseline(
    companyId: number,
    id: number,
    input: { lock_version: number; ssa_baseline_verified: boolean; drt_baseline_verified: boolean; verified_on: string; reference_or_note: string },
  ) {
    return api.post<W2cDetailResponse>(`${base}/${id}/shared_baseline_attestation`, input, { companyId });
  },
  confirmSsaComplete(companyId: number, id: number, input: { lock_version: number; verified_on: string; reference_or_note: string }) {
    return api.post<W2cDetailResponse>(`${base}/${id}/ssa_complete`, input, { companyId });
  },
  recordForm8508Waiver(
    companyId: number,
    id: number,
    input: { lock_version: number; reference?: string; approved_on?: string; notes?: string; select_paper_ssa?: boolean; clear?: boolean },
  ) {
    return api.post<W2cDetailResponse>(`${base}/${id}/form_8508_waiver`, input, { companyId });
  },
  attestManualSsaReview(
    companyId: number,
    id: number,
    input: { lock_version: number; reviewed_on: string; exception_proof_reference: string; notes?: string },
  ) {
    return api.post<W2cDetailResponse>(`${base}/${id}/manual_ssa_review`, input, { companyId });
  },
  efw2cDownload(companyId: number, id: number) {
    return api.getBlobWithParams(`${base}/${id}/efw2c_download`, undefined, { companyId });
  },
  recordAmendmentFiling(companyId: number, input: RecordW2cFilingInput) {
    const formData = new FormData();
    formData.append('filing_type', 'w2_gu_w3_ss');
    formData.append('tax_year', String(input.tax_year));
    formData.append('agency', input.agency);
    formData.append('filing_kind', 'amendment');
    formData.append('event_type', input.event_type);
    formData.append('correction_record_type', 'W2cCorrectionBatch');
    formData.append('correction_record_id', String(input.correction_record_id));
    if (input.expected_head_id != null) formData.append('expected_head_id', String(input.expected_head_id));
    if (input.expected_effective_baseline_id != null) {
      formData.append('expected_effective_baseline_id', String(input.expected_effective_baseline_id));
    }
    if (input.external_original_reference) {
      formData.append('external_original_reference', JSON.stringify(input.external_original_reference));
    }
    if (input.external_original_document_id != null) {
      formData.append('external_original_document_id', String(input.external_original_document_id));
    }
    formData.append('reference_number', input.reference_number);
    formData.append('preparer_name', input.preparer_name);
    formData.append('occurred_at', input.occurred_at);
    formData.append('notes', input.notes);
    formData.append('idempotency_key', input.idempotency_key);
    formData.append('file', input.file);
    return api.postForm<unknown>('/admin/payroll_filing_records/events', formData, { companyId });
  },
  updateDrtSibling(
    companyId: number,
    id: number,
    input: { lock_version: number; status: W2cDrtSiblingStatus; channel?: string; reference?: string; submitted_on?: string; notes?: string },
  ) {
    return api.patch<W2cDetailResponse>(`${base}/${id}/drt_sibling_tracking`, input, { companyId });
  },
  uploadEvidence(companyId: number, id: number, agency: W2cAgency, file: File, lockVersion: number) {
    const formData = new FormData();
    formData.append('agency', agency);
    formData.append('file', file);
    formData.append('lock_version', String(lockVersion));
    return api.postForm<W2cDetailResponse>(`${base}/${id}/external_original_evidence`, formData, { companyId });
  },
  linkEvidence(companyId: number, id: number, agency: W2cAgency, clientDocumentId: number, lockVersion: number) {
    return api.post<W2cDetailResponse>(
      `${base}/${id}/external_original_evidence`,
      { agency, client_document_id: clientDocumentId, lock_version: lockVersion },
      { companyId },
    );
  },
  downloadEvidence(companyId: number, id: number, documentId: number) {
    return api.getBlobWithParams(`${base}/${id}/evidence/${documentId}/download`, undefined, { companyId });
  },
  summaryPdf(companyId: number, id: number) {
    return api.getBlobWithParams(`${base}/${id}/summary_pdf`, undefined, { companyId });
  },
};
