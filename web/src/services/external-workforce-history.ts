import api from './api';

export type SnapshotStatus = 'in_progress' | 'completed' | 'failed' | 'verified';
export type WorkerStatus = 'current' | 'former';
export type MappingDisposition =
  | 'proposed'
  | 'matched'
  | 'ambiguous'
  | 'unmatched'
  | 'former_worker_archive_only'
  | 'deferred_for_resolution';
export type OperatorDisposition = 'matched' | 'unmatched' | 'former_worker_archive_only' | 'deferred_for_resolution';
export type LoginLinkStatus = 'unverified' | 'verified' | 'not_applicable_former' | 'mismatch_flagged';
export type MappingFilter =
  | 'all'
  | 'current'
  | 'former'
  | 'proposed'
  | 'matched'
  | 'ambiguous'
  | 'unmatched'
  | 'former_worker_archive_only'
  | 'deferred_for_resolution'
  | 'login_unverified'
  | 'login_mismatch_flagged';

export interface WorkforceEmployee {
  id: number;
  name: string;
  status: string;
}

export interface WorkforceSnapshotSummary {
  id: number;
  source_system: string;
  snapshot_key: string;
  contract_version: number;
  status: SnapshotStatus;
  attempt_count: number;
  expected_record_count: number;
  stored_record_count: number;
  bundle_sha256: string;
  manifest_sha256: string;
  created_at: string;
  last_attempt_at: string;
  completed_at: string | null;
  verified_at: string | null;
  last_failure: { code: string; detail: string | null; failed_at: string | null } | null;
}

export interface WorkforceHistoryIndex {
  record_types: string[];
  snapshots: WorkforceSnapshotSummary[];
  employees: WorkforceEmployee[];
  mapping_counts: {
    total: number;
    by_worker_status: Partial<Record<WorkerStatus, number>>;
    by_disposition: Partial<Record<MappingDisposition, number>>;
    by_login_link_status: Partial<Record<LoginLinkStatus, number>>;
  };
}

export interface WorkforceRecordRow {
  id: number;
  record_type: string;
  source_id: string;
  payload_sha256: string;
  payload_bytesize: number;
  chunk_index: number;
  created_at: string;
}

export interface WorkforceRecordPage {
  snapshot_id: number;
  page: number;
  per_page: number;
  total: number;
  records: WorkforceRecordRow[];
}

export interface WorkforceOriginalRecord {
  record_id: number;
  snapshot_id: number;
  source_system: string;
  record_type: string;
  source_id: string;
  chunk_index: number;
  payload_sha256: string;
  computed_sha256: string;
  payload_bytesize: number;
  verified: boolean;
  canonical_payload: string;
}

export interface SnapshotVerification {
  snapshot_id: number;
  snapshot_key: string;
  status: SnapshotStatus;
  verified: boolean;
  record_total: number;
  expected_record_total: number;
  bundle_sha256: { recorded: string; computed: string };
  record_failures: Array<{ record_id: number; record_type: string; source_id: string; problem: string }>;
}

export interface WorkforceMapping {
  id: number;
  lock_version: number;
  source_system: string;
  source_worker_id: string;
  source_display_name: string | null;
  source_email: string | null;
  worker_status: WorkerStatus;
  worker_record_id: number;
  snapshot_id: number;
  disposition: MappingDisposition;
  disposition_source: 'system' | 'operator';
  proposal_basis: 'existing_time_tracking_mapping' | 'email_and_name' | null;
  proposed_employee: WorkforceEmployee | null;
  candidates: WorkforceEmployee[];
  employee: WorkforceEmployee | null;
  decision: { by: string | null; at: string; reason: string } | null;
  login_link: {
    status: LoginLinkStatus;
    payroll_login_linked: boolean;
    by: string | null;
    at: string | null;
    note: string | null;
  };
}

export interface WorkforceMappingPage {
  filter: MappingFilter;
  page: number;
  per_page: number;
  total: number;
  mappings: WorkforceMapping[];
}

const base = '/admin/external_workforce_history';

export const externalWorkforceHistoryApi = {
  getIndex: () => api.get<WorkforceHistoryIndex>(base),

  verifySnapshot: (snapshotId: number) => api.post<SnapshotVerification>(`${base}/snapshots/${snapshotId}/verify`, {}),

  getRecords: (snapshotId: number, params: { record_type?: string; source_id?: string; page?: number }) =>
    api.get<WorkforceRecordPage>(`${base}/snapshots/${snapshotId}/records`, params),

  getRecord: (recordId: number) => api.get<WorkforceOriginalRecord>(`${base}/records/${recordId}`),

  getMappings: (params: { filter: MappingFilter; q?: string; page?: number }) =>
    api.get<WorkforceMappingPage>(`${base}/identity_mappings`, params),

  recordDisposition: (
    mappingId: number,
    payload: { disposition: OperatorDisposition; employee_id?: number; reason: string; lock_version: number },
  ) => api.post<{ mapping: WorkforceMapping }>(`${base}/identity_mappings/${mappingId}/disposition`, payload),

  recordLoginLink: (
    mappingId: number,
    payload: { status: Exclude<LoginLinkStatus, 'unverified'>; note?: string; lock_version: number },
  ) => api.post<{ mapping: WorkforceMapping }>(`${base}/identity_mappings/${mappingId}/login_link`, payload),
};
