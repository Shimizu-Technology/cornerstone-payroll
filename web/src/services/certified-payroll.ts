import api, { ApiError, type BlobDownload } from '@/services/api';

export type CertifiedPayrollRegimeKey = 'federal_dbra' | 'govguam_5gca_5801' | 'govguam_ch55' | 'guam_h2b_ccpwr';
export type CertifiedPayrollProjectStatus = 'active' | 'completed' | 'archived';
export type ContractorRole = 'prime' | 'subcontractor';
export type WeightedOtFloorMode = 'per_classification_wd_floor' | 'weekly_weighted_only';
export type ExcessCashFringeOtTreatment = 'include_full_cash_rate' | 'exclude_up_to_wd_fringe';
export type SubmissionChannel =
  | 'wh347_pdf' | 'lcptracker_csv' | 'emars_csv' | 'custom_csv' | 'both_pdf_and_portal' | 'govguam_invoice_certification';

export interface CertifiedPayrollRegime {
  id: number;
  project_id: number;
  regime_key: CertifiedPayrollRegimeKey;
  regime_label: string;
  paid_holidays_per_year_required: number;
  effective_on: string;
  ends_on: string | null;
  /** False for the H-2B layer, which takes its rates from the Guam CCPWR schedule. */
  takes_wage_determination: boolean;
  /** A layer with any wage determination can't be removed, only ended. */
  wage_determination_count: number;
}

export interface CertifiedPayrollProjectRecord {
  id: number;
  code: string;
  name: string;
  status: CertifiedPayrollProjectStatus;
  timekeeping_site_id: number | null;
  timekeeping_site_name: string | null;
  contractor_role: ContractorRole;
  contract_number: string | null;
  subcontract_number: string | null;
  prime_contractor_name: string | null;
  contracting_agency_name: string | null;
  project_location: string | null;
  cwhssa_applicable: boolean;
  weighted_ot_floor_mode: WeightedOtFloorMode;
  excess_cash_fringe_ot_treatment: ExcessCashFringeOtTreatment;
  ccpwr_offsets_fringe: boolean;
  submission_channel: SubmissionChannel;
  requires_no_work_reports: boolean;
  starts_on: string | null;
  subcontract_completed_on: string | null;
  prime_contract_completed_on: string | null;
  next_payroll_sequence_number: number;
  archived_at: string | null;
  regimes: CertifiedPayrollRegime[];
}

export interface CertifiedPayrollClassificationRecord {
  id: number;
  code: string;
  name: string;
  status: 'active' | 'archived';
  timekeeping_work_category_id: number | null;
  timekeeping_work_category_name: string | null;
  guam_ccpwr_occupation_key: string | null;
  archived_at: string | null;
}

export type WdSourceType = 'sam_dba' | 'sam_sca_govguam' | 'gdol_ch55';
export type WdConstructionType = 'building' | 'heavy' | 'highway' | 'residential' | 'multi' | 'service_procurement';
export type WdChangeReason = 'initial_award' | 'option_exercise' | 'annual_anniversary' | 'renewal' | 'scope_modification' | 'conformance';
export type ConformanceStatus = 'none' | 'pending_dol' | 'approved' | 'denied';

export interface WdRateRecord {
  id: number;
  wage_determination_id: number;
  classification_id: number;
  classification_code: string;
  classification_name: string;
  classification_archived: boolean;
  /** Dollars per hour as a plain decimal string, for example "11.45". */
  basic_hourly_rate: string;
  fringe_hourly_rate: string;
  is_conformance: boolean;
  conformance_sf1444_status: ConformanceStatus;
  conformance_retroactive_from: string | null;
}

export interface WageDeterminationRecord {
  id: number;
  project_id: number;
  project_regime_id: number;
  label: string;
  wd_number: string;
  modification_number: string;
  wd_source_type: WdSourceType;
  construction_type: WdConstructionType | null;
  effective_on: string;
  ends_on: string | null;
  change_reason: WdChangeReason;
  source_url: string | null;
  document: { filename: string; byte_size: number; sha256: string; uploaded_at: string | null } | null;
  rates: WdRateRecord[];
}

