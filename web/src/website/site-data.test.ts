// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { DEMO_SITES } from './demo-sites';
import { contrastRatio, findPage, navigationPages, readEmbeddedSiteData, safeApplicationLink, safeEmailHref, safeHttpsUrl, safeLink, safePhoneHref, siteColors } from './site-data';

describe('public Website site data', () => {
  it('recognizes HTTPS application links without changing the case of the path', () => {
    expect(safeApplicationLink('HTTPS://example.com/jobs/ApplyNow', '')).toEqual({
      kind: 'external', href: 'https://example.com/jobs/ApplyNow',
    });
  });

  it('keeps unlisted custom pages reachable and hidden ones unpublished', () => {
    const site = DEMO_SITES.employer_business;
    const page = { ...site.pages[0], page_key: 'custom-1', slug: 'join-us', show_in_nav: false };
    const data = { ...site, pages: [...site.pages, page] };
    expect(findPage(data, '/join-us/')).toBe(page);
    expect(navigationPages(data)).not.toContain(page);
    page.visible = false;
    expect(findPage(data, '/join-us/')).toBeUndefined();
  });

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

  it('keeps relative links inside the website, including encoded dot segments', () => {
    const base = '/website-preview/accounting_tax_firm';
    expect(safeLink('/services/../contact?x=1#form', base)).toEqual({ kind: 'internal', to: `${base}/contact?x=1#form` });
    expect(safeLink('/./about/', base)).toEqual({ kind: 'internal', to: `${base}/about` });
    expect(safeLink('/about/..', base)).toEqual({ kind: 'internal', to: base });
    for (const escape of ['/../../app', '/%2e%2e/%2e%2e/app', '/%2E%2E/app', '/about/../../app', '/a%2fb', '/a%5c..%5capp', '/%zz']) {
      expect(safeLink(escape, base), escape).toBeNull();
    }
    expect(safeLink('/../app', '')).toBeNull();
  });

  it('builds mailto:, tel:, and https: targets only from safe values', () => {
    expect(safeEmailHref('office@harbor.example.test')).toBe('mailto:office@harbor.example.test');
    for (const email of ['office@harbor.example.test?bcc=all@example.test', 'javascript:alert(1)@x.test', 'no-at-sign', '', undefined]) {
      expect(safeEmailHref(email), String(email)).toBeNull();
    }
    expect(safePhoneHref('(671) 555-0142')).toBe('tel:6715550142');
    expect(safePhoneHref('+1 (671) 555-0142')).toBe('tel:+16715550142');
    for (const phone of ['call us', '555', 'javascript:alert(1)', '671-555-0142;ext', undefined]) {
      expect(safePhoneHref(phone), String(phone)).toBeNull();
    }
    expect(safeHttpsUrl('https://cdn.example.test/logo.png')).toBe('https://cdn.example.test/logo.png');
    for (const url of ['http://cdn.example.test/logo.png', 'https://user:pw@cdn.example.test/x.png', 'javascript:alert(1)', 'https://', '//cdn.example.test/x', undefined]) {
      expect(safeHttpsUrl(url), String(url)).toBeNull();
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
