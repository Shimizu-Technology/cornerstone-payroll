import api, { ApiError, getApiBaseUrl, readApiError, type BlobDownload } from '@/services/api';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import { supportToken } from '@/support/grant';
import { trackedFetch } from '@/lib/tracked-fetch';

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
  /** Whether the project page shows its portal export settings (payroll.certified_payroll.portal_exports, CP-2.2). */
  portal_exports_on?: boolean;
}

export type PortalType = 'custom_csv' | 'lcptracker' | 'emars';

export interface PortalClassificationMapping {
  portal_craft: string;
  portal_classification?: string;
}

export interface PortalMappingRecord {
  id: number;
  project_id: number;
  portal_type: PortalType;
  portal_label: string;
  format_key: string | null;
  portal_project_code: string | null;
  portal_contractor_id: string | null;
  max_rows_per_file: number;
  /** Classification id (as a string) -> portal craft and classification. */
  classification_mappings: Record<string, PortalClassificationMapping>;
  /** The report's "Other" deduction name -> portal deduction code. */
  deduction_mappings: Record<string, string>;
  include_pii: boolean;
  pii_opted_in_at: string | null;
  pii_opted_in_by_name: string | null;
  /** Sent back with a change so the server saves only over the settings the operator saw. */
  lock_version: number;
  updated_at: string;
}

export interface PortalMappingOptions {
  portals: { portal_type: PortalType; label: string; available: boolean; format_key: string | null; pii_opt_in: boolean; unavailable_reason: string | null }[];
  classifications: { id: number; code: string; name: string; status: string }[];
  deduction_labels: string[];
  default_max_rows_per_file: number;
  max_rows_per_file_limit: number;
}

export interface PortalMappingsResponse {
  can_manage: boolean;
  /** Form I-9 verification access (admins only): needed to turn on personal details. */
  can_include_pii: boolean;
  options: PortalMappingOptions;
  mappings: PortalMappingRecord[];
}

export interface PortalMappingInput {
  portal_type?: PortalType;
  portal_project_code?: string | null;
  portal_contractor_id?: string | null;
  max_rows_per_file?: number;
  classification_mappings?: Record<string, PortalClassificationMapping>;
  deduction_mappings?: Record<string, string>;
  include_pii?: boolean;
  pii_acknowledged?: boolean;
  lock_version?: number;
}

