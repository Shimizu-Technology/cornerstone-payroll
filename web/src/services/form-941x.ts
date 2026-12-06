import api from '@/services/api';

export type Form941xProcessType = 'underreported' | 'overreported_adjustment' | 'overreported_claim';
export type Form941xStatus = 'draft' | 'reviewed' | 'ready_to_file' | 'filed' | 'voided';
export type Form941xDisposition =
  | 'pending'
  | 'applied_as_filed'
  | 'partially_allowed'
  | 'denied'
  | 'withdrawn_or_resolved'
  | 'abandoned_unfiled';
export type Form941xShareSplit = 'both_shares' | 'employer_only' | 'mixed';
export type Form941xWithholdingErrorKind = 'actually_withheld' | 'administrative_error';
export type Form941xRecoveryKind = 'paid_refund_or_credit' | 'unpaid_abatement' | 'mixed_or_uncertain';
export type Form941xPostmarkProofType =
  | 'usps_postmark'
  | 'certified_registered_mail'
  | 'irs_designated_pds'
  | 'electronic_submission_timestamp';
export type Form941xInterestFreeExclusion =
  | 'irs_notice_and_demand'
  | 'irs_examination'
  | 'knowing_underreporting'
  | 'irc_7436_worker_classification';
export type Form941xCapBasis =
  | 'active_section_6511c_consent'
  | 'section_6511b2_three_year_lookback'
  | 'section_6511b2_two_year_lookback'
  | 'unpaid_abatement_not_applicable'
  | 'expired'
  | 'manual_cpa_review';
export type Form941xFilingDateBasis = 'section_7502_postmark' | 'expected_filing_date' | 'current_chst_date';

export interface Form941xPostmarkProof {
  relies_on_section_7502?: boolean;
  proof_type?: Form941xPostmarkProofType | '';
  postmark_date?: string;
  carrier_or_channel?: string;
  tracking_or_receipt_reference?: string;
  non_standard_postmark_dispute?: boolean;
  multi_payment_partial_lookback?: boolean;
}

export interface Form941xInterestFreeCheck {
  key: 'open_assessment_period' | 'timely_by_discovery_due_date' | 'full_payment_by_filing' | 'no_statutory_exclusion' | string;
  status: 'pass' | 'fail';
  message: string;
}

export interface Form941xStoredStatuteDates {
  three_year_expires_on: string | null;
  two_year_payment_expires_on: string | null;
  refund_statute_expires_on: string | null;
  assessment_statute_expires_on: string | null;
}

export interface Form941xStatuteEvaluation {
  effective_filing_date: string;
  filing_date_basis: Form941xFilingDateBasis;
  deemed_filing_date: string;
  original_filed_on: string | null;
  three_year_expires_on: string;
  two_year_payment_expires_on: string | null;
  consent_assessment_expires_on: string | null;
  consent_refund_expires_on: string | null;
  refund_statute_expires_on: string | null;
  assessment_statute_expires_on: string;
  remaining_refund_days: number | null;
  paid_recovery: boolean;
  adjustment_blocked_90_day: boolean | null;
  refund_statute_expired: boolean | null;
  unpaid_abatement_exempt: boolean;
  consent_verified: boolean;
  consent_active: boolean;
  governing_cap_basis: Form941xCapBasis | null;
  lookback_start_date: string | null;
  holiday_lookback_applied: boolean;
  requested_refund: string | null;
  recoverable_cap: string | null;
  cap_exceeded: boolean;
  section_7502_proof_required: boolean;
  section_7502_proof_valid: boolean;
  discovery_due_date: string | null;
  timely_by_discovery_due_date: boolean | null;
  interest_free_eligible: boolean | null;
  interest_free_checks: Form941xInterestFreeCheck[];
  blocking_reasons: string[];
  adjustment_blocking_reasons: string[];
  warnings: string[];
  manual_cpa_review_reasons: string[];
  manual_cpa_review_required: boolean;
}
export type Form941xLineKey =
  | 'line_6_fit_wages'
  | 'line_7_fit_withheld'
  | 'line_8_ss_wages'
  | 'line_9_qualified_sick_leave'
  | 'line_10_qualified_family_leave'
  | 'line_11_ss_tips'
  | 'line_12_medicare_wages_tips'
  | 'line_13_additional_medicare_wages';

