import { useEffect, useState } from 'react';
import { apiClient, type CompanyListItem } from '@/services/api';

const logoCache = new Map<string, string>();
const inflight = new Map<string, Promise<string | null>>();

function cacheKeyFor(companyId: number, digest: string): string {
  return `${companyId}:${digest}`;
}

function evictStaleForCompany(companyId: number, keepKey: string): void {
  const prefix = `${companyId}:`;
  for (const [key, url] of logoCache.entries()) {
    if (key.startsWith(prefix) && key !== keepKey) {
      URL.revokeObjectURL(url);
      logoCache.delete(key);
    }
  }
}

export function clearClientBrandLogoCache(): void {
  for (const url of logoCache.values()) {
    if (typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(url);
  }
  logoCache.clear();
  inflight.clear();
}

function loadClientLogo(companyId: number, digest: string): Promise<string | null> {
  const key = cacheKeyFor(companyId, digest);
  const cached = logoCache.get(key);
  if (cached) return Promise.resolve(cached);

  const pending = inflight.get(key);
  if (pending) return pending;

  const request = apiClient
    .getBlobWithParams('/client/employee_app_settings/logo', undefined, {
      companyId,
      notifyMaintenance: false,
    })
    .then(({ blob }) => {
      if (typeof URL.createObjectURL !== 'function') return null;
      const objectUrl = URL.createObjectURL(blob);
      evictStaleForCompany(companyId, key);
      logoCache.set(key, objectUrl);
      return objectUrl;
    })
    .catch(() => null)
    .finally(() => {
      inflight.delete(key);
    });

  inflight.set(key, request);
  return request;
}

/**
 * Loads the active company's logo for the client portal sidebar and mobile
 * header through the authenticated client endpoint, so it works for every
 * client user (managers and viewers) even when the employee subdomain is off.
 */
export function useClientBrandLogo(
  company: Pick<CompanyListItem, 'id' | 'brand_logo_digest' | 'brand_external_logo_url'> | null | undefined,
  enabled: boolean,
): string | null {
  const companyId = company?.id ?? null;
  const digest = company?.brand_logo_digest ?? null;
  const externalUrl = company?.brand_external_logo_url ?? null;

  const initial = enabled && companyId != null && digest
    ? (logoCache.get(cacheKeyFor(companyId, digest)) ?? null)
    : (enabled ? externalUrl : null);

  const [logoUrl, setLogoUrl] = useState<string | null>(initial);

  useEffect(() => {
    if (!enabled || companyId == null) {
      setLogoUrl(null);
      return undefined;
    }
    if (!digest) {
      setLogoUrl(externalUrl);
      return undefined;
    }

    const cached = logoCache.get(cacheKeyFor(companyId, digest));
    if (cached) {
      setLogoUrl(cached);
      return undefined;
    }

    let cancelled = false;
    setLogoUrl(null);
    void loadClientLogo(companyId, digest).then((url) => {
      if (!cancelled) setLogoUrl(url);
    });
    return () => {
      cancelled = true;
    };
  }, [companyId, digest, enabled, externalUrl]);

  return logoUrl;
}
