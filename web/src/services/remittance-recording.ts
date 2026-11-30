import { apiClient } from '@/services/api';
import type { PayrollLiabilityCenter } from '@/types';

export interface ProofLine {
  pay_period_id: number;
  category: string;
  amount: string;
}

export interface RecordedProof {
  id: number;
  authority: string;
  payer: string;
  payer_name: string;
  method: string;
  amount: string;
  settled_on: string;
  reference: string;
  evidence_kind: string;
  verification_source: string | null;
  note: string | null;
  instrument_check_id: number | null;
  can_withdraw: boolean;
  payment_ids: number[];
  intended_allocation: ProofLine[];
  unapplied_amount: string;
  review_message: string | null;
}

interface Reservation {
  id: number;
  payable_to: string;
  amount: string;
  payment_method: string;
  check_number: string | null;
  prepared_at: string | null;
  printed_at: string | null;
  auto_generated_type: string | null;
  pay_period_id: number | null;
  lines: ProofLine[];
}

export interface RecordingContext {
  withdraw_only: boolean;
  next_page: number | null;
  reservations: Reservation[];
  periods: { id: number; start_date: string; end_date: string; delivered_on: string | null }[];
  settlements: RecordedProof[];
}

type ProofInput = Pick<RecordedProof, 'authority' | 'payer' | 'payer_name' | 'amount' | 'method' | 'settled_on' |
  'reference' | 'evidence_kind' | 'verification_source' | 'note' | 'instrument_check_id' | 'intended_allocation'> & {
  idempotency_key: string;
  supersedes_id?: number;
  confirm_duplicate_id?: number;
  apply_reviewed_duplicate?: boolean;
  reservation_ids: number[];
  replace: boolean;
};

const endpoint = '/admin/remittance_recording';

export const remittanceRecording = {
  async get(companyId: number, signal?: AbortSignal, page = 1) {
    return apiClient.get<RecordingContext>(endpoint, { page }, { companyId, signal });
  },
  async center(companyId: number, signal: AbortSignal) {
    return apiClient.get<{ payroll_liability_center: PayrollLiabilityCenter }>('/admin/payroll_liability_center', undefined, { companyId, signal });
  },
  record(companyId: number, settlement: ProofInput) {
    return apiClient.post<{ settlement: RecordedProof; review_message: string | null }>(endpoint, { settlement }, { companyId });
  },
  withdraw(companyId: number, settlementId: number, reason: string) {
    return apiClient.post(`${endpoint}/withdraw`, { withdrawal: { settlement_id: settlementId, reason } }, { companyId });
  },
  attest(companyId: number, attestation: { pay_period_id: number; delivered_on: string; basis: string; note: string }) {
    return apiClient.post(`${endpoint}/attest`, { attestation }, { companyId });
  },
};