export interface Form941xLineInput {
  corrected?: string;
  previously_reported?: string;
  share_split?: Form941xShareSplit;
  employee_share_wage_delta?: string;
  employer_share_wage_delta?: string;
  withholding_error_kind?: Form941xWithholdingErrorKind;
  additional_medicare_wage_only?: boolean;
}

export interface Form941xComputedLine extends Form941xLineInput {
  line_number: number;
  label: string;
  corrected: string;
  previously_reported: string;
  difference: string;
  tax_correction: string;
}

export type Form941xLineValues = Partial<Record<Form941xLineKey, Form941xComputedLine>> & {
  totals?: { line_23_total_tax_correction: string; line_27_total_tax_correction: string };
};

export interface Form941xLineDefinition {
  key: Form941xLineKey;
  number: number;
  label: string;
  kind: 'fit_wages' | 'fit_withheld' | 'fica' | 'leave' | 'additional_medicare';
}

export interface Form941xLinkedAgencyNotice {
  id: number;
  agency: string;
  agency_label?: string;
  notice_code: string;
  title: string;
  status: string;
  response_due_on: string | null;
}

export interface Form941xSummary {
  id: number;
  label: string;
  tax_year: number;
  quarter: number;
  sequence_number: number;
  process_type: Form941xProcessType;
  amendment_track: 'adjustment' | 'claim';
  status: Form941xStatus;
  irs_disposition: Form941xDisposition;
  total_tax_correction: string;
  manual_cpa_review_required: boolean;
  holds_quarter: boolean;
  linked_agency_notices?: Form941xLinkedAgencyNotice[];
  lock_version: number;
  updated_at: string | null;
}

export interface Form941xDocument {
  id: number;
  title: string;
  file_name: string;
  archived: boolean;
  created_at: string | null;
}

export interface Form941xEvidenceHistoryEntry {
  field: 'external_original' | 'statute_extension';
  previous_document_id: number | null;
  /** Null when the external proof was unlinked in favor of the in-app original. */
  new_document_id: number | null;
  linked_at: string | null;
  actor_name: string | null;
  previous_document: Form941xDocument | null;
  new_document: Form941xDocument | null;
}

export interface Form941xDetail extends Form941xSummary {
  includes_us_fit_withholding: boolean;
  irc_3509_applicable: boolean;
  line_values: Form941xLineValues;
  baseline: {
    verified: boolean;
    verified_at: string | null;
    verified_by_name: string | null;
    stale: boolean;
    previously_reported: Partial<Record<Form941xLineKey, string>>;
    applied_correction_ids: string[];
    /** The Column 2 amounts the fingerprint covers: what Verify Column 2 would freeze now. */
    pending_verification_lines: Partial<Record<Form941xLineKey, string>>;
    /** True when a settled sibling changed Column 2 after this draft saved it. */
    stored_column2_differs_from_live_baseline: boolean;
    /** Sent back as expected_baseline_fingerprint when verifying Column 2. */
    fingerprint: string;
  };
  overreporting_recovery_kind: Form941xRecoveryKind | null;
  unpaid_assessment_reference: string | null;
  prior_claim_for_same_overpayment: boolean;
  prior_claim_reference: string | null;
  overpayment_category_key: string | null;
  distinct_overpayment_note: string | null;
  irs_adjustment_impermissible_notice: boolean;
  irs_impermissible_notice_reference: string | null;
  discovery_date: string | null;
  expected_filing_date: string | null;
  overpayment_paid_on: string | null;
  lookback_eligible_payment_total: string | null;
  underpayment_paid_on: string | null;
  underpayment_payment_reference: string | null;
  interest_free_exclusion_reason: Form941xInterestFreeExclusion | null;
  qualifying_postmark_proof: Form941xPostmarkProof | null;
  has_statute_consent_agreement: boolean;
  consent_executed_on: string | null;
  consent_assessment_expires_on: string | null;
  consent_refund_expires_on: string | null;
  statute_extension_recoverable_cap: string | null;
  stored_statute_dates: Form941xStoredStatuteDates;
  statute_evaluation: Form941xStatuteEvaluation;
  part4_explanation: string | null;
  original_filing_record_id: number | null;
  amendment_filing_record_id: number | null;
  external_original_reference: Record<string, string> | null;
  /** The original's form variant, own or inherited from an earlier quarter correction. */
  effective_original_form_variant: string | null;
  statute_extension_authority: string | null;
  manual_cpa_review_reasons: string[];
  verified_applied_deltas: Partial<Record<Form941xLineKey, string>> | null;
  irs_disposition_metadata: Record<string, string | boolean>;
  irs_disposition_recorded_at: string | null;
  irs_disposition_recorded_by_name: string | null;
  prepared_by_name: string | null;
  reviewed_by_name: string | null;
  reviewed_at: string | null;
  readiness_blockers: string[];
  warnings: string[];
  evidence: {
    external_original: Form941xDocument | null;
    statute_extension: Form941xDocument | null;
    history: Form941xEvidenceHistoryEntry[];
  };
  permissions: {
    can_edit: boolean;
    can_verify_baseline: boolean;
    can_review: boolean;
    can_mark_ready: boolean;
    can_void: boolean;
    can_record_disposition: boolean;
    can_attach_evidence: boolean;
  };
}

