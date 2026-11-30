import api, { ApiError } from '@/services/api';

interface Evidence {
  state: 'verified' | 'attested' | 'unverified';
  date: string | null;
}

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
  basis_label: string | null;
  review_reasons: string[];
  wage_delivery: Evidence & { basis: string | null };
  remittance: Evidence;
  flags: string[];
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
  uncovered_deductions: { label: string; amount: number }[];
}

export async function getRemittanceEstimates(companyId: number, signal: AbortSignal) {
  try {
    const response = await api.get<{ remittance_estimates: RemittanceEstimates }>(
      '/admin/payroll_liability_center/estimates', undefined, { companyId, signal, notifyMaintenance: false },
    );
    return response.remittance_estimates;
  } catch (error) {
    if (error instanceof ApiError && [403, 404].includes(error.status)) return null;
    throw error;
  }
}
