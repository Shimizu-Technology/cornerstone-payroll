import api, { type BlobDownload } from './api';

// Client profitability (api/app/controllers/api/v1/admin/client_profitability_controller.rb).
// The report is organization-wide: requests carry the selected organization
// (X-Organization-Id, added by the API client) and never the selected
// client's X-Company-Id.
const NO_COMPANY = { companyId: null } as const;
const BASE = '/admin/client_profitability';

export type ReportPeriodMode = 'month' | 'quarter' | 'custom';
export type CostBasis = 'pay_date' | 'work_period';

export interface TaxConnection {
  connected: boolean;
  missing: string[];
  problem: string | null;
  tax_host: string | null;
}

export interface WorkHourImportStatus {
  id: number;
  status: 'queued' | 'running' | 'succeeded' | 'failed';
  trigger: 'manual' | 'scheduled';
  range_start: string;
  range_end: string;
  requested_by: string | null;
  created_at: string | null;
  started_at: string | null;
  finished_at: string | null;
  row_count: number;
  total_hours: string;
  pending_entries: number;
  denied_entries: number;
  open_clock_entries: number;
  error_code: string | null;
  error_message: string | null;
  /** Only on refreshes bounded by native-time switch dates (p2.07). */
  reconciliation?: TaxRefreshReconciliation;
}

/** Tax users whose rows a bounded refresh kept or held back, and over which dates. */
export interface TaxRefreshPersonTally { tax_user_id: number; rows: number; hours: string; from: string; through: string; name?: string }

export interface TaxRefreshReconciliation {
  mode: 'bounded';
  checked_at: string;
  company_switch_date: string | null;
  replaced_rows: number;
  inserted_rows: number;
  complete_user_ids: number[];
  kept_absent: TaxRefreshPersonTally[];
  kept_after_switch: TaxRefreshPersonTally[];
  held_after_switch: TaxRefreshPersonTally[];
}

export interface NamedOption { id: number; name: string }

export interface ProfitabilityOverview {
  connection: TaxConnection;
  settings: {
    practice_company_id: number | null;
    finance_book_id: number | null;
    effective_finance_book_id: number | null;
    tax_prep_service_names: string[];
    /** Where the report's toggles and period start; people can still change them per view. */
    default_cost_pending: boolean;
    default_spread_overhead: boolean;
    default_period: ReportPeriodMode;
    /** "Count pay by": pay date (matches the Annual Payroll Summary) or work period. */
    cost_basis: CostBasis;
  };
  options: { companies: NamedOption[]; finance_books: NamedOption[]; service_names: string[] };
  imports: WorkHourImportStatus[];
  has_hours: boolean;
  needs_linking: { clients: number; staff: number };
}

export interface LinkSuggestion {
  disposition: 'company' | 'recipient' | 'internal' | 'employee';
  company_id?: number;
  invoice_recipient_id?: number;
  employee_id?: number;
  label: string;
  match: 'exact' | 'similar' | 'internal';
}

export interface TaxClientEntry {
  tax_client_id: number;
  name: string;
  hours: string;
  last_worked_on: string | null;
  internal_in_tax: boolean;
  handled_automatically: boolean;
  link: {
    disposition: 'company' | 'recipient' | 'internal';
    company_id: number | null;
    company_name: string | null;
    invoice_recipient_id?: number | null;
    recipient_name?: string | null;
  } | null;
  suggestion: LinkSuggestion | null;
}

export interface TaxStaffEntry {
  tax_user_id: number;
  email: string | null;
  hours: string;
  link: { disposition: 'employee' | 'no_payroll'; employee_id: number | null; employee_name: string | null; in_practice_company: boolean } | null;
  suggestion: LinkSuggestion | null;
}

export interface LinkQueueData {
  clients: TaxClientEntry[];
  staff: TaxStaffEntry[];
  companies: NamedOption[];
  /** Invoice customers with no Payroll client (fees on their invoices count for the linked row). */
  recipients: NamedOption[];
  employees: Array<NamedOption & { status: string }>;
}

export interface ProfitabilityCategory { category: string; task: string | null; hours: string; pending_hours: string }

export type TimeSource = 'legacy' | 'native' | 'time_only';

export interface SourceHours { source: TimeSource; hours: string; pending_hours: string }

export interface ProfitabilityPerson {
  /** null for someone with only Payroll time and no Tax identity (person_key says who). */
  tax_user_id: number | null;
  name: string;
  linked: boolean;
  hours: string;
  approved_hours: string;
  pending_hours: string;
  cost: string;
  categories: ProfitabilityCategory[];
  /** Present once Payroll's own time is in use. */
  person_key?: string;
  sources?: SourceHours[];
}

