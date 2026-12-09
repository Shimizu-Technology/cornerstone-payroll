import api from "./api";

export const amountLabels = {
  gross_pay: "Gross pay",
  federal_income_tax: "Income tax withheld (Guam)",
  social_security_tax: "Social Security (employee)",
  medicare_tax: "Medicare (employee, incl. additional)",
  pretax_deductions: "Pre-tax deductions",
  after_tax_deductions: "Post-tax deductions",
  net_pay: "Net pay",
  employer_social_security_tax: "Social Security (employer)",
  employer_medicare_tax: "Medicare (employer)",
  employer_contributions: "Employer contributions",
  fit_taxable_wages: "Income-tax wages",
  social_security_taxable_wages: "Social Security wages",
  social_security_taxable_tips: "Social Security tips",
  medicare_taxable_wages: "Medicare wages",
  additional_medicare_taxable_wages: "Additional Medicare wages",
  non_taxable_pay: "Non-taxable pay",
  reported_tips: "Reported tips",
  tips_paid_out: "Tips paid out",
  retirement: "Pre-tax retirement",
  roth_retirement: "Roth retirement",
  insurance: "Post-tax insurance",
  loans: "Loan deductions already paid",
} as const;
export type AmountKey = keyof typeof amountLabels;
export const registerLabels = {
  gross_pay: "Gross pay",
  federal_income_tax: "Income tax withheld",
  social_security_tax: "Social Security (employee)",
  medicare_tax: "Medicare (employee)",
  deductions: "Deductions (not taxes)",
  net_pay: "Net pay",
  employer_taxes: "Employer Social Security + Medicare",
  employer_contributions: "Employer contributions",
} as const;
export type Component = { label: string; amount: string };
export const breakdownLabels = {
  earnings_breakdown: "Earnings",
  pretax_deduction_breakdown: "Pre-tax deductions",
  after_tax_deduction_breakdown: "Post-tax deductions",
  employer_contribution_breakdown: "Employer contributions",
} as const;
export type BreakdownKey = keyof typeof breakdownLabels;
export type HistoryCheck = Record<AmountKey, string> &
  Record<BreakdownKey, Component[]> & {
    employee_id: number;
    source_employee_name: string;
    provider_payment_reference?: string;
    /** The employee's name as an imported register spelled it. */
    provider_source_name?: string;
  };
