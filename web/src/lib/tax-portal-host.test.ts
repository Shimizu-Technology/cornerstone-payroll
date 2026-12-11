import { describe, expect, it } from 'vitest';
import {
  isValidPortalHostLabel, portalHostFor, portalHostLabelProblem, SIMULATED_PORTAL_HOST_KEY, taxPortalBaseDomain, taxPortalHost,
} from './tax-portal-host';

const BASE = 'portal-base.example.test';

function memoryStorage(initial: Record<string, string> = {}) {
  const values = new Map(Object.entries(initial));
  return {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => { values.set(key, value); },
    removeItem: (key: string) => { values.delete(key); },
    values,
  };
}

describe('taxPortalBaseDomain', () => {
  it('reads the base domain only from the build setting', () => {
    expect(taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: ' Portal-Base.Example.Test ' })).toBe(BASE);
    expect(taxPortalBaseDomain({})).toBeNull();
    expect(taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: 'not a domain' })).toBeNull();
    expect(taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: 'https://example.test' })).toBeNull();
  });

  it('reads a base domain set with a leading "portal." without it, so hosts never double it', () => {
    expect(taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: `portal.${BASE}` })).toBe(BASE);
    expect(taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: `Portal.${BASE}.` })).toBe(BASE);
    const base = taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: `portal.${BASE}` });
    expect(portalHostFor('sample-firm', base)).toBe(`sample-firm.portal.${BASE}`);
    expect(taxPortalHost({ hostname: `sample-firm.portal.${BASE}`, search: '' }, false, base, null)?.label).toBe('sample-firm');
    expect(taxPortalBaseDomain({ VITE_TAX_PORTAL_BASE_DOMAIN: 'portal.' })).toBeNull();
  });
});

describe('taxPortalHost', () => {
  it('recognizes <label>.portal.<base domain>', () => {
    expect(taxPortalHost({ hostname: `sample-firm.portal.${BASE}`, search: '' }, false, BASE, null))
      .toEqual({ host: `sample-firm.portal.${BASE}`, label: 'sample-firm' });
    expect(taxPortalHost({ hostname: `Sample-Firm.portal.${BASE}.`, search: '' }, false, BASE, null)?.label).toBe('sample-firm');
  });

  it('is never a portal host without a configured base domain', () => {
    expect(taxPortalHost({ hostname: `sample-firm.portal.${BASE}`, search: '' }, false, null, null)).toBeNull();
  });

  it('refuses other domains, reserved and punycode labels, and nested names', () => {
    const host = (hostname: string) => taxPortalHost({ hostname, search: '' }, false, BASE, null);
    expect(host('sample-firm.portal.other.example.test')).toBeNull();
    expect(host(`portal.portal.${BASE}`)).toBeNull();
    expect(host(`sites.portal.${BASE}`)).toBeNull();
    expect(host(`xn--sample.portal.${BASE}`)).toBeNull();
    expect(host(`a.b.portal.${BASE}`)).toBeNull();
    expect(host(`sample-firm.${BASE}`)).toBeNull();
    expect(host(BASE)).toBeNull();
  });

  it('simulates a portal host on localhost in development and remembers it for this tab', () => {
    const storage = memoryStorage();
    const first = taxPortalHost({ hostname: '127.0.0.1', search: '?portalHost=sample-firm.portal.example.test' }, true, null, storage);
    expect(first).toEqual({ host: 'sample-firm.portal.example.test', label: 'sample-firm' });
    expect(storage.values.get(SIMULATED_PORTAL_HOST_KEY)).toBe('sample-firm.portal.example.test');
    expect(taxPortalHost({ hostname: '127.0.0.1', search: '' }, true, null, storage)?.label).toBe('sample-firm');
    expect(taxPortalHost({ hostname: '127.0.0.1', search: '?portalHost=' }, true, null, storage)).toBeNull();
    expect(storage.values.has(SIMULATED_PORTAL_HOST_KEY)).toBe(false);
  });

  it('ignores the simulation outside development and off localhost', () => {
    const search = '?portalHost=sample-firm.portal.example.test';
    expect(taxPortalHost({ hostname: '127.0.0.1', search }, false, null, memoryStorage())).toBeNull();
    expect(taxPortalHost({ hostname: 'payroll.example.test', search }, true, null, memoryStorage())).toBeNull();
  });

  it('keeps a simulated host on the configured base domain when there is one', () => {
    expect(taxPortalHost({ hostname: 'localhost', search: '?portalHost=sample-firm.portal.example.test' }, true, BASE, memoryStorage())).toBeNull();
    expect(taxPortalHost({ hostname: 'localhost', search: `?portalHost=sample-firm.portal.${BASE}` }, true, BASE, memoryStorage())?.label).toBe('sample-firm');
  });
});

describe('portal host labels', () => {
  it('matches the server’s rules', () => {
    expect(isValidPortalHostLabel('sample-firm')).toBe(true);
    expect(isValidPortalHostLabel('a')).toBe(true);
    expect(isValidPortalHostLabel('-sample')).toBe(false);
    expect(isValidPortalHostLabel('sample-')).toBe(false);
    expect(isValidPortalHostLabel('Sample')).toBe(false);
    expect(isValidPortalHostLabel('x'.repeat(64))).toBe(false);
    expect(isValidPortalHostLabel('portal')).toBe(false);
    expect(isValidPortalHostLabel('payroll')).toBe(false);
  });

  it('explains each problem in plain words', () => {
    expect(portalHostLabelProblem('')).toBe('Enter a web address name.');
    expect(portalHostLabelProblem('x'.repeat(64))).toBe('Use 63 characters or fewer.');
    expect(portalHostLabelProblem('xn--abc')).toBe('Use plain letters and numbers only.');
    expect(portalHostLabelProblem('sample_firm')).toMatch(/lowercase letters, numbers and hyphens/);
    expect(portalHostLabelProblem('sites')).toBe('That name is reserved. Choose another.');
    expect(portalHostLabelProblem('sample-firm')).toBeNull();
  });

  it('previews the host only with a base domain and a usable label', () => {
    expect(portalHostFor('sample-firm', BASE)).toBe(`sample-firm.portal.${BASE}`);
    expect(portalHostFor('sample-firm', null)).toBeNull();
    expect(portalHostFor('portal', BASE)).toBeNull();
  });
});