export interface ServicePeriodHours {
  period_type: 'month' | 'quarter' | 'year' | null;
  period_start: string | null;
  label: string;
  hours: string;
  pending_hours: string;
}

export interface ProfitabilityLine {
  key: string;
  kind: 'company' | 'recipient' | 'overhead' | 'unlinked_client' | 'no_client' | 'time_only';
  company_id: number | null;
  invoice_recipient_id?: number | null;
  tax_client_id: number | null;
  name: string;
  hours: string;
  pending_hours: string;
  direct_cost: string;
  overhead_cost: string;
  cost: string;
  fees: string;
  tax_prep_fees: string;
  other_fees: string;
  margin: string;
  margin_percent: string | null;
  effective_rate: string | null;
  people: ProfitabilityPerson[];
  spread?: boolean;
  /** Present once Payroll's own time is in use. */
  service_periods?: ServicePeriodHours[];
}

export interface ProfitabilityTotals {
  hours: string;
  pending_hours: string;
  cost: string;
  fees: string;
  tax_prep_fees: string;
  other_fees: string;
  margin: string;
  margin_percent: string | null;
  effective_rate: string | null;
  /** Present once Payroll's own time is in use: hours left out of every total. */
  unresolved_hours?: string;
}

export type CoverageClassification = 'confirmed_legacy' | 'transition' | 'native' | 'missing';

export interface SwitchDate {
  id: number;
  subject_kind: 'company' | 'tax_user' | 'time_only_user';
  tax_user_id: number | null;
  user_id: number | null;
  effective_on: string;
  status: 'active' | 'retired';
  reason: string;
  set_by: string | null;
  set_at: string | null;
  retired_by: string | null;
  retired_at: string | null;
  retire_reason: string | null;
  name: string | null;
}

export interface UnresolvedItem {
  reason: 'tax_after_switch' | 'payroll_before_switch' | 'review_not_approved' | 'split_total_changed';
  label: string;
  person_key: string;
  name: string;
  source: TimeSource;
  hours: string;
  rows: number;
  from: string;
  through: string;
}

/** Across the time change (p2.07): one authority per person and date. */
export interface TimeSources {
  authority: { company_switch_date: string | null; legacy_through: string | null; boundaries: SwitchDate[] };
  sources: SourceHours[];
  unresolved: { hours: string; items: UnresolvedItem[] };
  corrections: {
    /** Corrections to Payroll time that reached the totals, with who made them and why. */
    payroll: Array<{
      kind?: 'work_lines' | 'clock_session';
      work_log_id: number | null;
      shift_id?: number | null;
      revision_number: number;
      work_date: string;
      name: string | null;
      reason?: string | null;
      actor?: string | null;
      recorded_at?: string | null;
    }>;
    payroll_count: number;
    tax_refresh: {
      import_id: number;
      finished_at: string | null;
      range_start: string;
      range_end: string;
      replaced_rows: number;
      inserted_rows: number;
      kept_absent: TaxRefreshPersonTally[];
      kept_after_switch: TaxRefreshPersonTally[];
      held_after_switch: TaxRefreshPersonTally[];
    } | null;
  };
  history: {
    open_items: number;
    months: Array<{ month: string; label: string; history_hours: string; feed_hours: string; difference: string }>;
  } | null;
}

export interface SwitchDatesData {
  available: boolean;
  practice_company: NamedOption | null;
  boundaries: SwitchDate[];
  phone_clock_on?: boolean;
  company_switch_date?: string | null;
  legacy_through?: string | null;
  subjects?: { tax_users: Array<{ tax_user_id: number; name: string }>; time_only_users: Array<{ user_id: number; name: string }> };
}