/** An accepted, active in-app Form 941 original a correction can link as its source. */
export interface Form941xOriginalFilingRecord {
  id: number;
  tax_year: number;
  quarter: number;
  status: string;
  confirmation_number: string;
  submitted_at: string | null;
}

export interface Form941xMeta {
  switch_on: boolean;
  can_write: boolean;
  can_record_disposition: boolean;
  can_mark_ready: boolean;
  as_of_chst: string;
  guam_w1_guidance: string;
  line_definitions: Form941xLineDefinition[];
  original_filing_records: Form941xOriginalFilingRecord[];
}

export interface Form941xInput {
  tax_year?: number;
  quarter?: number;
  process_type: Form941xProcessType;
  includes_us_fit_withholding: boolean;
  irc_3509_applicable: boolean;
  overreporting_recovery_kind?: Form941xRecoveryKind | '';
  unpaid_assessment_reference?: string;
  prior_claim_for_same_overpayment: boolean;
  prior_claim_reference?: string;
  overpayment_category_key?: string;
  distinct_overpayment_note?: string;
  irs_adjustment_impermissible_notice: boolean;
  irs_impermissible_notice_reference?: string;
  discovery_date?: string;
  expected_filing_date?: string;
  overpayment_paid_on?: string;
  lookback_eligible_payment_total?: string;
  underpayment_paid_on?: string;
  underpayment_payment_reference?: string;
  interest_free_exclusion_reason?: Form941xInterestFreeExclusion | '';
  qualifying_postmark_proof?: Form941xPostmarkProof | null;
  has_statute_consent_agreement?: boolean;
  consent_executed_on?: string;
  consent_assessment_expires_on?: string;
  consent_refund_expires_on?: string;
  statute_extension_authority?: string;
  statute_extension_recoverable_cap?: string;
  part4_explanation?: string;
  /** Accepted in-app Form 941 original; null when the original was filed elsewhere. */
  original_filing_record_id?: number | null;
  line_values: Partial<Record<Form941xLineKey, Form941xLineInput>>;
}

export interface Form941xPreview {
  line_values: Form941xLineValues;
  total_tax_correction: string;
  errors: string[];
  readiness_blockers: string[];
  warnings: string[];
  cpa_review_reasons: string[];
  statute_evaluation: Form941xStatuteEvaluation;
  /** Bars that rule out a process before staff pick it. */
  process_bars: Partial<Record<Form941xProcessType, string[]>>;
  baseline_previously_reported: Partial<Record<Form941xLineKey, string>>;
  baseline_fingerprint: string;
  baseline_verified: boolean;
}

