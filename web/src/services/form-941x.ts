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
export type Form941xFilingDateBasis =
  | 'section_7502_postmark'
  | 'actual_filing_date'
  | 'expected_filing_date'
  | 'current_chst_date';
export type Form941xScheduleBMode =
  | 'not_applicable_monthly'
  | 'omitted_timely_increase'
  | 'omitted_decrease_no_ftd_penalty'
  | 'reconciled_amended_schedule_b'
  | 'manual_cpa_schedule_b';
export type Form941xDepositorSchedule = 'monthly' | 'semiweekly';
export type Form941xCawrW2Status =
  | 'w2c_linked'
  | 'w2_not_yet_filed'
  | 'w2_already_accurate'
  | 'w2c_filed_outside_app'
  | 'w2c_pending_preparation';

export interface Form941xAmendedScheduleBInput {
  depositor_schedule?: Form941xDepositorSchedule | '';
  has_assessed_ftd_penalty?: boolean;
  ftd_penalty_caused_by_schedule_b_error?: boolean;
  prior_ftd_abatement_or_interest_free?: boolean;
  schedule_b_contested_or_uncertain?: boolean;
  original_line_12_total_tax?: string;
  target_total_liability?: string;
  daily_liabilities?: {
    month_1?: Record<string, string>;
    month_2?: Record<string, string>;
    month_3?: Record<string, string>;
  };
}

export interface Form941xScheduleBMonthMeta {
  key: 'month_1' | 'month_2' | 'month_3';
  slot: number;
  month: number;
  name: string;
  days_in_month: number;
}

export interface Form941xScheduleBEvaluation {
  mode: Form941xScheduleBMode | null;
  mode_label: string | null;
  disposition_explanation: string;
  depositor_schedule: Form941xDepositorSchedule | null;
  has_assessed_ftd_penalty: boolean;
  ftd_penalty_caused_by_schedule_b_error: boolean;
  prior_ftd_abatement_or_interest_free: boolean;
  schedule_b_contested_or_uncertain: boolean;
  original_line_12_total_tax: string | null;
  target_total_liability: string | null;
  resolved_target_total_liability: string | null;
  daily_liabilities: {
    month_1: Record<string, string>;
    month_2: Record<string, string>;
    month_3: Record<string, string>;
  };
  month_totals: {
    month_1: string;
    month_2: string;
    month_3: string;
  };
  quarter_total: string;
  reconciliation_difference: string | null;
  reconciled: boolean | null;
  month_metadata: Form941xScheduleBMonthMeta[];
  errors: string[];
  readiness_blockers: string[];
  warnings: string[];
  manual_cpa_review_reasons: string[];
  manual_cpa_review_required: boolean;
}

export interface Form941xPart2Certifications {
  line_4a_repaid_or_reimbursed?: boolean;
  line_4b_employer_share_only?: boolean;
  line_4c_not_withheld?: boolean;
  line_5a_repaid_or_reimbursed?: boolean;
  line_5b_employee_consent_obtained?: boolean;
  line_5c_employer_share_only?: boolean;
  line_5d_not_withheld?: boolean;
  near_expiration_protective_claim?: boolean;
  line_43_protective_claim_explanation?: string;
}

export interface Form941xDiscrepancySnapshotEntry {
  form_941x_delta: string;
  w2c_delta: string;
  difference: string;
}

export type Form941xDiscrepancySnapshot = Record<string, Form941xDiscrepancySnapshotEntry>;

export interface Form941xCawrCertification {
  line_3_certified?: boolean;
  w2_status?: Form941xCawrW2Status | '';
  w2c_required?: boolean | null;
  explanation?: string;
  discrepancy_explanation?: string;
  reviewed_discrepancy_snapshot?: Form941xDiscrepancySnapshot;
}

export interface Form941xCawrDiscrepancy {
  field: string;
  label: string;
  form_941x_delta: string;
  w2c_delta: string;
  difference: string;
}

