import type { WithholdingGrid } from '@/services/w4-withholding-letters';
import api from '@/services/api';
import type { W4TimingTarget } from '@/services/w4-paper-entry';

interface Change {
  label: string;
  before: string;
  after: string;
}

export interface W4ReviewTarget extends W4TimingTarget {
  current_election_id: number | null;
  needs_confirmation: boolean;
  changes: Change[];
  withholding_preview: { before: number; after: number; gross: number } | { unavailable: string };
  late: boolean;
  lock_in_grid?: WithholdingGrid | null;
}

export interface W4ReviewRow {
  id: number;
  company_name: string;
  employee_id: number;
  employee_name: string;
  received_on: string;
  due_on: string;
  apply_by: W4TimingTarget | null;
  attention: boolean;
  status: 'pending' | 'approved' | 'rejected' | 'superseded';
  signing_mode: 'paper' | 'self_service' | 'assisted_in_person';
  changes: Change[];
  flags: string[];
}

export interface W4AssistedDetails {
  facilitator_name: string | null;
  facilitator_role: 'client_manager' | 'cornerstone_staff';
  assisted_id_type: string;
  assisted_id_type_label: string;
  assisted_id_attested_at: string | null;
  assisted_handoff_at: string | null;
}

export interface W4ReviewDetail extends W4ReviewRow {
  comparison: Change[];
  lock_in_grid?: WithholdingGrid | null;
  can_review: boolean;
  can_download_agency_copy: boolean;
  assisted_details?: W4AssistedDetails | null;
  scan_upload_ids: number[];
  form_year: number;
  signed_on: string;
  original_location: string | null;
  rejection: { reason: string; note?: string } | null;
  timing: {
    default_effective_on: string | null;
    default_pay_date: string | null;
    targets: W4ReviewTarget[];
    conflict: { message: string } | null;
    unavailable_reason: string | null;
  };
}

const root = '/admin/w4_reviews';

export const w4ReviewsApi = {
  list: (companyId: number, signal: AbortSignal) =>
    api.get<{ data: W4ReviewRow[] }>(root, undefined, { companyId, signal }),
  get: (companyId: number, id: number, signal: AbortSignal) =>
    api.get<{ data: W4ReviewDetail }>(`${root}/${id}`, undefined, { companyId, signal }),
  apply: (companyId: number, id: number, target: W4ReviewTarget, confirmed: boolean) =>
    api.post<{ data: W4ReviewDetail }>(`${root}/${id}/apply`, {
      effective_on: target.effective_on,
      target_pay_date: target.pay_date ?? '',
      confirmed_election_id: confirmed ? target.current_election_id ?? 'none' : undefined,
    }, { companyId }),
  invalid: (companyId: number, id: number, reason: string, note: string) =>
    api.post<{ data: W4ReviewDetail }>(`${root}/${id}/invalid`, { reason, note }, { companyId }),
  maskedCopy: (companyId: number, id: number) =>
    api.getBlobWithParams(`${root}/${id}/masked_copy`, undefined, { companyId }),
  agencyCopy: (companyId: number, id: number) =>
    api.postBlob(`${root}/${id}/agency_copy`, {}, { companyId }),
};
