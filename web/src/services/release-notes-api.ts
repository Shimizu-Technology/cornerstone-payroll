import { apiClient } from '@/services/api';

export type ReleaseNoteCategory = 'new' | 'changed' | 'fixed' | 'moved' | 'summary';
export type ReleaseNoteAudience = 'firm_staff' | 'client_portal' | 'employee';
export type ReleaseNoteStatus = 'draft' | 'approved' | 'published';

export interface ReleaseNoteScreenshot {
  id: number;
  caption: string;
  url: string;
  content_type?: string;
  byte_size?: number;
  width?: number | null;
  height?: number | null;
  original_filename?: string;
  position?: number;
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
  published_at: string | null;
  major: boolean;
  unread: boolean;
  screenshots: ReleaseNoteScreenshot[];
}

export interface AdminReleaseNoteItem {
  id: number;
  external_key: string | null;
  title: string;
  what_changed: string;
  why: string;
  where_label: string | null;
  where_path: string | null;
  who_it_affects: string | null;
  resolved_who_it_affects: string;
  audience: ReleaseNoteAudience;
  category: ReleaseNoteCategory;
  released_on: string;
  status: ReleaseNoteStatus;
  published_at: string | null;
  approved_at: string | null;
  approved_by_id: number | null;
  approved_by_name: string | null;
  created_by_name: string | null;
  updated_by_name: string | null;
  published_by_name: string | null;
  module_switch_key: string | null;
  platform_module_key: string | null;
  required_capability: string | null;
  major: boolean;
  screenshots: ReleaseNoteScreenshot[];
  lock_version: number;
  created_at: string;
  updated_at: string;
}

export interface ReleaseNoteGateOption {
  key: string;
  label: string;
  audience_label?: string;
}

export interface ReleaseNoteGateOptions {
  module_switch_keys: ReleaseNoteGateOption[];
  platform_module_keys: ReleaseNoteGateOption[];
  required_capabilities: ReleaseNoteGateOption[];
}

export interface AdminReleaseNotesIndexResponse {
  release_notes: AdminReleaseNoteItem[];
  gate_options: ReleaseNoteGateOptions;
  permissions: {
    can_approve: boolean;
  };
}

