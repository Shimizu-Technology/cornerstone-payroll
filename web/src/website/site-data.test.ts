// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { DEMO_SITES } from './demo-sites';
import { contrastRatio, findPage, readEmbeddedSiteData, safeLink, siteColors } from './site-data';

describe('public Website site data', () => {
  afterEach(() => document.getElementById('tenant-site-data')?.remove());

  const embed = (text: string, type = 'application/json'): void => {
    const script = document.createElement('script');
    script.id = 'tenant-site-data';
    script.type = type;
    script.textContent = text;
    document.body.appendChild(script);
  };

  it('reads site data a static bundle embeds and ignores anything malformed', () => {
    embed(JSON.stringify(DEMO_SITES.employer_business));
    expect(readEmbeddedSiteData()?.site.site_host_label).toBe('reef-and-rye');

    document.getElementById('tenant-site-data')?.remove();
    embed('{not json');
    expect(readEmbeddedSiteData()).toBeNull();

    document.getElementById('tenant-site-data')?.remove();
    embed(JSON.stringify({ ...DEMO_SITES.employer_business, site: { ...DEMO_SITES.employer_business.site, template_key: 'casino' } }));
    expect(readEmbeddedSiteData()).toBeNull();

    document.getElementById('tenant-site-data')?.remove();
    embed(JSON.stringify(DEMO_SITES.employer_business), 'text/plain');
    expect(readEmbeddedSiteData()).toBeNull();
  });

  it('finds pages by slug below the site root', () => {
    const data = DEMO_SITES.accounting_tax_firm;
    expect(findPage(data, '')?.page_key).toBe('home');
    expect(findPage(data, '/resources/')?.page_key).toBe('resource');
    expect(findPage(data, '/RESOURCES')?.page_key).toBe('resource');
    expect(findPage(data, '/missing')).toBeUndefined();
  });

  it('follows only relative site paths and https links', () => {
    expect(safeLink('/contact', '/preview/x')).toEqual({ kind: 'internal', to: '/preview/x/contact' });
    expect(safeLink('/', '')).toEqual({ kind: 'internal', to: '/' });
    expect(safeLink('https://www.irs.gov/forms-pubs/about-form-2848', '')).toEqual({ kind: 'external', href: 'https://www.irs.gov/forms-pubs/about-form-2848' });
    for (const unsafe of ['javascript:alert(1)', '//evil.example.test', 'http://plain.example.test', 'data:text/html,hi', 'https://user:pw@example.test', undefined]) {
      expect(safeLink(unsafe, '')).toBeNull();
    }
  });

  it('keeps brand colors readable and falls back when a brand color fails contrast', () => {
    const dark = siteColors('#1d3a5f', '#c08a2e', { primary: '#000080', accent: '#0f766e' });
    expect(dark.onPrimary).toBe('#ffffff');
    expect(contrastRatio(dark.primary, dark.onPrimary)).toBeGreaterThanOrEqual(4.5);

    const light = siteColors('#fde68a', '#fef9c3', { primary: '#1d3a5f', accent: '#0f766e' });
    expect(contrastRatio(light.primary, light.onPrimary)).toBeGreaterThanOrEqual(4.5);
    expect(contrastRatio(light.accent, '#ffffff')).toBeGreaterThanOrEqual(3);
    expect(contrastRatio(light.ink, '#ffffff')).toBeGreaterThanOrEqual(4.5);

    const invalid = siteColors('red', 'javascript:', { primary: '#1d3a5f', accent: '#0f766e' });
    expect(invalid).toEqual({ primary: '#1d3a5f', onPrimary: '#ffffff', ink: '#1d3a5f', accent: '#0f766e' });
  });
});