export interface WageDeterminationsResponse {
  can_manage: boolean;
  wage_determinations: WageDeterminationRecord[];
  /** Active classifications, for choosing a rate's trade. */
  classifications: CertifiedPayrollClassificationRecord[];
}

export interface WageDeterminationInput {
  project_regime_id?: number;
  wd_number?: string;
  modification_number?: string;
  construction_type?: WdConstructionType | null;
  effective_on?: string;
  ends_on?: string | null;
  change_reason?: WdChangeReason;
  source_url?: string | null;
}

export interface WdRateInput {
  classification_id?: number;
  basic_hourly_rate?: string;
  fringe_hourly_rate?: string;
  is_conformance?: boolean;
  conformance_sf1444_status?: ConformanceStatus;
  conformance_retroactive_from?: string | null;
}

export type RateImportAction = 'add' | 'update' | 'unchanged' | null;

export interface RateImportRow {
  line: number;
  classification_id: number | null;
  classification_code: string | null;
  classification_name: string | null;
  action: RateImportAction;
  error: string | null;
  basic_hourly_rate: string | null;
  fringe_hourly_rate: string | null;
  previous_basic_hourly_rate: string | null;
  previous_fringe_hourly_rate: string | null;
}

export interface RateImportPreview {
  can_import: boolean;
  counts: { add: number; update: number; unchanged: number };
  errors: Array<{ line: number; message: string }>;
  rows: RateImportRow[];
}

export interface CertifiedPayrollOptions {
  regimes: Array<{
    key: CertifiedPayrollRegimeKey;
    label: string;
    requires_weekly_pay: boolean | null;
    excess_cash_offsets_fringe_allowed: boolean | null;
    paid_holidays_per_year: number | null;
  }>;
  sites: Array<{ id: number; name: string; code: string | null }>;
  work_categories: Array<{ id: number; name: string; code: string | null }>;
  defaults: {
    weighted_ot_floor_mode: WeightedOtFloorMode;
    excess_cash_fringe_ot_treatment: ExcessCashFringeOtTreatment;
    ccpwr_offsets_fringe: boolean;
  };
}

export interface CertifiedPayrollProjectsResponse {
  can_manage: boolean;
  options: CertifiedPayrollOptions;
  projects: CertifiedPayrollProjectRecord[];
}

export interface CertifiedPayrollProjectResponse {
  can_manage: boolean;
  options: CertifiedPayrollOptions;
  project: CertifiedPayrollProjectRecord;
}

export interface CertifiedPayrollClassificationsResponse {
  can_manage: boolean;
  options: CertifiedPayrollOptions;
  classifications: CertifiedPayrollClassificationRecord[];
}

export type CertifiedPayrollProjectInput = Partial<Omit<CertifiedPayrollProjectRecord, 'id' | 'regimes' | 'timekeeping_site_name' | 'archived_at'>>;

export interface CertifiedPayrollRegimeInput {
  regime_key?: CertifiedPayrollRegimeKey;
  effective_on: string;
  ends_on?: string | null;
  paid_holidays_per_year_required?: number;
}

export type CopelandCategory = 'statutory' | 'permitted_3_5' | 'dol_approved_3_6' | 'restricted' | 'unclassified';

export interface CopelandEmployeeDeduction {
  id: number;
  employee_name: string;
  active: boolean;
  written_authorization_on_file_on: string | null;
}

export interface CopelandDeductionType {
  id: number;
  name: string;
  category: string;
  sub_category: string | null;
  active: boolean;
  copeland_category: CopelandCategory;
  written_authorization_required: boolean;
  dol_approval_reference: string | null;
  dol_approval_expires_on: string | null;
  suggestion: { category: CopelandCategory; written_authorization_required?: boolean; reason: string } | null;
  employee_deductions: CopelandEmployeeDeduction[];
}

export interface CopelandDeductionsResponse {
  can_manage: boolean;
  categories: CopelandCategory[];
  deduction_types: CopelandDeductionType[];
}

export interface CopelandDeductionTypeInput {
  copeland_category: CopelandCategory;
  written_authorization_required: boolean;
  dol_approval_reference: string | null;
  dol_approval_expires_on: string | null;
}

