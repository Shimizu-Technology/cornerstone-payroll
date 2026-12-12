import api, { ApiError } from '@/services/api';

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

export interface CertifiedPayrollClassificationInput {
  code?: string;
  name?: string;
  timekeeping_work_category_id?: number | null;
  guam_ccpwr_occupation_key?: string | null;
  status?: 'active' | 'archived';
}

const BASE = '/admin/certified_payroll';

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
  listClassifications(companyId: number, signal?: AbortSignal) {
    return api.get<CertifiedPayrollClassificationsResponse>(`${BASE}/classifications`, undefined, { companyId, signal });
  },
  createClassification(companyId: number, payload: CertifiedPayrollClassificationInput) {
    return api.post<{ classification: CertifiedPayrollClassificationRecord }>(`${BASE}/classifications`, payload, { companyId });
  },
  updateClassification(companyId: number, classificationId: number, payload: CertifiedPayrollClassificationInput) {
    return api.patch<{ classification: CertifiedPayrollClassificationRecord }>(`${BASE}/classifications/${classificationId}`, payload, { companyId });
  },
};