export type HistoryPeriod = {
  key: string;
  run_id?: number;
  source_digest?: string;
  start_date: string;
  end_date: string;
  pay_date: string;
  source_reference: string;
  paychecks: HistoryCheck[];
  register_totals: Record<string, string>;
  /** "file": the register totals came from an imported register and survive paycheck edits. */
  register_totals_source?: "file";
  calculated_totals?: Record<string, string>;
};
export type HistoryPayload = {
  tax_year: number;
  takeover_on: string;
  provider_name: string;
  complete_history_confirmed: boolean;
  same_employer_confirmed: boolean;
  periods: HistoryPeriod[];
  identities: Record<string, { source_name: string; ssn_last4: string }>;
  /** Server-owned record of "confirm all" attestations; drafts can't change it. */
  register_attestations?: RegisterAttestation[];
  /** What the last imported register file gave, and what it left for the operator. */
  register_import?: RegisterImportSummary;
};
/** A register employee who didn't match the roster, with their paychecks held back. */
export type RegisterImportUnmatched = {
  source_key: string;
  source_name: string;
  ssn_last4: string | null;
  reason: string;
  candidate_employee_ids: number[];
  rows: Array<{ period_key: string; pay_date: string; paycheck: Omit<HistoryCheck, "employee_id"> }>;
};
export type RegisterImportSummary = {
  format: "cornerstone_register_csv" | "quickbooks_payroll_register";
  format_label: string;
  filename: string;
  tax_year: number;
  imported_at: string;
  imported_by_name: string;
  row_count: number;
  period_count: number;
  paycheck_count: number;
  employee_count: number;
  /** Amount columns (and ssn_last4) the file didn't have at all. */
  missing_columns: string[];
  missing_fields: Array<{ period_key: string; pay_date: string; employee_id: number; source_name: string; fields: string[] }>;
  missing_field_count: number;
  /** Rows, matched or not, whose SSN last four the file didn't give. */
  ssn_missing_count?: number;
  /** Server-owned: changed only by importing or resolving an employee. */
  unmatched_employees: RegisterImportUnmatched[];
  left_out_employees?: Array<{ source_name: string; paycheck_count: number; gross_pay: string; left_out_by_name: string; left_out_at: string }>;
  review_warnings: string[];
  /** Stated totals are refused unless they tie to the cent; the rest are listed as unchecked. */
  register_tieout: {
    source: "total_row" | "register_columns" | "none";
    status: "matched" | "partial" | "unchecked" | "not_in_file";
    checked?: Array<{ pay_date: string | null; field: string }>;
    unchecked?: Array<{ pay_date: string | null; field: string; reason: "formula" | "blank_total" | "blank_paychecks" }>;
    applied_to_pay_date?: boolean;
  };
};
export type RegisterAttestation = {
  actor_id: number;
  actor_name: string;
  attested_at: string;
  statement: string;
  period_count: number;
  paycheck_count: number;
  gross_pay: string;
  net_pay: string;
  period_keys: string[];
};
/** A pay date left for individual review, and why. */
export type BulkConfirmFailure = {
  key: string;
  pay_date: string;
  reasons: string[];
  /** The pay date's position in this draft; set only by the page's own check. */
  index?: number;
};
export type BulkConfirmSummary = { period_count: number; paycheck_count: number; gross_pay: string; net_pay: string };
export const CONFIRM_ALL_ACK = "CONFIRM ALL PAY DATES MATCH THE PAID REGISTERS";
/** Who files the takeover quarter and who remitted its earlier deposits, when the takeover falls mid-quarter. */
export type QuarterConfirmation = {
  filing_party: "cornerstone" | "external_provider";
  deposit_custody: "prior_provider" | "client";
  receipt_notes: string;
};
export type HistoryOnboarding = {
  id: number;
  status: "converted" | "active" | "reversed";
  provider_name: string;
  tax_year: number;
  takeover_on: string;
  converted_at: string;
  activated_at: string | null;
  reversed_at: string | null;
  reversal_reason: string | null;
  batch_id: number;
  periods: Array<{
    id: number;
    pay_date: string;
    start_date: string;
    end_date: string;
    paycheck_count: number;
    totals: Record<string, string>;
  }>;
  totals: Record<string, string>;
  source_run_ids: number[];
  payment_references?: Array<{ employee_id: number; pay_date: string; reference: string | null }>;
  can_reverse: boolean;
  /** Recorded across tax years: activating or undoing it needs client administration, even with the switch off. */
  requires_admin_activation?: boolean;
  mid_quarter_takeover?: boolean;
  takeover_quarter?: number;
  takeover_quarter_confirmation?: (QuarterConfirmation & { confirmed_at: string }) | null;
  employee_balances: Array<{
    employee_id: number;
    gross_pay: string;
    net_pay: string;
    federal_income_tax: string;
    social_security_taxable_wages: string;
    social_security_taxable_tips: string;
    medicare_taxable_wages: string;
  }>;
  employee_totals: Array<{
    employee_id: number;
    paycheck_count: number;
    gross_pay: string;
    net_pay: string;
    federal_income_tax: string;
    social_security_taxable_wages: string;
    social_security_taxable_tips: string;
    medicare_taxable_wages: string;
  }>;
  source_files: Array<{
    id: number;
    original_filename: string;
    sha256: string;
    byte_size: number;
    verification_status: string;
  }>;
  filing_responsibilities: Array<{
    filing_type: string;
    quarter: number | null;
    responsible_party: string;
    imported_payroll_inclusion: string;
  }>;
};
export type HistoryPage = {
  /** Guam business date (YYYY-MM-DD); history pay dates must be before it. */
  business_date?: string;
  company_id: number;
  enabled: boolean;
  can_manage: boolean;
  /** Client administration: needed to activate or undo history recorded across tax years. */
  can_administer?: boolean;
  /** payroll.register_import: history may be recorded for more than one tax year. */
  register_import_enabled?: boolean;
  /** The tax year the page shows; candidates come from it while register import is on. */
  tax_year?: number;
  /** Register import is off and the client has payroll or history in another tax year. */
  cross_year_blocked?: boolean;
  candidates: HistoryPeriod[];
  eligible_run_count: number;
  candidates_overflow: boolean;
  employees: HistoryEmployee[];
  draft: HistoryDraft | null;
  /** Every staged draft, one per tax year; `draft` is the one loaded. */
  drafts?: Array<{ tax_year: number; step: number; updated_at: string; updated_by_name: string }>;
  readiness_gaps?: Array<{ employee_id: number; employee_name: string; label: string; status: string }>;
  onboardings: HistoryOnboarding[];
};
export type HistoryEmployee = { id: number; name: string; ssn_last_four: string | null };
export type HistoryDraft = {
  payload: HistoryPayload;
  step: number;
  /** The tax year this draft is staged under; each year keeps its own draft. */
  tax_year: number;
  lock_version: number;
  updated_at: string;
  updated_by_name: string;
};
export type HistoryPreview = {
  ready: boolean;
  errors: string[];
  digest: string;
  totals: Record<string, string> | null;
};
const path = "/admin/prior_provider_histories";
export const priorProviderHistoryApi = {
  get: (tax_year?: number) => api.get<HistoryPage>(tax_year === undefined ? path : `${path}?tax_year=${tax_year}`),
  // tax_year names the saved draft being edited; omit it for a new draft.
  saveDraft: (payload: HistoryPayload, step: number, lock_version?: number, tax_year?: number) =>
    api.put<{ draft: HistoryDraft }>(`${path}/draft`, { payload, step, lock_version, tax_year }),
  discardDraft: (tax_year?: number) =>
    api.delete<void>(tax_year === undefined ? `${path}/draft` : `${path}/draft?tax_year=${tax_year}`),
  confirmRegisters: (payload: HistoryPayload, step: number, lock_version: number | undefined, register_name: string, confirmed: BulkConfirmSummary, tax_year?: number) =>
    api.post<{ draft: HistoryDraft }>(`${path}/draft/confirm_registers`, {
      payload, step, lock_version, tax_year, register_name, confirmed, acknowledgement: CONFIRM_ALL_ACK,
    }),
  preview: (payload: HistoryPayload) => api.post<HistoryPreview>(`${path}/preview`, { payload }),
  registerTemplate: () => api.getBlob(`${path}/register_template`),
  /** Adds an unmatched register employee's paychecks to an employee, or leaves them out, in the saved draft. */
  resolveUnmatched: (tax_year: number, lock_version: number, source_key: string, resolution: "add" | "leave_out", employee_id?: number) =>
    api.post<{ draft: HistoryDraft }>(`${path}/draft/resolve_unmatched`, { tax_year, lock_version, source_key, resolution, employee_id }),
  /** Stages a register file into the tax year's draft; it records nothing. */
  importRegister: (file: File, tax_year: number, lock_version: number | undefined, step: number) => {
    const form = new FormData();
    form.append("file", file);
    form.append("tax_year", String(tax_year));
    form.append("step", String(step));
    if (lock_version !== undefined) form.append("lock_version", String(lock_version));
    return api.postForm<{ draft: HistoryDraft }>(`${path}/import_register`, form);
  },
  convert: (
    payload: HistoryPayload,
    preview_digest: string,
    idempotency_key: string,
    files: File[],
    acknowledgement: string,
    /** The saved draft being recorded, when there is one. */
    tax_year?: number
  ) => {
    const form = new FormData();
    form.append("payload", JSON.stringify(payload));
    form.append("preview_digest", preview_digest);
    form.append("idempotency_key", idempotency_key);
    form.append("acknowledgement", acknowledgement);
    if (tax_year !== undefined) form.append("tax_year", String(tax_year));
    files.forEach((file) => form.append("files[]", file));
    return api.postForm<{ onboarding: HistoryOnboarding }>(path, form);
  },
  activate: (id: number, acknowledgement: string, quarter_confirmation?: QuarterConfirmation) =>
    api.post<{ onboarding: HistoryOnboarding }>(`${path}/${id}/activate`, { acknowledgement, quarter_confirmation }),
  reverse: (id: number, reason: string, acknowledgement: string) =>
    api.post<{ onboarding: HistoryOnboarding }>(`${path}/${id}/reverse`, { reason, acknowledgement }),
  sourceFile: (id: number, fileId: number) => api.getBlob(`${path}/${id}/source_files/${fileId}`),
};
