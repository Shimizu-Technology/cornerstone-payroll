import api, { type BlobDownload } from '@/services/api';

export type ActivityCategory = 'punch' | 'break' | 'correction' | 'review' | 'exception' | 'recovery' | 'kiosk' | 'access' | 'export';

export interface ActivityEvent {
  id: string;
  occurred_at: string;
  category: ActivityCategory;
  category_label: string;
  action: string;
  action_label: string;
  actor: { id: number | null; name: string };
  worker: { id: number; name: string } | null;
  review_group: { id: number; name: string | null } | null;
  shift_id: number | null;
  channel: string | null;
  channel_label: string | null;
  detail: string | null;
}

export interface ActivityHistoryPage {
  company_id: number;
  timezone: string;
  audience: 'staff' | 'supervisor' | 'client';
  /** Filter options; null on a load-more page, which reuses the first page's. */
  filters: {
    categories: { key: ActivityCategory; label: string }[];
    review_groups: { id: number; name: string }[];
    actors: { id: number; name: string }[];
    workers: { id: number; name: string }[];
  } | null;
  events: ActivityEvent[];
  pagination: { next_cursor: string | null };
}

export interface ActivityHistoryFilters {
  from_date: string;
  to_date: string;
  category?: ActivityCategory;
  actor_user_id?: number;
  employee_id?: number;
  review_group_id?: number;
  q?: string;
}

export interface TimekeepingActivityHistoryApi {
  list: (filters: ActivityHistoryFilters, cursor?: string) => Promise<ActivityHistoryPage>;
  exportCsv: (filters: ActivityHistoryFilters) => Promise<BlobDownload>;
}

function query(filters: ActivityHistoryFilters): Record<string, string | number | undefined> {
  return { ...filters, q: filters.q?.trim() || undefined };
}

/** Staff (`/admin`) or time supervisor (`/supervisor`) activity history (#883). */
export function createTimekeepingActivityHistoryApi(prefix: '/admin' | '/supervisor' | '/client'): TimekeepingActivityHistoryApi {
  return {
    list: (filters, cursor) => api.get<ActivityHistoryPage>(`${prefix}/timekeeping_activity_history`, { ...query(filters), cursor }),
    exportCsv: (filters) => api.getBlobWithParams(`${prefix}/timekeeping_activity_history/export`, query(filters)),
  };
}

export const timekeepingActivityHistoryApi = createTimekeepingActivityHistoryApi('/admin');
export const clientTimekeepingActivityHistoryApi = createTimekeepingActivityHistoryApi('/client');
export const supervisorActivityHistoryApi = createTimekeepingActivityHistoryApi('/supervisor');