export interface Form941xDispositionInput {
  lock_version: number;
  irs_disposition: Exclude<Form941xDisposition, 'pending'>;
  /** Outcome proof travels nested so request logs filter it. */
  irs_disposition_metadata: { reference?: string; note?: string; notice_date?: string };
  unfiled_confirmation?: boolean;
  verified_applied_deltas?: Partial<Record<Form941xLineKey, string>>;
}

export interface ExternalOriginalReferenceInput {
  original_filed_on: string;
  original_form_variant: '941' | '941_ss';
  confirmation_number?: string;
  provider_label?: string;
}

const base = '/admin/form_941x_corrections';

export const form941xApi = {
  list(signal?: AbortSignal) {
    return api.get<{ data: Form941xSummary[]; meta: Form941xMeta }>(base, undefined, { signal });
  },

  show(id: number, signal?: AbortSignal) {
    return api.get<{ data: Form941xDetail; meta: Form941xMeta }>(`${base}/${id}`, undefined, { signal });
  },

  /** With correctionId, previews an edit under the same Column 2 rules as saving it. */
  preview(input: Form941xInput, signal?: AbortSignal, correctionId?: number) {
    const body = correctionId ? { ...input, correction_id: correctionId } : input;
    return api.post<{ data: Form941xPreview }>(`${base}/preview`, body, { signal });
  },

  suggestCorrected(taxYear: number, quarter: number) {
    return api.get<{ data: { column: 'corrected'; corrected: Partial<Record<Form941xLineKey, string>>; note: string } }>(
      `${base}/suggest_corrected`,
      { tax_year: taxYear, quarter },
    );
  },

  create(input: Form941xInput) {
    return api.post<{ data: Form941xDetail }>(base, input);
  },

  update(id: number, input: Form941xInput & { lock_version: number }) {
    return api.patch<{ data: Form941xDetail }>(`${base}/${id}`, input);
  },

  transition(id: number, action: 'review' | 'mark_ready', lockVersion: number) {
    return api.post<{ data: Form941xDetail }>(`${base}/${id}/${action}`, { lock_version: lockVersion });
  },

  /** The server answers 409 if the quarter baseline changed since this fingerprint was loaded. */
  verifyBaseline(id: number, lockVersion: number, expectedBaselineFingerprint: string) {
    return api.post<{ data: Form941xDetail }>(`${base}/${id}/verify_baseline`, {
      lock_version: lockVersion,
      expected_baseline_fingerprint: expectedBaselineFingerprint,
    });
  },

  void(id: number, lockVersion: number, reason: string) {
    return api.post<{ data: Form941xDetail }>(`${base}/${id}/void`, { lock_version: lockVersion, reason });
  },

  recordDisposition(id: number, input: Form941xDispositionInput) {
    return api.post<{ data: Form941xDetail }>(`${base}/${id}/record_disposition`, input);
  },

  /** Sends the loaded lock_version; the server answers 409 if the correction changed since. */
  attachEvidence(
    id: number,
    field: 'external_original' | 'statute_extension',
    file: File | null,
    lockVersion: number,
    options: {
      clientDocumentId?: number;
      externalOriginalReference?: ExternalOriginalReferenceInput;
      statuteExtensionAuthority?: string;
    },
  ) {
    const formData = new FormData();
    if (file) formData.append('file', file);
    if (options.clientDocumentId) formData.append('client_document_id', String(options.clientDocumentId));
    formData.append('lock_version', String(lockVersion));
    if (options.externalOriginalReference) {
      Object.entries(options.externalOriginalReference).forEach(([key, value]) => {
        if (value) formData.append(`external_original_reference[${key}]`, value);
      });
    }
    if (options.statuteExtensionAuthority?.trim()) {
      formData.append('statute_extension_authority', options.statuteExtensionAuthority.trim());
    }
    const path = field === 'external_original' ? 'external_original_evidence' : 'statute_extension_evidence';
    return api.postForm<{ data: Form941xDetail }>(`${base}/${id}/${path}`, formData);
  },

  downloadDocument(id: number, documentId: number) {
    return api.getBlobWithParams(`${base}/${id}/documents/${documentId}/download`);
  },
};