export interface Form941xCawrComparison {
  linked_batch: {
    id: number;
    display_name: string;
    tax_year: number;
    sequence_number: number;
    status: string;
    employee_count: number;
  };
  form_941x_fica_deltas: Record<string, string>;
  w2c_fica_deltas: Record<string, string>;
  aligned: boolean;
  discrepancies: Form941xCawrDiscrepancy[];
  discrepancy_snapshot?: Form941xDiscrepancySnapshot;
}

export interface Form941xW2cBatchOption {
  id: number;
  display_name: string;
  tax_year: number;
  sequence_number: number;
  status: string;
  target_agencies: string[];
  employee_count: number;
  fica_deltas: Record<string, string>;
}

export interface Form941xAmendmentFilingRecord {
  id: number;
  sequence_number: number;
  amendment_track: 'adjustment' | 'claim';
  correction_group_id?: string | null;
  status: string;
  confirmation_number: string;
  submitted_at: string | null;
  resolved_at: string | null;
  proof_document_id?: number | null;
  proof_filename?: string | null;
}

export interface Form941xMefRejectionMetadata {
  mef_processing_rejection: boolean;
  mef_submission_id?: string | null;
  rejected_at?: string | null;
  reject_codes?: string[];
  filing_record_id?: number;
}

export interface Form941xSubmissionAttempt {
  id: number;
  attempt_id: number;
  sequence_number: number;
  amendment_track: 'adjustment' | 'claim';
  correction_group_id?: string | null;
  status: string;
  confirmation_number: string;
  submitted_at: string | null;
  resolved_at: string | null;
  supersedes_filing_record_id: number | null;
  mef_processing_rejection_confirmed: boolean;
  mef_rejection: Form941xMefRejectionMetadata | null;
  proof_document_id?: number | null;
  proof_filename?: string | null;
}

export interface Form941xAbandonedUnfiledEligibility {
  eligible: boolean;
  attempt_count: number;
  unconfirmed_attempt_ids: number[];
  reason: string | null;
}

export interface Form941xPairedSibling {
  id: number;
  label: string;
  sequence_number: number;
  process_type: Form941xProcessType;
  amendment_track: 'adjustment' | 'claim';
  status: Form941xStatus;
  irs_disposition: Form941xDisposition;
  holds_quarter: boolean;
  total_tax_correction: string;
  amendment_filing_record_id: number | null;
}

export interface Form941xQuarterHoldStatus {
  held: boolean;
  pending_correction_ids: number[];
  pending_count: number;
  paired_group_active: boolean;
}

