import api from '@/services/api';

export type PracticeChoiceKind = 'client' | 'category' | 'task';
export type PracticeChoiceStatus = 'active' | 'archived' | 'merged';

export interface PracticeChoiceRow {
  id: string;
  kind: PracticeChoiceKind;
  name: string;
  status: PracticeChoiceStatus;
  internal: boolean;
  /** For a task: the category it belongs to. */
  category_id: string | null;
  /** For a merged client: the client its work now belongs to. */
  merged_into: { id: string; name: string } | null;
  status_effective_at: string | null;
  /** For a client: how many clock-ins were recorded under it. */
  clock_ins: number | null;
}

export interface PracticeChoicesCatalog {
  revision: string | null;
  synced_at: string | null;
  stale: boolean;
  status: 'succeeded' | 'failed';
  last_attempted_at: string;
  last_error_code: string | null;
  last_error_message: string | null;
  counts: Record<string, number>;
}

export interface PracticeChoicesWorkspace {
  /** Null until the company has refreshed once. */
  catalog: PracticeChoicesCatalog | null;
  master: { name: string; note: string };
  choices: PracticeChoiceRow[];
  /** Present on a refresh: false when Tax's catalog hadn't changed. */
  changed?: boolean;
}

export const timekeepingPracticeChoicesApi = {
  getWorkspace: (): Promise<PracticeChoicesWorkspace> => api.get<PracticeChoicesWorkspace>('/admin/timekeeping_practice_choices'),
  refresh: (): Promise<PracticeChoicesWorkspace> => api.post<PracticeChoicesWorkspace>('/admin/timekeeping_practice_choices/refresh', {}),
};