export interface CertifiedPayrollClassificationInput {
  code?: string;
  name?: string;
  timekeeping_work_category_id?: number | null;
  guam_ccpwr_occupation_key?: string | null;
  status?: 'active' | 'archived';
}

/** A pay period as the certified hours screen lists it. */
export interface HoursPayPeriod {
  id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  status: string;
  voided: boolean;
  correction_run: boolean;
  /** False once the period is approved, committed or voided: its hours are locked. */
  open: boolean;
  days: number;
  locked_message: string | null;
}

/** One saved line of certified hours, in day order. */
export interface CertifiedTimeEntry {
  id: number;
  employee_id: number;
  work_date: string;
  workweek_started_on: string;
  sequence_in_day: number;
  start_time: string | null;
  started_at: string | null;
  project_id: number | null;
  project_code: string | null;
  classification_id: number | null;
  classification_name: string | null;
  /** The employee's pay rate these hours are paid at; null for their single active rate or hourly rate. */
  employee_wage_rate_id: number | null;
  hours_worked: string;
  source_type: 'native_timekeeping' | 'foreman_sheet' | 'manual_entry' | 'csv_import' | 'external_time_tracking';
}

export interface HoursChoice {
  id: number;
  code: string;
  name: string;
  status: string;
}

export interface CertifiedHoursResponse {
  can_manage: boolean;
  pay_periods: HoursPayPeriod[];
  pay_period: HoursPayPeriod | null;
  workweek: { starts_on_weekday: number; timezone: string } | null;
  employees: { id: number; name: string; employment_type: string; wage_rates: HoursWageRate[] }[];
  projects: HoursChoice[];
  classifications: HoursChoice[];
  entries: CertifiedTimeEntry[];
  /** A missing rate doesn't stop a save; it blocks approval later. */
  warnings: { entry_id: number; message: string }[];
  /** Pay periods that split a workweek, which certified hours can't be approved on (null when aligned). */
  schedule_alignment_warning: string | null;
}

/** One of an employee's pay rates a line of certified hours can name. */
export interface HoursWageRate {
  id: number;
  label: string;
  rate: string | null;
  active: boolean;
  is_primary: boolean;
}

/** One grid line as sent: sequence_in_day is its place among that day's lines. */
export interface CertifiedTimeEntryInput {
  work_date: string;
  sequence_in_day: number;
  start_time: string | null;
  project_id: number | null;
  classification_id: number | null;
  employee_wage_rate_id: number | null;
  hours_worked: string;
}

export interface LineProblem {
  line: number;
  message: string;
}

export interface HoursImportRow {
  line: number;
  employee_id: number | null;
  employee_name: string | null;
  work_date: string | null;
  sequence_in_day: number | string | null;
  start_time: string | null;
  project_code: string | null;
  classification_name: string | null;
  hours_worked: string;
  errors: string[];
  warnings: string[];
}

export interface HoursImportPreview {
  can_import: boolean;
  counts: { lines: number; employees: number; existing_entries: number };
  errors: string[];
  line_errors: LineProblem[];
  warnings: LineProblem[];
  rows: HoursImportRow[];
}

const BASE = '/admin/certified_payroll';

/** Certified hours still on an open payroll, for the recovery controls (§5.6). */
export interface CertifiedHoursRecoveryRow {
  pay_period_id: number;
  start_date: string;
  end_date: string;
  status: string;
  employee_id: number;
  name: string;
  hours: string;
  payroll_item_id: number | null;
  /** none: no paycheck yet; certified: paid from certified hours, so it needs Reset; ordinary: paid ordinarily. */
  paycheck: 'none' | 'ordinary' | 'certified';
}
const wdPath = (projectId: number, wdId?: number): string => `${BASE}/projects/${projectId}/wage_determinations${wdId === undefined ? '' : `/${wdId}`}`;

/** The server answers 403 with this code on every endpoint while the module is off for the company. */
export function isCertifiedPayrollOff(problem: unknown): boolean {
  if (!(problem instanceof ApiError) || problem.status !== 403) return false;
  const data = problem.data;
  return typeof data === 'object' && data !== null && (data as { code?: unknown }).code === 'module_off';
}

