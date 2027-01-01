import { useCallback, useEffect, useSyncExternalStore } from 'react';
import { useLocation } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { clientDashboardApi, clientPortalThreadsApi } from '@/services/api';
import { subscribeToClientPortalThreads } from '@/services/clientPortalCable';
import { clientInboxApi, type InboxCounts } from '@/services/clientInbox';

let pendingSignal: ReturnType<typeof setTimeout> | undefined;
function notifyInboxConsumers(): void {
  if (pendingSignal) return;
  pendingSignal = setTimeout(() => {
    pendingSignal = undefined;
    window.dispatchEvent(new Event('portal-work-changed'));
  }, 50);
}

// Re-reads the counts only. Unlike portal-work-changed, nothing reloads an open conversation,
// so a mark-read can't cause another mark-read.
const COUNTS_STALE = 'portal-counts-stale';
export function refreshPortalCounts(): void {
  globalThis.window?.dispatchEvent(new Event(COUNTS_STALE));
}

// B-04: live pending changes for a client company with payroll.firm_ops on.
// Off, or if the lookup fails, the count stays 0 as before.
async function clientPendingChanges(companyId: number | null): Promise<number> {
  try {
    const summary = (await clientDashboardApi.summary({ fields: 'counts' }, companyId ?? undefined)).data;
    return summary.enabled ? summary.pending_changes : 0;
  } catch {
    return 0;
  }
}

async function clientCounts(companyId: number | null): Promise<InboxCounts> {
  const [unread, pendingChanges] = await Promise.all([clientPortalThreadsApi.unreadCount(), clientPendingChanges(companyId)]);
  return { unread_count: unread.data.unread_count, waiting_count: 0, unread_messages: 0, unread_documents: 0, pending_changes: pendingChanges };
}

/**
 * One count feed (one read at a time and one live connection) per user, role
 * and client, shared by every badge that shows it. Page changes don't touch
 * it: the connection lives until the last badge for that identity unmounts or
 * the identity changes, and reconnects on its own after a dropped connection.
 */
type CountFeed = {
  data: InboxCounts | null;
  listeners: Set<() => void>;
  users: number;
  navigated: (locationKey: string) => void;
  stop: () => void;
};

const feeds = new Map<string, CountFeed>();

function startFeed(identity: string, role: string | undefined, companyId: number | null, locationKey: string): CountFeed {
  let stopped = false;
  let live = false;
  let lastLocationKey = locationKey;
  let version = 0;
  let pendingRefresh: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe: (() => void) | undefined;
  const feed: CountFeed = { data: null, listeners: new Set(), users: 0, navigated: () => undefined, stop: () => undefined };
  const publish = (data: InboxCounts | null) => {
    feed.data = data;
    for (const listener of feed.listeners) listener();
  };
  const refresh = async () => {
    if (stopped || document.visibilityState === 'hidden') return;
    const request = ++version;
    try {
      const data = role === 'client'
        ? await clientCounts(companyId)
        // The Inbox page opts in to the list of work sent to clients.
        : (await clientInboxApi.counts()).data;
      if (!stopped && version === request) publish(data);
    } catch { if (!stopped && version === request) publish(null); }
  };
  const scheduleRefresh = () => { clearTimeout(pendingRefresh); pendingRefresh = setTimeout(() => void refresh(), 100); };
  void refresh();
  if (companyId) void subscribeToClientPortalThreads(companyId, {
    onThread: scheduleRefresh,
    onInboxChanged: notifyInboxConsumers,
    onConnected: () => { live = true; void refresh(); },
    onError: () => { live = false; },
  }, role === 'client' ? 'ClientPortalThreadChannel' : 'ClientInboxChannel').then(cleanup => { if (stopped) cleanup(); else unsubscribe = cleanup; });
  const timer = window.setInterval(() => void refresh(), 60_000);
  window.addEventListener('focus', scheduleRefresh);
  window.addEventListener('portal-work-changed', scheduleRefresh);
  window.addEventListener(COUNTS_STALE, scheduleRefresh);
  document.addEventListener('visibilitychange', scheduleRefresh);
  // While connected, the server pushes every change. Without a connection,
  // a page change re-reads the counts as it always has.
  feed.navigated = (key) => {
    if (key === lastLocationKey) return;
    lastLocationKey = key;
    if (!live) scheduleRefresh();
  };
  feed.stop = () => {
    // A second (queued) stop must not evict a newer feed for the same identity.
    if (stopped) return;
    stopped = true;
    if (feeds.get(identity) === feed) feeds.delete(identity);
    unsubscribe?.();
    clearInterval(timer);
    clearTimeout(pendingRefresh);
    window.removeEventListener('focus', scheduleRefresh);
    window.removeEventListener('portal-work-changed', scheduleRefresh);
    window.removeEventListener(COUNTS_STALE, scheduleRefresh);
    document.removeEventListener('visibilitychange', scheduleRefresh);
  };
  feeds.set(identity, feed);
  return feed;
}

export function usePortalCounts(): InboxCounts | null {
  const { user } = useAuth();
  const { activeCompanyId } = useCompany();
  const location = useLocation();
  const userId = user?.id;
  const role = user?.role;
  const identity = `${userId}:${role}:${activeCompanyId}`;
  const enabled = Boolean(userId) && role !== 'tax_only' && !(role === 'client' && !activeCompanyId);
  const locationKey = location.key;
  const subscribe = useCallback((onChange: () => void) => {
    if (!enabled) return () => undefined;
    const feed = feeds.get(identity) ?? startFeed(identity, role, activeCompanyId, locationKey);
    feed.users += 1;
    feed.listeners.add(onChange);
    return () => {
      feed.listeners.delete(onChange);
      feed.users -= 1;
      // A remount in the same commit (Strict Mode, a moved badge) keeps the feed.
      queueMicrotask(() => { if (feed.users === 0) feed.stop(); });
    };
    // locationKey only seeds a new feed; a page change must not resubscribe.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [enabled, identity, role, activeCompanyId]);
  const counts = useSyncExternalStore(subscribe, () => (enabled ? feeds.get(identity)?.data ?? null : null));
  useEffect(() => {
    if (enabled) feeds.get(identity)?.navigated(locationKey);
  }, [enabled, identity, locationKey]);
  return counts;
}
