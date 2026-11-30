import { useEffect, useRef } from 'react';
import { useLocation } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { resolveActivityArea } from '@/lib/activity-area';
import { activityApi } from '@/services/activity';
import { supportToken } from '@/support/grant';

const HEARTBEAT_INTERVAL_MS = 120_000; // 2 minutes while tab is visible
const ROUTE_DEBOUNCE_MS = 1_500;

/**
 * Sends lightweight, throttled, privacy-safe presence heartbeats while a
 * signed-in staff or client user has the tab visible. Never sends query
 * strings, form contents, SSNs, or amounts; pauses completely when hidden or
 * during view-as support sessions.
 */
export function useActivityHeartbeat(): void {
  const { user, isAuthenticated } = useAuth();
  const { activeCompanyId } = useCompany();
  const { pathname } = useLocation();
  const lastSentRef = useRef<{ key: string; at: number } | null>(null);

  const enabled = Boolean(
    isAuthenticated &&
    user &&
    user.role !== 'employee' &&
    user.role !== 'portal_employee' &&
    !supportToken
  );

  const isClient = user?.role === 'client';
  const { area, payPeriodId } = resolveActivityArea(pathname, isClient);
  const companyId = activeCompanyId ?? null;
  const contextKey = `${user?.id ?? 'none'}:${area}:${companyId ?? 'none'}:${payPeriodId ?? 'none'}`;

  useEffect(() => {
    if (!enabled) return;

    const sendIfNeeded = (forceOnInterval = false) => {
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;

      const now = Date.now();
      const last = lastSentRef.current;
      if (last && last.key === contextKey && now - last.at < HEARTBEAT_INTERVAL_MS - 5_000) {
        if (!forceOnInterval) return;
      }

      lastSentRef.current = { key: contextKey, at: now };
      void activityApi.heartbeat({
        area,
        company_id: companyId,
        pay_period_id: payPeriodId,
      }).catch(() => {
        // Presence heartbeats are best-effort and must never interrupt user work.
      });
    };

    const debounceTimer = window.setTimeout(() => sendIfNeeded(false), ROUTE_DEBOUNCE_MS);
    const intervalId = window.setInterval(() => sendIfNeeded(true), HEARTBEAT_INTERVAL_MS);

    const handleVisibilityChange = () => {
      if (document.visibilityState === 'visible') {
        sendIfNeeded(false);
      }
    };
    document.addEventListener('visibilitychange', handleVisibilityChange);

    return () => {
      window.clearTimeout(debounceTimer);
      window.clearInterval(intervalId);
      document.removeEventListener('visibilitychange', handleVisibilityChange);
    };
  }, [enabled, contextKey, area, companyId, payPeriodId]);
}