export const certifiedPayrollApi = {
  listProjects(companyId: number, signal?: AbortSignal) {
    return api.get<CertifiedPayrollProjectsResponse>(`${BASE}/projects`, undefined, { companyId, signal });
  },
  getProject(companyId: number, projectId: number, signal?: AbortSignal) {
    return api.get<CertifiedPayrollProjectResponse>(`${BASE}/projects/${projectId}`, undefined, { companyId, signal });
  },
  createProject(companyId: number, payload: CertifiedPayrollProjectInput) {
    return api.post<{ project: CertifiedPayrollProjectRecord }>(`${BASE}/projects`, payload, { companyId });
  },
  updateProject(companyId: number, projectId: number, payload: CertifiedPayrollProjectInput) {
    return api.patch<{ project: CertifiedPayrollProjectRecord }>(`${BASE}/projects/${projectId}`, payload, { companyId });
  },
  addRegime(companyId: number, projectId: number, payload: CertifiedPayrollRegimeInput) {
    return api.post<{ regime: CertifiedPayrollRegime }>(`${BASE}/projects/${projectId}/regimes`, payload, { companyId });
  },
  updateRegime(companyId: number, projectId: number, regimeId: number, payload: Partial<CertifiedPayrollRegimeInput>) {
    return api.patch<{ regime: CertifiedPayrollRegime }>(`${BASE}/projects/${projectId}/regimes/${regimeId}`, payload, { companyId });
  },
  removeRegime(companyId: number, projectId: number, regimeId: number) {
    return api.delete<void>(`${BASE}/projects/${projectId}/regimes/${regimeId}`, { companyId });
  },
  listWageDeterminations(companyId: number, projectId: number, signal?: AbortSignal): Promise<WageDeterminationsResponse> {
    return api.get<WageDeterminationsResponse>(wdPath(projectId), undefined, { companyId, signal });
  },
  createWageDetermination(companyId: number, projectId: number, payload: WageDeterminationInput): Promise<{ wage_determination: WageDeterminationRecord }> {
    return api.post<{ wage_determination: WageDeterminationRecord }>(wdPath(projectId), payload, { companyId });
  },
  updateWageDetermination(companyId: number, projectId: number, wdId: number, payload: WageDeterminationInput): Promise<{ wage_determination: WageDeterminationRecord }> {
    return api.patch<{ wage_determination: WageDeterminationRecord }>(wdPath(projectId, wdId), payload, { companyId });
  },
  uploadWageDeterminationDocument(companyId: number, projectId: number, wdId: number, file: File): Promise<{ wage_determination: WageDeterminationRecord }> {
    const form = new FormData();
    form.append('file', file);
    return api.postForm<{ wage_determination: WageDeterminationRecord }>(`${wdPath(projectId, wdId)}/document`, form, { companyId });
  },
  downloadWageDeterminationDocument(companyId: number, projectId: number, wdId: number): Promise<BlobDownload> {
    return api.getBlobWithParams(`${wdPath(projectId, wdId)}/document`, undefined, { companyId });
  },
  addRate(companyId: number, projectId: number, wdId: number, payload: WdRateInput): Promise<{ rate: WdRateRecord }> {
    return api.post<{ rate: WdRateRecord }>(`${wdPath(projectId, wdId)}/rates`, payload, { companyId });
  },
  updateRate(companyId: number, projectId: number, wdId: number, rateId: number, payload: WdRateInput): Promise<{ rate: WdRateRecord }> {
    return api.patch<{ rate: WdRateRecord }>(`${wdPath(projectId, wdId)}/rates/${rateId}`, payload, { companyId });
  },
  removeRate(companyId: number, projectId: number, wdId: number, rateId: number): Promise<void> {
    return api.delete<void>(`${wdPath(projectId, wdId)}/rates/${rateId}`, { companyId });
  },
  /** Reads and checks pasted rates without saving anything. */
  previewRateImport(companyId: number, projectId: number, wdId: number, text: string): Promise<{ import: RateImportPreview; committed: false }> {
    return api.post<{ import: RateImportPreview; committed: false }>(`${wdPath(projectId, wdId)}/rates/import`, { text }, { companyId });
  },
  /** Saves every row, or none when any row has an error. */
  commitRateImport(companyId: number, projectId: number, wdId: number, text: string): Promise<{ import: RateImportPreview; committed: true; wage_determination: WageDeterminationRecord }> {
    return api.post<{ import: RateImportPreview; committed: true; wage_determination: WageDeterminationRecord }>(
      `${wdPath(projectId, wdId)}/rates/import`, { text, commit: true }, { companyId },
    );
  },
  listClassifications(companyId: number, signal?: AbortSignal) {
    return api.get<CertifiedPayrollClassificationsResponse>(`${BASE}/classifications`, undefined, { companyId, signal });
  },
  createClassification(companyId: number, payload: CertifiedPayrollClassificationInput) {
    return api.post<{ classification: CertifiedPayrollClassificationRecord }>(`${BASE}/classifications`, payload, { companyId });
  },
  updateClassification(companyId: number, classificationId: number, payload: CertifiedPayrollClassificationInput) {
    return api.patch<{ classification: CertifiedPayrollClassificationRecord }>(`${BASE}/classifications/${classificationId}`, payload, { companyId });
  },
  listDeductions(companyId: number, signal?: AbortSignal) {
    return api.get<CopelandDeductionsResponse>(`${BASE}/deductions`, undefined, { companyId, signal });
  },
  updateDeduction(companyId: number, deductionTypeId: number, payload: CopelandDeductionTypeInput) {
    return api.patch<{ deduction_type: CopelandDeductionType }>(`${BASE}/deductions/${deductionTypeId}`, payload, { companyId });
  },
  recordDeductionAuthorization(companyId: number, employeeDeductionId: number, onFileOn: string | null) {
    return api.patch<{ employee_deduction: CopelandEmployeeDeduction }>(
      `${BASE}/deduction_authorizations/${employeeDeductionId}`, { written_authorization_on_file_on: onFileOn }, { companyId },
    );
  },
  listHours(companyId: number, payPeriodId: number | null, signal?: AbortSignal): Promise<CertifiedHoursResponse> {
    return api.get<CertifiedHoursResponse>(`${BASE}/time_entries`, payPeriodId === null ? undefined : { pay_period_id: payPeriodId }, { companyId, signal });
  },
  /** Certified hours on open payrolls; answers with the switch on or off. */
  listHoursRecovery(companyId: number, signal?: AbortSignal): Promise<{ rows: CertifiedHoursRecoveryRow[]; can_manage: boolean }> {
    return api.get<{ rows: CertifiedHoursRecoveryRow[]; can_manage: boolean }>(`${BASE}/time_entries/recovery`, undefined, { companyId, signal });
  },
  /** Replaces one employee's lines on the pay period; an empty list clears them. */
  saveEmployeeHours(companyId: number, payPeriodId: number, employeeId: number, entries: CertifiedTimeEntryInput[]): Promise<CertifiedHoursResponse> {
    return api.put<CertifiedHoursResponse>(`${BASE}/time_entries/replace`, { pay_period_id: payPeriodId, employee_id: employeeId, entries }, { companyId });
  },
  /** Reads and checks pasted hours without saving anything. */
  previewHoursImport(companyId: number, payPeriodId: number, text: string): Promise<{ import: HoursImportPreview; committed: false }> {
    return api.post<{ import: HoursImportPreview; committed: false }>(`${BASE}/time_entries/import`, { pay_period_id: payPeriodId, text }, { companyId });
  },
  /** Saves every line, or none when any line has an error. */
  commitHoursImport(companyId: number, payPeriodId: number, text: string): Promise<CertifiedHoursResponse & { import: HoursImportPreview; committed: true }> {
    return api.post<CertifiedHoursResponse & { import: HoursImportPreview; committed: true }>(
      `${BASE}/time_entries/import`, { pay_period_id: payPeriodId, text, commit: true }, { companyId },
    );
  },
};
