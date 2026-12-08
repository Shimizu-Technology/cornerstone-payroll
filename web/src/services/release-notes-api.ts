import { apiClient } from '@/services/api';

export type ReleaseNoteCategory = 'new' | 'changed' | 'fixed' | 'moved' | 'summary';
export type ReleaseNoteAudience = 'firm_staff' | 'client_portal' | 'employee';

export interface ReleaseNoteScreenshot {
  key?: string;
  url?: string;
  alt?: string;
  caption?: string;
}

export interface ReleaseNoteItem {
  id: number;
  title: string;
  what_changed: string;
  why: string;
  where_label: string | null;
  where_path: string | null;
  who_it_affects: string;
  audience: ReleaseNoteAudience;
  category: ReleaseNoteCategory;
  released_on: string;
  published_at: string;
  major: boolean;
  unread: boolean;
  screenshots: ReleaseNoteScreenshot[];
}

export interface MajorReleaseBannerNote {
  id: number;
  title: string;
  what_changed: string;
  released_on: string;
  category: ReleaseNoteCategory;
  where_label: string | null;
  where_path: string | null;
}

export interface ReleaseNotesPagination {
  page: number;
  per_page: number;
  total_count: number;
  total_pages: number;
  has_more: boolean;
}

export interface ReleaseNotesIndexResponse {
  release_notes: ReleaseNoteItem[];
  earlier_changes: ReleaseNoteItem[];
  pagination: ReleaseNotesPagination;
  unread_count: number;
  snapshot_unread_note_ids?: number[];
}

export interface ReleaseNotesUnreadResponse {
  unread_count: number;
  has_unread: boolean;
  major_note: MajorReleaseBannerNote | null;
}

export type ReleaseNotesMarkReadResponse = ReleaseNotesUnreadResponse;

export interface ReleaseNotesChangedDetail {
  identity: string;
  summary: ReleaseNotesUnreadResponse;
}

export const RELEASE_NOTES_CHANGED_EVENT = 'release-notes-changed';

export function buildReleaseNotesIdentity(
  userId: number | string | null | undefined,
  role: string | null | undefined,
  activeCompanyId: number | null | undefined,
): string {
  const isClient = role === 'client';
  return `${userId ?? 'anon'}:${role ?? 'none'}:${isClient ? (activeCompanyId ?? 'none') : 'staff'}`;
}

export function notifyReleaseNotesChanged(detail?: ReleaseNotesChangedDetail): void {
  globalThis.window?.dispatchEvent(
    new CustomEvent<ReleaseNotesChangedDetail | undefined>(RELEASE_NOTES_CHANGED_EVENT, {
      detail,
    }),
  );
}

/**
 * Safely resolves an in-app relative path for the "Take me there" button.
 * Rejects any external or protocol-relative URL as defense-in-depth.
 */
export function resolveReleaseNotePath(wherePath: string | null | undefined, activeCompanyId: number | null): string | null {
  if (!wherePath) return null;
  const trimmed = wherePath.trim();
  if (!trimmed.startsWith('/') || trimmed.startsWith('//') || trimmed.includes('\\') || /\s/.test(trimmed)) {
    return null;
  }
  if (trimmed.includes(':companyId')) {
    if (!activeCompanyId) return null;
    return trimmed.replaceAll(':companyId', String(activeCompanyId));
  }
  return trimmed;
}

export const releaseNotesApi = {
  list: (
    params: { page?: number; per_page?: number } = {},
    companyId?: number | null,
  ): Promise<ReleaseNotesIndexResponse> =>
    apiClient.get<ReleaseNotesIndexResponse>(
      '/release_notes',
      { page: params.page, per_page: params.per_page },
      companyId ? { companyId } : {},
    ),

  unreadCount: (companyId?: number | null): Promise<ReleaseNotesUnreadResponse> =>
    apiClient.get<ReleaseNotesUnreadResponse>(
      '/release_notes/unread_count',
      undefined,
      { ...(companyId ? { companyId } : {}), notifyMaintenance: false },
    ),

  markRead: (
    payload: { note_ids?: number[]; dismiss_major_note_id?: number } = {},
    companyId?: number | null,
  ): Promise<ReleaseNotesMarkReadResponse> =>
    apiClient.post<ReleaseNotesMarkReadResponse>(
      '/release_notes/mark_read',
      payload,
      companyId ? { companyId } : {},
    ),
};