export interface Form941xFilingSubmissionState {
  amendment_filing_record: Form941xAmendmentFilingRecord | null;
  chain_head_id: number | null;
  effective_baseline_id: number | null;
  next_sequence_number: number;
  in_flight_amendment_id: number | null;
  can_submit: boolean;
  can_resubmit: boolean;
  can_reopen_after_rejection?: boolean;
  can_record_outcome: boolean;
}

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
  paired_claim_credit_prohibited?: boolean;
  paired_claim_credit_notice?: string | null;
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
  correction_group_id?: string | null;
  paired_941x_correction_id?: number | null;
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
  paired_sibling?: Form941xPairedSibling | null;
  quarter_hold_status?: Form941xQuarterHoldStatus;
  paired_claim_credit_prohibited?: boolean;
  paired_claim_credit_notice?: string | null;
  submission_attempts?: Form941xSubmissionAttempt[];
  abandoned_unfiled_eligibility?: Form941xAbandonedUnfiledEligibility;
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
  schedule_b_mode: Form941xScheduleBMode | null;
  amended_schedule_b: Form941xAmendedScheduleBInput | null;
  schedule_b_evaluation?: Form941xScheduleBEvaluation;
  part2_certifications?: Form941xPart2Certifications;
  cawr_w2_certification?: Form941xCawrCertification;
  cawr_comparison?: Form941xCawrComparison | null;
  includes_employee_share?: boolean;
  within_protective_claim_window?: boolean;
  linked_w2c_batch_id?: number | null;
  inputs_fingerprint?: string | null;
  part4_explanation: string | null;
  original_filing_record_id: number | null;
  amendment_filing_record_id: number | null;
  filing_submission?: Form941xFilingSubmissionState;
  external_original_reference: Record<string, string> | null;
  /** The original's form variant, own or inherited from an earlier quarter correction. */
  effective_original_form_variant: string | null;
  statute_extension_authority: string | null;
  manual_cpa_review_reasons: string[];
  verified_applied_deltas: Partial<Record<Form941xLineKey, string>> | null;
  irs_disposition_metadata: Record<string, unknown>;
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
    can_reopen_after_rejection?: boolean;
    can_void: boolean;
    can_record_disposition: boolean;
    can_attach_evidence: boolean;
    can_split_into_paired_group?: boolean;
    can_download_worksheet_pdf?: boolean;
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
  w2c_batches?: Form941xW2cBatchOption[];
  depositor_schedules_by_year?: Record<string, Form941xDepositorSchedule>;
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
  amended_schedule_b?: Form941xAmendedScheduleBInput | null;
  part2_certifications?: Form941xPart2Certifications;
  cawr_w2_certification?: Form941xCawrCertification;
  linked_w2c_batch_id?: number | null;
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
  schedule_b_evaluation?: Form941xScheduleBEvaluation;
  cawr_comparison?: Form941xCawrComparison | null;
  includes_employee_share?: boolean;
  within_protective_claim_window?: boolean;
  mixed_errors_detected?: boolean;
  paired_claim_credit_prohibited?: boolean;
  paired_claim_credit_notice?: string | null;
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

export interface Form941xPairedGroupInput extends Partial<Omit<Form941xInput, 'process_type'>> {
  tax_year: number;
  quarter: number;
  external_original_reference?: ExternalOriginalReferenceInput;
  external_original_document_id?: number;
  adjustment_attributes?: Partial<Form941xInput>;
  claim_attributes?: Partial<Form941xInput>;
}

export interface Form941xSplitIntoPairedGroupInput extends Partial<Omit<Form941xInput, 'process_type' | 'tax_year' | 'quarter'>> {
  lock_version: number;
  adjustment_attributes?: Partial<Form941xInput>;
  claim_attributes?: Partial<Form941xInput>;
}

export interface Form941xPairedGroupResponse {
  correction_group_id: string;
  adjustment: Form941xDetail;
  claim: Form941xDetail;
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

  createPairedGroup(input: Form941xPairedGroupInput) {
    return api.post<{ data: Form941xPairedGroupResponse }>(`${base}/create_paired_group`, input);
  },

  splitIntoPairedGroup(id: number, input: Form941xSplitIntoPairedGroupInput) {
    return api.post<{ data: Form941xPairedGroupResponse }>(`${base}/${id}/split_into_paired_group`, input);
  },

  update(id: number, input: Form941xInput & { lock_version: number }) {
    return api.patch<{ data: Form941xDetail }>(`${base}/${id}`, input);
  },

  transition(id: number, action: 'review' | 'mark_ready', lockVersion: number) {
    return api.post<{ data: Form941xDetail }>(`${base}/${id}/${action}`, { lock_version: lockVersion });
  },

  reopenAfterRejection(id: number, lockVersion: number) {
    return api.post<{ data: Form941xDetail }>(`${base}/${id}/reopen_after_rejection`, { lock_version: lockVersion });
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

  downloadWorksheetPdf(id: number) {
    return api.getBlobWithParams(`${base}/${id}/worksheet_pdf`);
  },

  recordFilingEvent(formData: FormData) {
    return api.postForm<{ recorded_filing?: Form941xAmendmentFilingRecord | null }>('/admin/payroll_filing_records/events', formData);
  },
};
