import api, { ApiError } from '@/services/api';

interface Evidence {
  state: 'verified' | 'attested' | 'unverified';
  date: string | null;
}

export type RemittanceEstimateReviewReason =
  | 'tax_deposits_out_of_scope'
  | 'employer_only'
  | 'no_positive_withholding'
  | 'non_regular_run'
  | 'schedule_unconfirmed'
  | 'possible_final_wages'
  | 'recipient_terms_unreviewed'
  | 'earlier_term_applies';

export type RemittanceEstimateFlag =
  | 'pay_date_after_scheduled_payday'
  | 'wage_delivery_after_scheduled_payday'
  | 'wage_delivery_after_wage_due_on'
  | 'delivery_date_unverified'
  | 'payment_date_unverified'
  | 'no_payment_recorded'
  | 'estimate_passed_no_record'
  | 'typed_date_later'
  | 'paid_after_estimate'
  | 'paid_by_estimate';

export type TaxDepositDate = {
  draft: boolean;
  activation_id: number;
} & (
  | { status: 'deposit_due'; due_on: string; rule: 'monthly' | 'semiweekly' | 'next_business_day';
      firm_target_on?: string; eftps_cutoff_chst?: string }
  | { status: 'needs_determination' | 'may_pay_with_return' | 'needs_calendar' | 'needs_quarter_total'
      | 'needs_split_review' | 'needs_liability_review' }
  | { status: 'needs_lookback_review'; reason: string }
);

export interface RemittanceEstimateRow {
  pay_period_id: number;
  period_start: string;
  period_end: string;
  pay_date: string;
  authority: string;
  withheld_amount: number;
  employer_amount: number;
  scheduled_payday: string | null;
  wage_due_on: string | null;
  estimated_latest_on: string | null;
  typed_due_on: string | null;
  firm_date_from_draft_drt?: boolean;
  basis_label: string | null;
  review_reasons: RemittanceEstimateReviewReason[];
  wage_delivery: Evidence & { basis: string | null };
  remittance: Evidence & { settlement_id: number | null };
  flags: RemittanceEstimateFlag[];
  tax_deposit_date?: TaxDepositDate;
}

export interface RemittanceEstimates {
  schema_version: 'remittance_estimate.v1';
  rows: RemittanceEstimateRow[];
  coverage: {
    total: number;
    covered: number;
    reversed_only: number;
    no_liability_expected: number;
    missing: number;
  };
  uncovered_deductions: { label: string; amount: number; period_count: number }[];
  pagination: { page: number; next_page: number | null };
}

export async function getRemittanceEstimates(companyId: number, signal: AbortSignal, page: number) {
  try {
    const response = await api.get<{ remittance_estimates: RemittanceEstimates }>(
      '/admin/payroll_liability_center/estimates', { page }, { companyId, signal, notifyMaintenance: false },
    );
    return response.remittance_estimates;
  } catch (error) {
    if (error instanceof ApiError && [403, 404].includes(error.status)) return null;
    throw error;
  }
}
