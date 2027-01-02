import { useEffect, useRef } from 'react';
import { useLocation } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { resolveActivityArea } from '@/lib/activity-area';
import { activityApi } from '@/services/activity';
import { supportToken } from '@/support/grant';
import { practicePass } from '@/support/practice';

const HEARTBEAT_INTERVAL_MS = 120_000; // 2 minutes while tab is visible
const SAME_CONTEXT_COALESCE_MS = HEARTBEAT_INTERVAL_MS - 5_000;
const CONTEXT_CHANGE_COALESCE_MS = 15_000;
const ROUTE_DEBOUNCE_MS = 1_500;
export const HEARTBEAT_STORAGE_KEY = 'cs_activity_heartbeat_v1';
const HEARTBEAT_CHANNEL_NAME = 'cs_activity_heartbeat_v1';

interface SharedHeartbeatRecord {
  userId: string;
  key: string;
  at: number;
}

function readSharedHeartbeat(userId: string): SharedHeartbeatRecord | null {
  try {
    const raw = window.localStorage.getItem(HEARTBEAT_STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<SharedHeartbeatRecord>;
    if (
      typeof parsed?.userId === 'string' &&
      parsed.userId === userId &&
      typeof parsed.key === 'string' &&
      typeof parsed.at === 'number' &&
      Number.isFinite(parsed.at)
    ) {
      return { userId: parsed.userId, key: parsed.key, at: parsed.at };
    }
  } catch {
    // Storage may be unavailable in private browsing or restricted contexts.
  }
  return null;
}

function writeSharedHeartbeat(record: SharedHeartbeatRecord): void {
  try {
    window.localStorage.setItem(HEARTBEAT_STORAGE_KEY, JSON.stringify(record));
  } catch {
    // Ignore storage quota / privacy errors.
  }
}

/**
 * Sends lightweight, throttled, privacy-safe presence heartbeats while a
 * signed-in staff or client user has the tab visible. Coalesces heartbeats
 * across open browser tabs via BroadcastChannel + localStorage so multiple
 * tabs do not race the server throttle. Never sends query strings, form
 * contents, SSNs, or amounts; pauses completely when hidden or during
 * view-as support sessions and while practicing.
 */
export function useActivityHeartbeat(): void {
  const { user, isAuthenticated } = useAuth();
  const { activeCompanyId } = useCompany();
  const { pathname } = useLocation();
  const lastSentRef = useRef<SharedHeartbeatRecord | null>(null);

  const enabled = Boolean(
    isAuthenticated &&
    user &&
    user.role !== 'employee' &&
    user.role !== 'portal_employee' &&
    user.role !== 'tax_only' &&
    !supportToken && !practicePass
  );

  const userId = String(user?.id ?? 'none');
  const isClient = user?.role === 'client';
  const { area, payPeriodId } = resolveActivityArea(pathname, isClient);
  const companyId = activeCompanyId ?? null;
  const contextKey = `${userId}:${area}:${companyId ?? 'none'}:${payPeriodId ?? 'none'}`;

  useEffect(() => {
    if (!enabled) return;

    let channel: BroadcastChannel | null = null;
    try {
      if (typeof BroadcastChannel !== 'undefined') {
        channel = new BroadcastChannel(HEARTBEAT_CHANNEL_NAME);
        channel.onmessage = (event: MessageEvent<Partial<SharedHeartbeatRecord>>) => {
          const msg = event.data;
          if (
            msg &&
            msg.userId === userId &&
            typeof msg.key === 'string' &&
            typeof msg.at === 'number' &&
            Number.isFinite(msg.at) &&
            msg.at > (lastSentRef.current?.at ?? 0)
          ) {
            lastSentRef.current = { userId: msg.userId, key: msg.key, at: msg.at };
          }
        };
      }
    } catch {
      channel = null;
    }

    const latestRecord = (): SharedHeartbeatRecord | null => {
      const shared = readSharedHeartbeat(userId);
      const local = lastSentRef.current?.userId === userId ? lastSentRef.current : null;
      if (shared && local) {
        return shared.at >= local.at ? shared : local;
      }
      return shared ?? local;
    };

    const sendIfNeeded = () => {
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;

      const now = Date.now();
      const last = latestRecord();
      if (last) {
        lastSentRef.current = last;
        const elapsed = now - last.at;
        if (last.key === contextKey && elapsed < SAME_CONTEXT_COALESCE_MS) {
          return;
        }
        if (last.key !== contextKey && elapsed < CONTEXT_CHANGE_COALESCE_MS) {
          return;
        }
      }

      const record: SharedHeartbeatRecord = { userId, key: contextKey, at: now };
      lastSentRef.current = record;
      writeSharedHeartbeat(record);
      try {
        channel?.postMessage(record);
      } catch {
        // Ignore BroadcastChannel posting errors.
      }

      void activityApi.heartbeat({
        area,
        company_id: companyId,
        pay_period_id: payPeriodId,
      }).catch(() => {
        // Presence heartbeats are best-effort and must never interrupt user work.
      });
    };

    const debounceTimer = window.setTimeout(() => sendIfNeeded(), ROUTE_DEBOUNCE_MS);
    const intervalId = window.setInterval(() => sendIfNeeded(), HEARTBEAT_INTERVAL_MS);

    const handleVisibilityChange = () => {
      if (document.visibilityState === 'visible') {
        sendIfNeeded();
      }
    };
    const handleStorage = (event: StorageEvent) => {
      if (event.key !== HEARTBEAT_STORAGE_KEY || !event.newValue) return;
      const shared = readSharedHeartbeat(userId);
      if (shared && shared.at > (lastSentRef.current?.at ?? 0)) {
        lastSentRef.current = shared;
      }
    };

    document.addEventListener('visibilitychange', handleVisibilityChange);
    window.addEventListener('storage', handleStorage);

    return () => {
      window.clearTimeout(debounceTimer);
      window.clearInterval(intervalId);
      document.removeEventListener('visibilitychange', handleVisibilityChange);
      window.removeEventListener('storage', handleStorage);
      try {
        channel?.close();
      } catch {
        // Ignore close errors.
      }
    };
  }, [enabled, userId, contextKey, area, companyId, payPeriodId]);
}
