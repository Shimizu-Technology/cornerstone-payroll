import { apiClient, type BlobDownload } from '@/services/api';

export type Box12SourceScope = 'payroll_item' | 'historical_paycheck' | 'historical_balance';

export type Box12ClassificationMethod =
  | 'pos_tender_reconciliation'
  | 'flsa_workweek_recalculation'
  | 'source_payroll_review'
  | 'verified_nonqualifying_zero'
  | 'service_charge_wage_reclassification'
  | 'employer_attestation';

export interface Box12MethodOption {
  value: Box12ClassificationMethod;
  label: string;
  description: string;
}

export interface Box12ClassificationRecord {
  id: number;
  company_id: number;
  employee_id: number;
  tax_year: number;
  source_scope: Box12SourceScope;
  payroll_item_id: number | null;
  historical_paycheck_id: number | null;
  historical_employee_ytd_balance_id: number | null;
  cash_tips_reported: number | null;
  qualified_overtime_compensation: number | null;
  classification_method: Box12ClassificationMethod;
  classification_method_label: string;
  evidence_reference: string;
  source_evidence_digest: string;
  stale: boolean;
  reviewed_by: { id: number | null; name: string; role: string };
  reviewed_at: string | null;
}

export interface Box12ProposedAmount {
  amount: number;
  basis: string;
}

export interface Box12SourceEntry {
  source_scope: Box12SourceScope;
  source_id: number;
  historical_import_batch_id?: number;
  label: string;
  pay_date?: string;
  through_pay_date?: string;
  gross_pay: number;
  reported_tips: number;
  social_security_taxable_tips?: number;
  overtime_hours?: number;
  overtime_earnings?: number;
  historical_overtime_earnings?: number;
  historical_overtime_hours?: number;
  historical_overtime_labels?: string[];
  overtime_info: string;
  native_cash_tips_reported: number | null;
  native_qualified_overtime_compensation: number | null;
  effective_cash_tips_reported: number;
  effective_qualified_overtime_compensation: number;
  uses_unresolved_tip_fallback: boolean;
  needs_tip_review: boolean;
  needs_overtime_review: boolean;
  tip_wage_misclassification?: boolean;
  correction_count?: number;
  lineage_baseline_conflict?: boolean;
  has_paycheck_classifications?: boolean;
  can_prove_via_raw_checks?: boolean;
  requires_balance_review?: boolean;
  coverage_note?: string | null;
  status: 'resolved' | 'unresolved' | 'stale';
  current_source_digest: string;
  classification: Box12ClassificationRecord | null;
  proposal?: { tp?: Box12ProposedAmount; tt?: Box12ProposedAmount; tt_review_basis?: string; digest?: string };
  paychecks?: Box12SourceEntry[];
}

export interface Box12EmployeeRow {
  employee_id: number;
  employee_name: string;
  missing_tip_classification: boolean;
  missing_qualified_overtime: boolean;
  unresolved_tip_preview: boolean;
  tip_wage_misclassification?: boolean;
  missing_box14b_occupation_code?: boolean;
  reported_tips_total: number;
  box12_tp: number;
  box12_tt: number;
  box14b_tipped_occupation_codes: string[];
  sources: Box12SourceEntry[];
}

export interface Box12CsvPreviewRow {
  employee_name: string;
  tax_year: number;
  source_scope: Box12SourceScope;
  source_reference: string;
  source_reported_tips: number | null;
  source_overtime_info: string;
  native_tp: number | null;
  reviewed_tp: number | null;
  effective_tp: number;
  uses_unresolved_tip_fallback: boolean;
  native_tt: number | null;
  reviewed_tt: number | null;
  effective_tt: number;
  status: 'resolved' | 'unresolved' | 'stale';
  tip_wage_misclassification?: boolean;
  coverage_note?: string | null;
  classification_method: string | null;
  evidence_reference: string | null;
  reviewed_by: string | null;
  reviewed_at: string | null;
}

export interface Box12ClassificationsWorkspace {
  tax_year: number;
  can_review: boolean;
  methods: Box12MethodOption[];
  summary: {
    employee_count: number;
    unresolved_tip_employees: number;
    unresolved_overtime_employees: number;
    tip_wage_misclassification_employees?: number;
    missing_box14b_employees?: number;
    stale_classification_count: number;
    total_box12_tp: number;
    total_box12_tt: number;
  };
  employees: Box12EmployeeRow[];
  csv_preview_rows: Box12CsvPreviewRow[];
}

export interface Box12ClassificationInput {
  tax_year: number;
  employee_id: number;
  source_scope: Box12SourceScope;
  payroll_item_id?: number | null;
  historical_paycheck_id?: number | null;
  historical_employee_ytd_balance_id?: number | null;
  cash_tips_reported: string | null;
  qualified_overtime_compensation: string | null;
  classification_method: Box12ClassificationMethod;
  evidence_reference: string;
  expected_source_digest: string;
  expected_proposal_digest?: string;
}

const basePath = '/admin/year_end/box12_classifications';

export const box12ClassificationsApi = {
  list: (companyId: number, year: number): Promise<{ data: Box12ClassificationsWorkspace }> =>
    apiClient.get<{ data: Box12ClassificationsWorkspace }>(basePath, { year }, { companyId }),
  upsert: (companyId: number, input: Box12ClassificationInput): Promise<{ data: Box12ClassificationRecord }> =>
    apiClient.post<{ data: Box12ClassificationRecord }>(basePath, { classification: input }, { companyId }),
  remove: (companyId: number, id: number): Promise<{ data: Box12ClassificationRecord }> =>
    apiClient.delete<{ data: Box12ClassificationRecord }>(`${basePath}/${id}`, { companyId }),
  downloadCsvPreview: (companyId: number, year: number): Promise<BlobDownload> =>
    apiClient.getBlobWithParams(`${basePath}/csv_preview`, { year }, { companyId }),
};
