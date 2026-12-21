import { describe, expect, it } from 'vitest';
import { isPublicIntakePath, isPublicPath, isPublicW9Path, isPublicWebsitePath } from './public-routes';

describe('isPublicPath', () => {
  it('lets the legal pages render without waiting for sign-in', () => {
    expect(isPublicPath('/privacy')).toBe(true);
    expect(isPublicPath('/terms')).toBe(true);
    expect(isPublicPath('/privacy/')).toBe(true);
  });

  it('allows W-9 invite links with a fragment and no path suffix', () => {
    expect(isPublicPath(new URL('https://payroll.example.test/w9#t=fixture').pathname)).toBe(true);
    expect(isPublicPath('/w9/')).toBe(true);
  });

  it('allows the isolated assisted W-4 path and no subpaths', () => {
    expect(isPublicPath('/assisted-w4')).toBe(true);
    expect(isPublicPath('/assisted-w4/')).toBe(true);
    expect(isPublicPath('/assisted-w4/extra')).toBe(false);
  });

  it('allows the invitation landing page for one invited login and no other subpaths', () => {
    expect(isPublicPath('/login/invite/42')).toBe(true);
    expect(isPublicPath('/login/invite/')).toBe(false);
    expect(isPublicPath('/login/invite/42/extra')).toBe(false);
    expect(isPublicPath('/login/other')).toBe(false);
    expect(['0', '042', 'abc', '-1', '1.5'].some((id) => isPublicPath(`/login/invite/${id}`))).toBe(false);
  });

  it('keeps the existing public pages and nothing else', () => {
    expect(['/', '/login', '/invite'].every(isPublicPath)).toBe(true);
    expect(isPublicPath('/app')).toBe(false);
    expect(isPublicPath('/privacy/extra')).toBe(false);
  });
});

describe('isPublicW9Path', () => {
  it('isolates the W-9 link page and nothing that only starts with the same letters', () => {
    expect(isPublicW9Path(new URL('https://payroll.example.test/w9#t=fixture').pathname)).toBe(true);
    expect(isPublicW9Path('/w9/')).toBe(true);
    expect(['/w9-reviews', '/w99', '/w9/extra', '/assisted-w4'].some(isPublicW9Path)).toBe(false);
  });
});

describe('isPublicWebsitePath', () => {
  it('matches the Website template preview and nothing that only starts with the same letters', () => {
    expect(isPublicWebsitePath('/website-preview')).toBe(true);
    expect(isPublicWebsitePath('/website-preview/accounting_tax_firm/intake/business')).toBe(true);
    expect(isPublicWebsitePath('/website-previews')).toBe(false);
    expect(isPublicWebsitePath('/app/website')).toBe(false);
  });
});

describe('isPublicIntakePath', () => {
  it('matches the intake forms at a site root and nothing that only starts with the same letters (#991)', () => {
    expect(['/intake', '/intake/personal', '/intake/business'].every(isPublicIntakePath)).toBe(true);
    expect(isPublicIntakePath('/intakes')).toBe(false);
    expect(isPublicIntakePath('/app/intake')).toBe(false);
    // Part of the public Website surface: no service worker, no analytics.
    expect(isPublicWebsitePath('/intake/personal')).toBe(true);
  });
});
