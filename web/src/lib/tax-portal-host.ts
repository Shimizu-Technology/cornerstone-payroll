// Branded Tax Client Portal hosts (#990): <portal_host_label>.portal.<base
// domain>. The base domain comes only from VITE_TAX_PORTAL_BASE_DOMAIN, the
// same value the API reads from TAX_PORTAL_BASE_DOMAIN; with none configured
// no hostname is a portal host. Never write a domain into code here.

const HOST_LABEL = /^(?!xn--)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const BASE_DOMAIN = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const LOCAL_HOSTNAMES = new Set(['localhost', '127.0.0.1']);
/** Development only: the simulated portal host survives in-app navigation and reloads in this tab. */
export const SIMULATED_PORTAL_HOST_KEY = 'tax-portal:simulated-host';

// Keep aligned with TenantSubdomainRegistry::RESERVED_SLUGS in the API.
const RESERVED_LABELS = new Set([
  'payroll', 'api', 'employee-api', 'clerk', 'clkmail', 'accounts', 'www', 'staging', 'mail', 'admin', 'app', 'my',
  'status', 'docs', 'support', 'tax', 'aire', 'aire-api', 'plane', 'shimizu', 'portal', 'sites',
]);

type PortalEnv = { VITE_TAX_PORTAL_BASE_DOMAIN?: string; [key: string]: unknown };

export interface TaxPortalHost {
  host: string;
  label: string;
}

/**
 * The configured base domain. Hosts add ".portal." themselves, so a value set
 * with a leading "portal." by mistake is read without it, and a host never
 * doubles into "...portal.portal...".
 */
export function taxPortalBaseDomain(env: PortalEnv = import.meta.env): string | null {
  const raw = typeof env.VITE_TAX_PORTAL_BASE_DOMAIN === 'string' ? env.VITE_TAX_PORTAL_BASE_DOMAIN.trim().toLowerCase().replace(/\.$/, '') : '';
  const value = raw.startsWith('portal.') ? raw.slice('portal.'.length) : raw;
  return value && BASE_DOMAIN.test(value) ? value : null;
}

/** Mirrors Organization#portal_host_label validation: a lowercase DNS label, never punycode or a reserved word. */
export function isValidPortalHostLabel(label: string): boolean {
  return HOST_LABEL.test(label) && !RESERVED_LABELS.has(label);
}

/** Why a label can't be used, in plain words, or null when it can. */
export function portalHostLabelProblem(label: string): string | null {
  if (!label) return 'Enter a web address name.';
  if (label.length > 63) return 'Use 63 characters or fewer.';
  if (label.startsWith('xn--')) return 'Use plain letters and numbers only.';
  if (!HOST_LABEL.test(label)) return 'Use lowercase letters, numbers and hyphens, starting and ending with a letter or number.';
  if (RESERVED_LABELS.has(label)) return 'That name is reserved. Choose another.';
  return null;
}

export function portalHostFor(label: string, baseDomain: string | null): string | null {
  return baseDomain && isValidPortalHostLabel(label) ? `${label}.portal.${baseDomain}` : null;
}

function parsePortalHost(host: string, baseDomain: string | null): TaxPortalHost | null {
  const normalized = host.toLowerCase().replace(/\.$/, '');
  const [label, middle, ...rest] = normalized.split('.');
  const domain = rest.join('.');
  if (middle !== 'portal' || !label || !BASE_DOMAIN.test(domain)) return null;
  if (baseDomain && domain !== baseDomain) return null;
  return isValidPortalHostLabel(label) ? { host: normalized, label } : null;
}

function simulatedHost(location: Pick<Location, 'search'>, storage: Pick<Storage, 'getItem' | 'setItem' | 'removeItem'> | null): string | null {
  const requested = new URLSearchParams(location.search).get('portalHost');
  try {
    if (requested === '') storage?.removeItem(SIMULATED_PORTAL_HOST_KEY);
    else if (requested) storage?.setItem(SIMULATED_PORTAL_HOST_KEY, requested);
    return requested || (requested === '' ? null : storage?.getItem(SIMULATED_PORTAL_HOST_KEY) ?? null);
  } catch {
    return requested || null;
  }
}

function sessionStore(): Storage | null {
  try {
    return globalThis.sessionStorage ?? null;
  } catch {
    return null;
  }
}

/**
 * The branded portal host this page is served on, or null. On localhost in
 * development, ?portalHost=<label>.portal.<domain> simulates one (and
 * ?portalHost= clears it); without a configured base domain any domain is
 * accepted there, so mocked browser tests need no build setting.
 */
export function taxPortalHost(
  location: Pick<Location, 'hostname' | 'search'>,
  development = false,
  baseDomain: string | null = taxPortalBaseDomain(),
  storage: Pick<Storage, 'getItem' | 'setItem' | 'removeItem'> | null = sessionStore(),
): TaxPortalHost | null {
  const hostname = location.hostname.toLowerCase().replace(/\.$/, '');
  if (development && LOCAL_HOSTNAMES.has(hostname)) {
    const simulated = simulatedHost(location, storage);
    return simulated ? parsePortalHost(simulated, baseDomain) : null;
  }
  return baseDomain ? parsePortalHost(hostname, baseDomain) : null;
}