export interface PortalExportsSummary {
  on: boolean;
  mappings: { portal_type: PortalType; label: string; available: boolean; max_rows_per_file: number; include_pii: boolean }[];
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
/** CP-1.5 weekly certified payroll reports. */
export type CertifiedReportStatus = 'draft' | 'ready_for_signature' | 'signed' | 'submitted' | 'superseded';
/** reported: has a live report; ready: committed work to report; waiting: a payroll isn't committed;
 * no_work_needed: an ended idle week the project files No Work reports for; not_ready: can't be reported yet;
 * blocked_correction: a correction on its paycheck has a shape a report can't show (support reviews it);
 * waiting_on_earlier: an earlier week the project could report hasn't ended yet, since reports go in week order.
 * A reported week's message says when its report needs a revision (CP-1.8b). */
export type CertifiedReportWeekState = 'reported' | 'ready' | 'waiting' | 'no_work_needed' | 'not_ready' | 'blocked_correction' | 'waiting_on_earlier';

export interface CertifiedReportWdReference {
  regime_key: CertifiedPayrollRegimeKey;
  wd_number: string;
  modification_number: string;
}

export interface CertifiedReportWeek {
  week_starting_on: string;
  week_ending_on: string;
  /** The dates the week holds; narrower than the 7-day frame only for a workweek-change week. */
  first_day: string;
  last_day: string;
  /** True when a workweek change left the week fewer than 7 dates, contiguous or not. */
  partial: boolean;
  /** The dates the week holds, as runs of consecutive days. */
  held_ranges: { start: string; end: string }[];
  state: CertifiedReportWeekState;
  message: string | null;
  report_id: number | null;
  report_label: string | null;
}

export interface CertifiedReportTotals {
  workers: number;
  rows: number;
  st_hours: string;
  ot_hours: string;
  fringe_credit_total: string;
  cash_in_lieu_total: string;
  project_gross: string;
}

export interface CertifiedReportRow {
  entry_number: number;
  employee_id: number;
  worker_name: string;
  classification_id: number;
  classification_code: string;
  classification_name: string;
  apprentice: boolean;
  apprentice_level: string | null;
  daily: { date: string; st_hours: string; ot_hours: string }[];
  st_hours: string;
  ot_hours: string;
  basic_rate: string;
  basic_rate_display: string;
  ot_rate: string | null;
  ot_rate_display: string | null;
  cash_in_lieu_total: string;
  fringe_credit_total: string;
  project_gross: string;
  wd_references: CertifiedReportWdReference[];
}

export interface CertifiedReportWorker {
  employee_id: number;
  worker_name: string;
  worker_identifier: string;
  all_work: {
    /** The pay period of each paycheck counted. A paycheck that spans two workweeks shows in full on both weeks' reports. */
    paycheck_covers: { start_date: string; end_date: string; pay_date: string }[];
    gross: string;
    net: string;
    other_net_additions: string;
    deductions: {
      withholding_tax: string;
      social_security_tax: string;
      medicare_tax: string;
      other: { label: string; amount: string }[];
      total: string;
    };
    /** CP-1.8b: the supplemental corrections counted in the figures above (their deltas), when there are any. */
    corrections?: { payroll_item_id: number; corrects_payroll_item_id: number; pay_date: string; gross: string; total_deductions: string; net: string }[];
  };
}

export interface CertifiedReportSnapshot {
  days: string[];
  rows: CertifiedReportRow[];
  workers: CertifiedReportWorker[];
  totals: CertifiedReportTotals;
  wd_references?: CertifiedReportWdReference[];
}

/** CP-1.8b: correction (the pay changed: void and replace, or a supplemental correction) or non_money (labels or the statement). */
export type CertifiedRevisionKind = 'correction' | 'non_money';

/** A non-money revision's label corrections. Nothing else is accepted: amounts never change in one. */
export interface CertifiedRevisionLabels {
  classifications?: { classification_id: number; code: string; name: string }[];
  wd_modifications?: (CertifiedReportWdReference & { corrected_modification_number: string })[];
  worker_identifiers?: { employee_id: number; worker_identifier: string }[];
}

export interface CertifiedReportRecord {
  id: number;
  project_id: number;
  project_code: string;
  label: string;
  payroll_sequence_number: number;
  revision_number: number;
  revision_reason: string | null;
  supersedes_report_id: number | null;
  week_starting_on: string;
  week_ending_on: string;
  no_work_performed: boolean;
  final_report: boolean;
  status: CertifiedReportStatus;
  wd_references: CertifiedReportWdReference[];
  totals: CertifiedReportTotals | null;
  snapshot_sha256: string;
  built_at: string;
  built_by_name: string | null;
  ready_at: string | null;
  ready_by_name: string | null;
  /** Changes with every write; actions send it back so the server acts only on the report the operator saw. */
  version: string;
  /** Set on a late report: numbered after a later week's report (submitted late, not renumbered). */
  late_after_report_id: number | null;
  late_note: string | null;
  /** CP-1.8b: the kind of revision (null on revision 0), and the "Revised" note the form carries. */
  revision_kind?: CertifiedRevisionKind | null;
  revision_note?: string | null;
  /** Why the pay on this live report no longer matches committed payroll (a void, a reversal, a supplemental correction), or null. */
  correction_notice?: string | null;
  /** The form a PDF download is drawn on (CP-1.6), e.g. wh347_2025_01. */
  pdf_format?: string;
  /** Why the WH-347 can't be downloaded (built before its display fields were frozen: rebuild it), or null. */
  pdf_unavailable_reason?: string | null;
  /** Why the report can't be exported to a portal file (a replaced revision, or an old snapshot), or null (CP-2.2). */
  export_unavailable_reason?: string | null;
  /** Detail only: whether a rebuild now would differ, and why it can't be built when it can't. */
  stale?: boolean;
  message?: string;
  snapshot?: CertifiedReportSnapshot;
  /** Detail only (CP-1.8b): a stale revision draft's money digest after a rebuild, sent back to switch its kind. */
  conversion_sha256?: string | null;
  /** Detail only: the live report on the next later week, which keeps this one from being Final (by week order). */
  later_report_label?: string | null;
  /** The Statement of Compliance signature (CP-1.7), once the report is signed. */
  signature?: CertifiedReportSignature | null;
}

export interface CertifiedReportSignature {
  id: number;
  signing_method: 'electronic' | 'wet';
  signer_name: string;
  signer_title: string;
  signed_at: string;
  statement_boxes: boolean[];
  box5_fringe_benefits: boolean;
  form_version: string;
  payload_sha256: string;
  pdf_sha256: string;
  pdf_content_type: string;
}

/** What the signing step shows: the statement, the boxes the draft marks and who may sign. */
export interface CertifiedSigningCeremony {
  version: string;
  digest: string;
  intro: string;
  boxes: string[];
  warning: string;
  notice: string;
  default_boxes: boolean[];
  /** The payroll pays fringe benefits (cash in lieu or a plan credit), so Box 5 must stay marked. */
  box5_required: boolean;
  copeland_guard: boolean;
  /** The caller's own designation, or null when they are not a certifying official. */
  official: { id: number; name: string; title: string } | null;
  max_name_length: number;
  step_up_minutes: number;
}

export interface CertifiedSignInput {
  version: string;
  ceremony_version: string;
  ceremony_digest: string;
  typed_name: string;
  title: string;
  box5: boolean;
  attested: boolean;
}

export interface CertifyingOfficialRecord {
  id: number;
  user_id: number;
  name: string;
  title: string;
  phone: string;
  email: string;
  active: boolean;
  designated_at: string;
  designated_by_name: string | null;
  revoked_at: string | null;
  revoked_by_name: string | null;
  is_you: boolean;
}

export interface CertifyingOfficialsResponse {
  officials: CertifyingOfficialRecord[];
  candidates: { id: number; name: string }[];
}

export interface CertifyingOfficialInput {
  user_id: number;
  title: string;
  phone: string;
  email: string;
}

export interface CertifiedReportsResponse {
  can_manage: boolean;
  projects: { id: number; code: string; name: string; status: CertifiedPayrollProjectStatus; requires_no_work_reports: boolean }[];
  project: {
    id: number; code: string; name: string; status: CertifiedPayrollProjectStatus; requires_no_work_reports: boolean;
    next_payroll_sequence_number: number; starts_on: string | null;
  } | null;
  weeks: CertifiedReportWeek[];
  reports: CertifiedReportRecord[];
  /** Portal exports (CP-2.2): off unless the child switch is on; then the portals this project is set up for. */
  portal_exports?: PortalExportsSummary;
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
  listReports(companyId: number, projectId: number | null, signal?: AbortSignal): Promise<CertifiedReportsResponse> {
    return api.get<CertifiedReportsResponse>(`${BASE}/reports`, projectId === null ? undefined : { project_id: projectId }, { companyId, signal });
  },
  getReport(companyId: number, reportId: number, signal?: AbortSignal): Promise<{ can_manage: boolean; report: CertifiedReportRecord }> {
    return api.get<{ can_manage: boolean; report: CertifiedReportRecord }>(`${BASE}/reports/${reportId}`, undefined, { companyId, signal });
  },
  /** Builds the next numbered report for the week (a No Work report when the week has no covered work). */
  buildReport(companyId: number, projectId: number, weekStartingOn: string): Promise<{ report: CertifiedReportRecord }> {
    return api.post<{ report: CertifiedReportRecord }>(`${BASE}/reports`, { project_id: projectId, week_starting_on: weekStartingOn }, { companyId });
  },
  setReportFinal(companyId: number, reportId: number, finalReport: boolean, version: string): Promise<{ report: CertifiedReportRecord }> {
    return api.patch<{ report: CertifiedReportRecord }>(`${BASE}/reports/${reportId}`, { final_report: finalReport, version }, { companyId });
  },
  /** The report on Form WH-347; every page says DRAFT until the report is signed. */
  downloadReportPdf(companyId: number, reportId: number): Promise<BlobDownload> {
    return api.getBlobWithParams(`${BASE}/reports/${reportId}/pdf`, undefined, { companyId });
  },
  /** The report as a portal upload file: one CSV, or a ZIP of parts when the week has more rows than a file may hold. */
  exportReport(companyId: number, reportId: number, portalType: PortalType): Promise<BlobDownload> {
    return api.getBlobWithParams(`${BASE}/reports/${reportId}/export`, { portal_type: portalType }, { companyId });
  },
  listPortalMappings(companyId: number, projectId: number, signal?: AbortSignal): Promise<PortalMappingsResponse> {
    return api.get<PortalMappingsResponse>(`${BASE}/projects/${projectId}/portal_mappings`, undefined, { companyId, signal });
  },
  createPortalMapping(companyId: number, projectId: number, payload: PortalMappingInput): Promise<{ mapping: PortalMappingRecord }> {
    return api.post<{ mapping: PortalMappingRecord }>(`${BASE}/projects/${projectId}/portal_mappings`, payload, { companyId });
  },
  updatePortalMapping(companyId: number, projectId: number, mappingId: number, payload: PortalMappingInput): Promise<{ mapping: PortalMappingRecord }> {
    return api.patch<{ mapping: PortalMappingRecord }>(`${BASE}/projects/${projectId}/portal_mappings/${mappingId}`, payload, { companyId });
  },
  reportAction(companyId: number, reportId: number, action: 'rebuild' | 'ready' | 'reopen', version: string): Promise<{ report: CertifiedReportRecord }> {
    return api.post<{ report: CertifiedReportRecord }>(`${BASE}/reports/${reportId}/${action}`, { version }, { companyId });
  },
  /** A stale revision draft rebuilt as the other kind (CP-1.8b), bound to the version and money digest the operator saw. */
  rebuildAsKind(companyId: number, reportId: number, version: string, convertTo: CertifiedRevisionKind, conversionSha256: string): Promise<{ report: CertifiedReportRecord }> {
    return api.post<{ report: CertifiedReportRecord }>(`${BASE}/reports/${reportId}/rebuild`, { version, convert_to: convertTo, conversion_sha256: conversionSha256 }, { companyId });
  },
  /** A new revision of a signed or submitted report (CP-1.8b). It needs a new signature. */
  reviseReport(companyId: number, reportId: number, payload: { version: string; reason: string; kind: CertifiedRevisionKind; labels?: CertifiedRevisionLabels }): Promise<{ report: CertifiedReportRecord }> {
    return api.post<{ report: CertifiedReportRecord }>(`${BASE}/reports/${reportId}/revise`, payload, { companyId });
  },
  getSigningCeremony(companyId: number, reportId: number, signal?: AbortSignal): Promise<{ ceremony: CertifiedSigningCeremony }> {
    return api.get<{ ceremony: CertifiedSigningCeremony }>(`${BASE}/reports/${reportId}/ceremony`, undefined, { companyId, signal });
  },
  /** The signed original exactly as stored at signing; still available after a revision supersedes the report. */
  downloadSignedReportPdf(companyId: number, reportId: number): Promise<BlobDownload> {
    return api.getBlobWithParams(`${BASE}/reports/${reportId}/signed_pdf`, undefined, { companyId });
  },
  /** The DRAFT WH-347 to print and sign in ink (ready for signature only). */
  downloadWetSignaturePdf(companyId: number, reportId: number): Promise<BlobDownload> {
    return api.getBlobWithParams(`${BASE}/reports/${reportId}/wet_signature_pdf`, undefined, { companyId });
  },
  listCertifyingOfficials(companyId: number, signal?: AbortSignal): Promise<CertifyingOfficialsResponse> {
    return api.get<CertifyingOfficialsResponse>(`${BASE}/certifying_officials`, undefined, { companyId, signal });
  },
  designateCertifyingOfficial(companyId: number, payload: CertifyingOfficialInput): Promise<{ official: CertifyingOfficialRecord }> {
    return api.post<{ official: CertifyingOfficialRecord }>(`${BASE}/certifying_officials`, payload, { companyId });
  },
  revokeCertifyingOfficial(companyId: number, officialId: number): Promise<{ official: CertifyingOfficialRecord }> {
    return api.delete<{ official: CertifyingOfficialRecord }>(`${BASE}/certifying_officials/${officialId}`, { companyId });
  },
};

/**
 * Raw signing requests carrying the given session token, for
 * useOptionalStepUpRequest: signing needs a fresh second factor, so when the
 * API asks for one, Clerk prompts and the request goes out again.
 */
export function sendSignReportRequest(token: string, companyId: number, reportId: number, body: CertifiedSignInput): Promise<Response> {
  return sendPayrollApprovalRequest(token, companyId, `${BASE}/reports/${reportId}/sign`, 'POST', body);
}

export function sendWetSignatureRequest(token: string, companyId: number, reportId: number, body: CertifiedSignInput, file: File): Promise<Response> {
  if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));

  const form = new FormData();
  Object.entries(body).forEach(([key, value]) => form.append(key, String(value)));
  form.append('file', file);
  return trackedFetch(`${getApiBaseUrl()}${BASE}/reports/${reportId}/wet_signature`, {
    method: 'POST',
    cache: 'no-store',
    redirect: 'error',
    headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), 'X-Company-Id': String(companyId) },
    body: form,
  });
}

/** The signed report from a signing response, or the API's error. */
export async function readSignResponse(response: Response): Promise<{ report: CertifiedReportRecord; signature: CertifiedReportSignature }> {
  if (!response.ok) throw await readApiError(response, { notifyMfa: false });
  return response.json() as Promise<{ report: CertifiedReportRecord; signature: CertifiedReportSignature }>;
}
