import { useEffect, useState } from 'react';
import { apiClient, type CompanyListItem } from '@/services/api';

const logoCache = new Map<string, string>();
const inflight = new Map<string, Promise<string | null>>();
const latestKeyByCompany = new Map<string, string>();
let cacheEpoch = 0;

function normalizeSession(sessionKey: string | number | null | undefined): string {
  if (sessionKey === undefined) return 'default';
  if (sessionKey === null) return 'anon';
  return String(sessionKey);
}

function companyScopeFor(sessionId: string, companyId: number): string {
  return `${sessionId}:${companyId}`;
}

function cacheKeyFor(sessionId: string, companyId: number, digest: string): string {
  return `${sessionId}:${companyId}:${digest}`;
}

function revokeUrl(url: string): void {
  if (typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(url);
}

function evictStaleForCompany(sessionId: string, companyId: number, keepKey: string): void {
  const prefix = `${sessionId}:${companyId}:`;
  for (const [key, url] of logoCache.entries()) {
    if (key.startsWith(prefix) && key !== keepKey) {
      revokeUrl(url);
      logoCache.delete(key);
    }
  }
}

function evictOtherSessions(keepSessionId: string): void {
  const prefix = `${keepSessionId}:`;
  for (const [key, url] of logoCache.entries()) {
    if (!key.startsWith(prefix)) {
      revokeUrl(url);
      logoCache.delete(key);
    }
  }
  for (const scope of latestKeyByCompany.keys()) {
    if (!scope.startsWith(prefix)) {
      latestKeyByCompany.delete(scope);
    }
  }
}

export function clearClientBrandLogoCache(): void {
  cacheEpoch += 1;
  for (const url of logoCache.values()) {
    revokeUrl(url);
  }
  logoCache.clear();
  inflight.clear();
  latestKeyByCompany.clear();
}

function loadClientLogo(sessionId: string, companyId: number, digest: string): Promise<string | null> {
  const key = cacheKeyFor(sessionId, companyId, digest);
  const companyScope = companyScopeFor(sessionId, companyId);
  latestKeyByCompany.set(companyScope, key);

  const cached = logoCache.get(key);
  if (cached) return Promise.resolve(cached);

  const pending = inflight.get(key);
  if (pending) return pending;

  const requestEpoch = cacheEpoch;
  const request = apiClient
    .getBlobWithParams('/client/employee_app_settings/logo', undefined, {
      companyId,
      notifyMaintenance: false,
    })
    .then(({ blob }) => {
      if (requestEpoch !== cacheEpoch) return null;
      if (latestKeyByCompany.get(companyScope) !== key) return null;
      const existing = logoCache.get(key);
      if (existing) return existing;
      if (typeof URL.createObjectURL !== 'function') return null;
      const objectUrl = URL.createObjectURL(blob);
      evictStaleForCompany(sessionId, companyId, key);
      logoCache.set(key, objectUrl);
      return objectUrl;
    })
    .catch(() => null)
    .finally(() => {
      if (inflight.get(key) === request) inflight.delete(key);
    });

  inflight.set(key, request);
  return request;
}

interface LoadedLogoState {
  key: string;
  url: string | null;
}

/**
 * Loads the active company's logo for the client portal sidebar and mobile
 * header through the authenticated client endpoint, so it works for every
 * client user (managers and viewers) even when the employee subdomain is off.
 *
 * Results are keyed by session + company id + logo digest so switching
 * companies or auth sessions never renders a previous company's logo alongside
 * the newly selected company's name on the first render or from a late reply.
 */
export function useClientBrandLogo(
  company: Pick<CompanyListItem, 'id' | 'brand_logo_digest' | 'brand_external_logo_url'> | null | undefined,
  enabled: boolean,
  sessionKey?: string | number | null,
): string | null {
  const companyId = company?.id ?? null;
  const digest = company?.brand_logo_digest ?? null;
  const externalUrl = company?.brand_external_logo_url ?? null;
  const sessionId = normalizeSession(sessionKey);
  const activeKey = enabled && companyId != null && digest
    ? cacheKeyFor(sessionId, companyId, digest)
    : null;

  const [, setLoaded] = useState<LoadedLogoState | null>(() =>
    activeKey ? { key: activeKey, url: logoCache.get(activeKey) ?? null } : null,
  );

  useEffect(() => {
    evictOtherSessions(sessionId);
  }, [sessionId]);

  useEffect(() => {
    if (!enabled || companyId == null) {
      return undefined;
    }

    const companyScope = companyScopeFor(sessionId, companyId);
    if (!activeKey || !digest) {
      latestKeyByCompany.delete(companyScope);
      evictStaleForCompany(sessionId, companyId, '');
      return undefined;
    }

    latestKeyByCompany.set(companyScope, activeKey);

    const cached = logoCache.get(activeKey);
    if (cached) {
      setLoaded((prev) => (prev?.key === activeKey && prev.url === cached ? prev : { key: activeKey, url: cached }));
      return undefined;
    }

    let cancelled = false;
    void loadClientLogo(sessionId, companyId, digest).then((url) => {
      if (!cancelled) {
        setLoaded({ key: activeKey, url });
      }
    });
    return () => {
      cancelled = true;
    };
  }, [activeKey, companyId, digest, enabled, sessionId]);

  if (!enabled || companyId == null) return null;
  if (!digest) return externalUrl;

  const cached = activeKey ? logoCache.get(activeKey) : undefined;
  return cached ?? null;
}
