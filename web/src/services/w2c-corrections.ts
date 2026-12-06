import api from '@/services/api';
import type {
  W2cAgency,
  W2cDrtSiblingChannel,
  W2cDrtSiblingStatus,
  W2cFurnishingMethod,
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
  readiness: { review_blockers: string[]; ready_blockers: string[] };
  permissions: { writable: boolean; switch_on: boolean; editable: boolean; can_mark_ready: boolean };
}

export interface W2cDetailResponse {
  data: W2cBatchDetail;
  meta: W2cAccessMeta;
}

export interface W2cEmployeeOption {
  id: number;
  name: string;
  ssn_masked: string | null;
  active: boolean | null;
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
}

export interface UpdateW2cBatchInput {
  lock_version: number;
  reason_summary?: string | null;
  target_agencies?: W2cAgency[];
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
