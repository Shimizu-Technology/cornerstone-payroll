import api from '@/services/api';
import type { EmployeeW4ElectionSource, FilingStatus } from '@/types';

export type W4SummaryAudience = 'admin' | 'client';
export type W4PayDateStatus =
  | 'active'
  | 'used_by_payroll'
  | 'calculated_not_committed'
  | 'entered_after_payroll'
  | 'upcoming'
  | 'superseded'
  | 'signed_after_pay_date';
export type W4RenewalStatus =
  | 'none'
  | 'renewal_required'
  | 'overdue'
  | 'renewed'
  | 'lapsed'
  | 'superseded'
  | 'possible_exempt';

export interface W4CompletenessHint {
  code: string;
  severity: 'warning' | 'info';
  message: string;
}

export interface W4ElectionExemptClaim {
  claimed: boolean;
  recorded_exempt_flag?: boolean;
  exempt_year: number | null;
  renewal_year: number | null;
  renewal_due_on: string | null;
  renewal_status: W4RenewalStatus;
  notice: string | null;
}

export interface W4ExemptRenewalSummary {
  flagged: boolean;
  possible_exempt?: boolean;
  election_id: number | null;
  exempt_year: number | null;
  renewal_year: number | null;
  renewal_due_on: string | null;
  status: W4RenewalStatus;
  paper_only: boolean;
  notice: string | null;
}

export interface W4PayrollUsage {
  has_payroll_item: boolean;
  pay_period_id: number | null;
  pay_period_status: string | null;
  payroll_item_id: number | null;
  election_id_recorded?: boolean | null;
  used_election_id: number | null;
  current_history_election_id: number | null;
  differs_from_current_history: boolean;
  summary_label: string | null;
  warning: string | null;
  note?: string | null;
  other_runs_differ?: boolean;
  other_runs_note?: string | null;
}

export interface W4SummaryElection {
  id: number;
  effective_on: string;
  in_effect_for_pay_date: boolean;
  used_by_payroll?: boolean;
  status_for_pay_date: W4PayDateStatus;
  filing_status: FilingStatus;
  w4_form_version: number;
  w4_signed_on: string | null;
  received_on?: string | null;
  receipt_method?: string | null;
  withholding_exempt?: boolean;
  exempt_tax_year?: number | null;
  nonresident_alien?: boolean;
  signed_by_label?: string | null;
  /** How the form came in ("Signed online through an emailed link", "Paper form", …); null when it wasn't a received form. */
  signing_channel?: string | null;
  /** The pay date staff chose when they applied a reviewed W-4 (the review's "starting" date). */
  first_pay_date?: string | null;
  w4_step2_multiple_jobs: boolean;
  w4_dependent_credit: number;
  w4_step4a_other_income: number;
  w4_step4b_deductions: number;
  additional_withholding: number;
  allowances: number;
  source: EmployeeW4ElectionSource;
  source_label: string;
  w4_source_reference?: string | null;
  reason?: string | null;
  created_at: string;
  entered_by_name: string | null;
  approved_by_name: string | null;
  approved_at: string | null;
  approval_status: string;
  approval_status_label: string;
  exempt_claim: W4ElectionExemptClaim;
  completeness_hints: W4CompletenessHint[];
}

export interface W4LinkedDocument {
  id: number;
  title: string;
  file_name: string;
  category: string;
  created_at: string;
  uploaded_by_name: string | null;
  visible_to_client: boolean;
  archived: boolean;
  preview_available: boolean;
  linked_to_requirement: boolean;
}

export interface W4WithholdingRequirement {
  id: number;
  status: string;
  label: string;
  reviewed_at: string | null;
  reviewed_by_name: string | null;
  client_document_id: number | null;
  document_title: string | null;
}

export interface EmployeeW4Summary {
  applicable: boolean;
  audience: 'staff' | 'client';
  as_of_pay_date: string;
  guam_today: string;
  default_pay_date: string;
  default_pay_date_source: 'next_open_pay_period' | 'today';
  default_pay_date_label: string;
  signed_form_uploads_enabled?: boolean;
  company: {
    id: number;
    name: string;
  };
  employee: {
    id: number;
    full_name: string;
    status: string;
    employment_type: string;
    hire_date: string | null;
    department_name: string | null;
    ssn_last_four: string | null;
    ssn_masked: string | null;
  };
  effective_election: W4SummaryElection | null;
  upcoming_election: W4SummaryElection | null;
  elections: W4SummaryElection[];
  payroll_usage: W4PayrollUsage;
  exempt_renewal: W4ExemptRenewalSummary;
  completeness_hints: W4CompletenessHint[];
  linked_documents: W4LinkedDocument[];
  withholding_requirement: W4WithholdingRequirement | null;
}

export const w4SummaryApi = {
  get: ({
    employeeId,
    audience,
    companyId,
    payDate,
    signal,
  }: {
    employeeId: number;
    audience: W4SummaryAudience;
    companyId: number;
    payDate?: string;
    signal?: AbortSignal;
  }) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    return api.get<{ data: EmployeeW4Summary }>(
      `${prefix}/employees/${employeeId}/w4_summary`,
      payDate ? { pay_date: payDate } : undefined,
      { companyId, signal },
    );
  },
};