export interface ProfitabilityReport {
  period: { from: string; through: string; start_date: string; end_date: string; label: string };
  options: { cost_pending: boolean; spread_overhead: boolean; cost_basis: CostBasis };
  /** This report's cost next to the Annual Payroll Summary's for the same months. */
  cost_basis: { basis: CostBasis; cost: string; annual_payroll_summary_cost: string; difference: string };
  practice_company: NamedOption | null;
  finance_book: NamedOption | null;
  coverage: {
    missing_months: string[];
    missing_month_labels: string[];
    last_refreshed_at: string | null;
    pending_hours: string;
    /** Present once Payroll's own time is in use. */
    months?: Array<{ month: string; label: string; classification: CoverageClassification }>;
  };
  clients: ProfitabilityLine[];
  overhead: ProfitabilityLine | null;
  unassigned: ProfitabilityLine[];
  unlinked_fees: { fees: string; tax_prep_fees: string };
  unallocated_costs: Array<{ employee_id: number | null; name: string; reason: 'not_linked' | 'no_hours' | 'unlinked_adjustments'; cost: string }>;
  /** Imported paychecks with no employee: shown for reference, never in totals. */
  imported_pay_not_linked: { paycheck_count: number; cost: string };
  staff: Array<{
    key: string;
    tax_user_ids: number[];
    name: string;
    status: 'employee' | 'no_payroll' | 'not_linked' | 'time_only';
    hours: string;
    pending_hours: string;
    pay: string | null;
    employer_taxes: string | null;
    employer_contributions: string | null;
    cost: string | null;
    cost_per_hour: string | null;
  }>;
  totals: ProfitabilityTotals;
  connection: TaxConnection;
  time_sources?: TimeSources;
}

export interface ReportQuery {
  from: string;
  through: string;
  cost_pending: boolean;
  spread_overhead: boolean;
  /** Sent with both the report and its CSV, so the file matches the screen. */
  cost_basis: CostBasis;
}

export const clientProfitabilityApi = {
  overview: (): Promise<ProfitabilityOverview> => api.get<ProfitabilityOverview>(BASE, undefined, NO_COMPANY),
  updateSettings: (data: {
    practice_company_id?: number | null;
    finance_book_id?: number | null;
    tax_prep_service_names?: string[];
    default_cost_pending?: boolean;
    default_spread_overhead?: boolean;
    default_period?: ReportPeriodMode;
    cost_basis?: CostBasis;
  }): Promise<ProfitabilityOverview> =>
    api.patch<ProfitabilityOverview>(`${BASE}/settings`, data, NO_COMPANY),
  refresh: (from: string, through: string): Promise<{ import: WorkHourImportStatus }> =>
    api.post<{ import: WorkHourImportStatus }>(`${BASE}/refresh`, { from, through }, NO_COMPANY),
  importStatus: (id: number): Promise<{ import: WorkHourImportStatus }> =>
    api.get<{ import: WorkHourImportStatus }>(`${BASE}/imports/${id}`, undefined, NO_COMPANY),
  links: (): Promise<LinkQueueData> => api.get<LinkQueueData>(`${BASE}/links`, undefined, NO_COMPANY),
  linkClient: (taxClientId: number, data: {
    disposition: 'company' | 'recipient' | 'internal';
    company_id?: number;
    invoice_recipient_id?: number;
    tax_client_name?: string;
  }): Promise<{ ok: true }> =>
    api.put<{ ok: true }>(`${BASE}/client_links/${taxClientId}`, data, NO_COMPANY),
  unlinkClient: (taxClientId: number): Promise<void> => api.delete<void>(`${BASE}/client_links/${taxClientId}`, NO_COMPANY),
  linkStaff: (taxUserId: number, data: { disposition: 'employee' | 'no_payroll'; employee_id?: number; email?: string | null }): Promise<{ ok: true }> =>
    api.put<{ ok: true }>(`${BASE}/staff_links/${taxUserId}`, data, NO_COMPANY),
  unlinkStaff: (taxUserId: number): Promise<void> => api.delete<void>(`${BASE}/staff_links/${taxUserId}`, NO_COMPANY),
  report: (query: ReportQuery): Promise<ProfitabilityReport> => api.get<ProfitabilityReport>(`${BASE}/report`, { ...query }, NO_COMPANY),
  exportCsv: (query: ReportQuery): Promise<BlobDownload> => api.getBlobWithParams(`${BASE}/export`, { ...query }, NO_COMPANY),
  switchDates: (): Promise<SwitchDatesData> => api.get<SwitchDatesData>(`${BASE}/switch_dates`, undefined, NO_COMPANY),
  setSwitchDate: (data: {
    subject_kind: SwitchDate['subject_kind'];
    effective_on: string;
    reason: string;
    tax_user_id?: number;
    user_id?: number;
  }): Promise<SwitchDatesData> => api.post<SwitchDatesData>(`${BASE}/switch_dates`, data, NO_COMPANY),
  retireSwitchDate: (id: number, reason: string): Promise<SwitchDatesData> =>
    api.post<SwitchDatesData>(`${BASE}/switch_dates/${id}/retire`, { reason }, NO_COMPANY),
};
