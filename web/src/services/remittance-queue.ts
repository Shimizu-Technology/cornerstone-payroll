import api, { ApiError } from '@/services/api';
import type { RemittanceEstimateRow, TaxDepositDate } from './remittance-estimates';
import type { PayrollLiabilityObligationStatus } from '@/types';

export const remittanceCountLabels = {
  confirmed_overdue: 'Confirmed overdue',
  paid_after_estimate: 'Paid after estimate',
  estimate_passed_no_record: 'Estimate passed, no payment recorded',
  delivery_date_unverified: 'Delivery date unverified',
  payment_date_unverified: 'Payment date unverified',
  posting_missing: 'Posting missing',
  unapplied_settlements: 'Unapplied settlements',
  payer_unknown: 'Payer unknown',
} as const;

export interface Form500Comparison {
  state: 'form_500_higher' | 'payroll_higher' | 'matches' | 'form_500_amount_unknown' | 'payroll_only' | 'no_payment_record';
  payroll_paid_amount: number;
  form_500_paid_amount: number | null;
  form_500_status: string | null;
}

export interface RemittanceQueueRow extends RemittanceEstimateRow {
  company_id: number;
  company_name: string;
  status: PayrollLiabilityObligationStatus;
  paid_amount: number;
  outstanding_amount: number;
  form_500_comparison?: Form500Comparison;
}

interface Coverage {
  company_id: number;
  company_name: string;
  total: number;
  covered: number;
  reversed_only: number;
  no_liability_expected: number;
  missing: number;
}

export interface RemittanceQueuePage {
  data: RemittanceQueueRow[];
  counts: Partial<Record<keyof typeof remittanceCountLabels, number>>;
  coverage: Coverage[];
  meta: { next_cursor: string | null; per_page: number; tax_dates_timed_out?: boolean };
}

export const remittanceQueueApi = {
  availability: (signal: AbortSignal) =>
    api.get<{ available: boolean }>('/admin/remittance_queue/availability', undefined, { companyId: null, signal }),
  page: (cursor: string | null, signal: AbortSignal) =>
    api.get<RemittanceQueuePage>('/admin/remittance_queue', cursor ? { cursor } : undefined, { companyId: null, signal }),
};

export async function getDueDateEstimate(companyId: number, payPeriodId: number, authority: string, signal: AbortSignal) {
  try {
    const response = await api.get<{ estimated_latest_on: string | null }>(
      '/admin/payroll_liability_center/due_date_context', { pay_period_id: payPeriodId, authority },
      { companyId, signal, notifyMaintenance: false },
    );
    return response.estimated_latest_on;
  } catch (error) {
    if (error instanceof ApiError && [403, 404].includes(error.status)) return null;
    throw error;
  }
}

export function getDisplayedDueDateEstimate(companyId: number, payPeriodId: number, authority: string, signal: AbortSignal) {
  return api.get<{ estimated_latest_on?: string | null; tax_deposit_date?: TaxDepositDate | null }>(
    '/admin/payroll_liability_center/due_date_context', { pay_period_id: payPeriodId, authority, display: 'true' },
    { companyId, signal, notifyMaintenance: false },
  );
}
