import { useEffect, useState } from 'react';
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

export function usePortalCounts(): InboxCounts | null {
  const { user } = useAuth();
  const { activeCompanyId } = useCompany();
  const location = useLocation();
  const [counts, setCounts] = useState<{ identity: string; data: InboxCounts } | null>(null);
  const userId = user?.id;
  const role = user?.role;
  const identity = `${userId}:${role}:${activeCompanyId}`;
  useEffect(() => {
    if (!userId || (role === 'client' && !activeCompanyId)) return;
    let active = true;
    let version = 0;
    const refresh = async () => {
      if (document.visibilityState === 'hidden') return;
      const request = ++version;
      try {
        const data = role === 'client'
          ? await clientCounts(activeCompanyId)
          : (await clientInboxApi.counts()).data;
        if (active && version === request) setCounts({ identity, data });
      } catch { if (active && version === request) setCounts(null); }
    };
    let pendingRefresh: ReturnType<typeof setTimeout> | undefined;
    const scheduleRefresh = () => { clearTimeout(pendingRefresh); pendingRefresh = setTimeout(() => void refresh(), 100); };
    void refresh();
    let unsubscribe: (() => void) | undefined;
    if (activeCompanyId) void subscribeToClientPortalThreads(activeCompanyId, {
      onThread: scheduleRefresh,
      onInboxChanged: notifyInboxConsumers,
      onConnected: () => { void refresh(); },
    }, role === 'client' ? 'ClientPortalThreadChannel' : 'ClientInboxChannel').then(cleanup => { if (active) unsubscribe = cleanup; else cleanup(); });
    const timer = window.setInterval(() => void refresh(), 60_000);
    const onRefresh = scheduleRefresh;
    window.addEventListener('focus', onRefresh);
    window.addEventListener('portal-work-changed', onRefresh);
    document.addEventListener('visibilitychange', onRefresh);
    return () => {
      active = false;
      unsubscribe?.();
      clearInterval(timer);
      clearTimeout(pendingRefresh);
      window.removeEventListener('focus', onRefresh);
      window.removeEventListener('portal-work-changed', onRefresh);
      document.removeEventListener('visibilitychange', onRefresh);
    };
  }, [identity, userId, role, activeCompanyId, location.key]);
  return counts?.identity === identity ? counts.data : null;
}
