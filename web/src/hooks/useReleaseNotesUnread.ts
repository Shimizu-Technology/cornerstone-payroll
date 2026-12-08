import { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { supportToken } from '@/support/grant';
import {
  RELEASE_NOTES_CHANGED_EVENT,
  notifyReleaseNotesChanged,
  releaseNotesApi,
  type MajorReleaseBannerNote,
  type ReleaseNotesUnreadResponse,
} from '@/services/release-notes-api';

const ELIGIBLE_ROLES = new Set([
  'super_admin',
  'org_admin',
  'admin',
  'manager',
  'accountant',
  'client',
]);

export function canViewReleaseNotes(role: string | undefined | null): boolean {
  return Boolean(role && ELIGIBLE_ROLES.has(role));
}

export interface ReleaseNotesUnreadState {
  unreadCount: number;
  hasUnread: boolean;
  majorNote: MajorReleaseBannerNote | null;
  dismissMajorNote: (noteId: number) => Promise<void>;
  refresh: () => Promise<void>;
}

const EMPTY_SUMMARY: ReleaseNotesUnreadResponse = {
  unread_count: 0,
  has_unread: false,
  major_note: null,
};

export const ReleaseNotesUnreadContext = createContext<ReleaseNotesUnreadState | null>(null);

export function useReleaseNotesUnreadSource(enabled = true): ReleaseNotesUnreadState {
  const { user } = useAuth();
  const { activeCompanyId } = useCompany();
  const userId = user?.id;
  const role = user?.role;
  const isClient = role === 'client';
  const eligible = enabled && !supportToken && Boolean(userId) && canViewReleaseNotes(role) && (!isClient || Boolean(activeCompanyId));
  const identity = `${userId ?? 'anon'}:${role ?? 'none'}:${isClient ? (activeCompanyId ?? 'none') : 'staff'}`;

  const [state, setState] = useState<{ identity: string; data: ReleaseNotesUnreadResponse } | null>(null);

  const refresh = useCallback(async () => {
    if (!eligible) return;
    try {
      const data = await releaseNotesApi.unreadCount(isClient ? activeCompanyId : undefined);
      setState({ identity, data });
    } catch {
      // Leave unread state quiet if the network check fails.
    }
  }, [eligible, isClient, activeCompanyId, identity]);

  useEffect(() => {
    if (!eligible) return;
    let active = true;

    const load = async () => {
      if (document.visibilityState === 'hidden') return;
      try {
        const data = await releaseNotesApi.unreadCount(isClient ? activeCompanyId : undefined);
        if (active) setState({ identity, data });
      } catch {
        // Ignore transient errors so navigation stays unaffected.
      }
    };

    void load();

    const onChanged = (event: Event) => {
      const custom = event as CustomEvent<ReleaseNotesUnreadResponse | undefined>;
      if (custom.detail) {
        if (active) setState({ identity, data: custom.detail });
      } else {
        void load();
      }
    };

    const onFocus = () => { void load(); };

    window.addEventListener(RELEASE_NOTES_CHANGED_EVENT, onChanged);
    window.addEventListener('focus', onFocus);

    return () => {
      active = false;
      window.removeEventListener(RELEASE_NOTES_CHANGED_EVENT, onChanged);
      window.removeEventListener('focus', onFocus);
    };
  }, [eligible, isClient, activeCompanyId, identity]);

  const current = state?.identity === identity ? state.data : EMPTY_SUMMARY;

  const dismissMajorNote = useCallback(async (noteId: number) => {
    if (!eligible) return;
    // Optimistically hide the banner so the click feels immediate.
    const optimistic: ReleaseNotesUnreadResponse = {
      unread_count: current.unread_count,
      has_unread: current.has_unread,
      major_note: null,
    };
    setState({ identity, data: optimistic });
    notifyReleaseNotesChanged(optimistic);

    try {
      const updated = await releaseNotesApi.markRead(
        { dismiss_major_note_id: noteId },
        isClient ? activeCompanyId : undefined,
      );
      const summary: ReleaseNotesUnreadResponse = {
        unread_count: updated.unread_count,
        has_unread: updated.has_unread,
        major_note: updated.major_note,
      };
      setState({ identity, data: summary });
      notifyReleaseNotesChanged(summary);
    } catch {
      // Keep banner hidden for this view if the dismiss request fails transiently.
    }
  }, [eligible, current.unread_count, current.has_unread, identity, isClient, activeCompanyId]);

  return useMemo(() => ({
    unreadCount: current.unread_count,
    hasUnread: current.has_unread,
    majorNote: current.major_note,
    dismissMajorNote,
    refresh,
  }), [current.unread_count, current.has_unread, current.major_note, dismissMajorNote, refresh]);
}

export function useReleaseNotesUnread(): ReleaseNotesUnreadState {
  const shared = useContext(ReleaseNotesUnreadContext);
  const fallback = useReleaseNotesUnreadSource(shared === null);
  return shared ?? fallback;
}
