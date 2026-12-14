import api from '@/services/api';

export type HistoryItemStatus = 'open' | 'cleared' | 'resolved';
export type HistoryItemFilter = HistoryItemStatus | 'all';

export interface HistoryImport {
  id: string;
  export_id: string;
  status: 'in_progress' | 'completed' | 'stopped';
  range_start: string;
  range_end: string;
  chunk_count: number;
  next_chunk: number;
  expected: Record<string, unknown> | null;
  received: Record<string, unknown>;
  changes: Record<string, number>;
  failed_attempts: number;
  last_error_message: string | null;
  last_failed_at: string | null;
  started_at: string;
  completed_at: string | null;
  stopped_at: string | null;
  stop_reason: string | null;
}

export interface HistoryItem {
  id: string;
  kind: string;
  subject_key: string;
  status: HistoryItemStatus;
  source_entry_id: number | null;
  detail: Record<string, unknown>;
  allowed_dispositions: string[];
  disposition: string | null;
  disposition_reason: string | null;
  disposed_by: string | null;
  disposed_at: string | null;
  updated_at: string;
}

export interface MinutesRow { value: string; entries: number; minutes: number }

export interface HistorySummary {
  totals: Record<'entries' | 'revisions' | 'held_revisions' | 'recorded_minutes' | 'allocations' | 'duration_only_entries'
    | 'unassigned_entries' | 'exports' | 'practice_references', number>;
  review_states: MinutesRow[];
  entry_statuses: MinutesRow[];
  overtime_statuses: MinutesRow[];
  by_worker: Array<{
    tax_user_id: number | null; email: string | null; role: string | null; entries: number; minutes: number;
    mapping: { disposition: string; employee_name: string | null } | null;
  }>;
  by_client: Array<{ client_source_id: number | null; name: string | null; status: string | null; internal: boolean; minutes: number }>;
  items: { by_status: Partial<Record<HistoryItemStatus, number>>; open_by_kind: Record<string, number> };
}

export interface HistoryWorkspace {
  imports: HistoryImport[];
  summary: HistorySummary;
  items: HistoryItem[];
  items_total: number;
  dispositions: Record<string, string>;
  practice_link_available: boolean;
}

export interface HistoryRevision {
  id: string;
  revision: number;
  acceptance: 'accepted' | 'held';
  current: boolean;
  work_date: string;
  tax_user_id: number | null;
  staff_role: string | null;
  recorded_minutes: number;
  approval_status: string | null;
  overtime_status: string | null;
  entry_status: string | null;
  entry_method: string | null;
  client_source_id: number | null;
  locked_at: string | null;
  allocations: Array<{ id: number | null; minutes: number; client_id: number | null; category_id: number | null; task_id: number | null }>;
  correction: { reason?: string; authorized_by?: string; authorized_at?: string } | null;
  payload_checksum: string;
  imported_at: string;
}

export interface HistoryEntry {
  source_entry_id: number;
  revisions: HistoryRevision[];
  practice_references: Array<{
    id: string; kind: 'tax_return' | 'operation_task'; source_ref_id: number; client_source_id: number | null;
    label: string | null; status: string | null; practice_path: string; practice_url: string | null;
  }>;
  exports: Array<{
    public_id: string; export_type: string; tax_checksum: string; state: string; protects_entries: boolean;
    generated_at: string; stale_at: string | null; stale_reason: string | null; start_date: string; end_date: string;
  }>;
  items: HistoryItem[];
}

export interface HistoryExportFile {
  manifest: { export_id: string; chunk_count: number } & Record<string, unknown>;
  chunks: Array<Record<string, unknown>>;
}

export interface BulkAcceptUnassignedResponse {
  resolved_count: number;
  disposition: 'accept_as_is';
  kind: 'unassigned_time';
  item_ids_sha256: string;
  workspace: HistoryWorkspace;
}

const BASE = '/admin/timekeeping_staff_time_history';

export const timekeepingStaffTimeHistoryApi = {
  getWorkspace: (status: HistoryItemFilter) => api.get<HistoryWorkspace>(BASE, { status }),
  getEntry: (sourceEntryId: number) => api.get<HistoryEntry>(`${BASE}/entries/${sourceEntryId}`),
  startImport: (manifest: HistoryExportFile['manifest']) => api.post<{ import: HistoryImport }>(`${BASE}/imports`, { manifest }),
  applyChunk: (importId: string, index: number, chunk: Record<string, unknown>) =>
    api.post<{ import: HistoryImport; applied: boolean; completed: boolean }>(`${BASE}/imports/${importId}/chunks`, { index, chunk }),
  stopImport: (importId: string, reason: string) => api.post<{ import: HistoryImport }>(`${BASE}/imports/${importId}/stop`, { reason }),
  disposeItem: (itemId: string, disposition: string, reason: string) =>
    api.post<{ item: HistoryItem }>(`${BASE}/items/${itemId}/disposition`, { disposition, reason }),
  bulkAcceptUnassigned: (
    expectedCount: number,
    reason: string,
    status: HistoryItemFilter = 'open',
    itemIds?: string[],
  ): Promise<BulkAcceptUnassignedResponse> =>
    api.post<BulkAcceptUnassignedResponse>(`${BASE}/items/bulk_accept_unassigned`, {
      expected_count: expectedCount,
      reason,
      status,
      ...(itemIds ? { item_ids: itemIds } : {}),
    }),
};