export interface AdminReleaseNoteWritePayload {
  title: string;
  what_changed: string;
  why: string;
  where_label: string | null;
  where_path: string | null;
  who_it_affects: string | null;
  audience: Exclude<ReleaseNoteAudience, 'employee'>;
  category: ReleaseNoteCategory;
  released_on: string;
  module_switch_key: string | null;
  platform_module_key: string | null;
  required_capability: string | null;
  major: boolean;
  external_key?: string | null;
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

export function formatReleaseDate(isoDate: string): string {
  const parts = isoDate.split('-').map(Number);
  if (parts.length !== 3 || parts.some(Number.isNaN)) return isoDate;
  const [year, month, day] = parts;
  const date = new Date(Date.UTC(year, month - 1, day));
  return new Intl.DateTimeFormat('en-US', {
    month: 'long',
    day: 'numeric',
    year: 'numeric',
    timeZone: 'UTC',
  }).format(date);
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

export function formatReleaseNoteWhoItAffects(label: string): string {
  return label.replace(/^Client portal users using Client Portal$/i, 'Client portal users');
}

export function resolveReleaseNoteWhoItAffects(
  note: {
    who_it_affects?: string | null;
    audience: ReleaseNoteAudience;
    required_capability?: string | null;
    module_switch_key?: string | null;
    platform_module_key?: string | null;
  },
  gateOptions: ReleaseNoteGateOptions,
): string {
  const custom = note.who_it_affects?.trim();
  if (custom) return custom;

  let base: string;
  if (note.audience === 'client_portal') {
    base = 'Client portal users';
  } else if (note.audience === 'employee') {
    base = 'Employees';
  } else {
    const capabilityOption = note.required_capability
      ? gateOptions.required_capabilities.find((opt) => opt.key === note.required_capability)
      : undefined;
    base = capabilityOption?.audience_label || 'Firm staff';
  }

  let feature: string | undefined;
  if (note.module_switch_key) {
    feature = gateOptions.module_switch_keys.find((opt) => opt.key === note.module_switch_key)?.label;
  } else if (note.platform_module_key) {
    feature = gateOptions.platform_module_keys.find((opt) => opt.key === note.platform_module_key)?.label;
  }

  if (
    note.audience === 'client_portal' &&
    (note.module_switch_key === 'client_portal_enabled' || feature?.toLowerCase() === 'client portal')
  ) {
    feature = undefined;
  }

  return feature ? `${base} using ${feature}` : base;
}

function normalizeScreenshotEndpoint(url: string): string {
  if (url.startsWith('/api/v1/')) {
    return url.slice('/api/v1'.length);
  }
  return url;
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

  fetchScreenshotBlob: async (url: string, companyId?: number | null): Promise<Blob> => {
    const endpoint = normalizeScreenshotEndpoint(url);
    const options = companyId === undefined
      ? { notifyMaintenance: false }
      : { companyId, notifyMaintenance: false };
    const { blob } = await apiClient.getBlobWithParams(endpoint, undefined, options);
    return blob;
  },
};

export const adminReleaseNotesApi = {
  list: (params: { status?: string; audience?: string } = {}): Promise<AdminReleaseNotesIndexResponse> =>
    apiClient.get<AdminReleaseNotesIndexResponse>('/admin/release_notes', params, { companyId: null }),

  create: (payload: AdminReleaseNoteWritePayload): Promise<{ release_note: AdminReleaseNoteItem }> =>
    apiClient.post<{ release_note: AdminReleaseNoteItem }>(
      '/admin/release_notes',
      { release_note: payload },
      { companyId: null },
    ),

  update: (
    id: number,
    payload: AdminReleaseNoteWritePayload,
    lockVersion: number,
  ): Promise<{ release_note: AdminReleaseNoteItem }> =>
    apiClient.patch<{ release_note: AdminReleaseNoteItem }>(
      `/admin/release_notes/${id}`,
      { release_note: payload, lock_version: lockVersion },
      { companyId: null },
    ),

  destroy: (id: number, lockVersion: number): Promise<void> =>
    apiClient.delete<void>(`/admin/release_notes/${id}`, {
      companyId: null,
      data: { lock_version: lockVersion },
    }),

  approve: (id: number, lockVersion: number): Promise<{ release_note: AdminReleaseNoteItem }> =>
    apiClient.post<{ release_note: AdminReleaseNoteItem }>(
      `/admin/release_notes/${id}/approve`,
      { lock_version: lockVersion },
      { companyId: null },
    ),

  publish: (id: number, lockVersion: number): Promise<{ release_note: AdminReleaseNoteItem }> =>
    apiClient.post<{ release_note: AdminReleaseNoteItem }>(
      `/admin/release_notes/${id}/publish`,
      { lock_version: lockVersion },
      { companyId: null },
    ),

  unpublish: (id: number, lockVersion: number): Promise<{ release_note: AdminReleaseNoteItem }> =>
    apiClient.post<{ release_note: AdminReleaseNoteItem }>(
      `/admin/release_notes/${id}/unpublish`,
      { lock_version: lockVersion },
      { companyId: null },
    ),

  uploadScreenshot: (
    id: number,
    file: File,
    caption: string,
    lockVersion: number,
  ): Promise<{ release_note: AdminReleaseNoteItem; screenshot_id: number }> => {
    const formData = new FormData();
    formData.append('file', file);
    formData.append('caption', caption);
    formData.append('lock_version', String(lockVersion));
    return apiClient.postForm<{ release_note: AdminReleaseNoteItem; screenshot_id: number }>(
      `/admin/release_notes/${id}/screenshots`,
      formData,
      { companyId: null },
    );
  },

  deleteScreenshot: (
    id: number,
    screenshotId: number,
    lockVersion: number,
  ): Promise<{ release_note: AdminReleaseNoteItem }> =>
    apiClient.delete<{ release_note: AdminReleaseNoteItem }>(
      `/admin/release_notes/${id}/screenshots/${screenshotId}`,
      { companyId: null, data: { lock_version: lockVersion } },
    ),
};
