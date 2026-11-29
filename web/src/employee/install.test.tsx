// @vitest-environment jsdom
import { cleanup, render } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { brandFrom, type EmployeeBrand } from './brand';
import { useEmployeeInstallMetadata } from './install';

function Harness({
  brand,
  enabled,
  tenantSlug,
}: {
  brand: EmployeeBrand;
  enabled: boolean;
  tenantSlug?: string | null;
}) {
  useEmployeeInstallMetadata(brand, enabled, tenantSlug);
  return null;
}

const serverIcons = {
  apple_touch_180: 'https://employee-api.example.test/api/v1/public/tenant_branding/icons/harborfinch/v1-0123456789abcdef-apple-touch-180.png',
  icon_192: 'https://employee-api.example.test/api/v1/public/tenant_branding/icons/harborfinch/v1-0123456789abcdef-icon-192.png',
  icon_512: 'https://employee-api.example.test/api/v1/public/tenant_branding/icons/harborfinch/v1-0123456789abcdef-icon-512.png',
  maskable_512: 'https://employee-api.example.test/api/v1/public/tenant_branding/icons/harborfinch/v1-0123456789abcdef-214f44-maskable-512.png',
  favicon_32: 'https://employee-api.example.test/api/v1/public/tenant_branding/icons/harborfinch/v1-0123456789abcdef-favicon-32.png',
  favicon_48: 'https://employee-api.example.test/api/v1/public/tenant_branding/icons/harborfinch/v1-0123456789abcdef-favicon-48.png',
};

describe('useEmployeeInstallMetadata', () => {
  beforeEach(() => {
    document.head.innerHTML = '';
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
    document.head.innerHTML = '';
  });

  it('uses the same-origin manifest and server-generated PNG icons when a logo is uploaded', () => {
    const createObjectURL = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:unused');
    const brand = brandFrom({
      name: 'Harbor Finch Kitchen',
      app_name: 'Harbor Pay',
      logo_url: 'https://employee-api.example.test/api/v1/public/tenant_branding/logo/harborfinch/0123456789abcdef.png',
      icons: serverIcons,
      primary_color: '#214f44',
      accent_color: null,
    });

    const { unmount } = render(<Harness brand={brand} enabled tenantSlug="harborfinch" />);

    expect(createObjectURL).not.toHaveBeenCalled();
    const manifest = document.head.querySelector<HTMLLinkElement>('link[rel="manifest"]');
    expect(manifest?.getAttribute('href')).toBe('/manifest/harborfinch.webmanifest');

    const touchIcon = document.head.querySelector<HTMLLinkElement>('link[rel="apple-touch-icon"]');
    expect(touchIcon?.getAttribute('href')).toBe(serverIcons.apple_touch_180);
    expect(touchIcon?.getAttribute('sizes')).toBe('180x180');

    const favicons = Array.from(document.head.querySelectorAll<HTMLLinkElement>('link[rel="icon"]'));
    expect(favicons.map((link) => [link.getAttribute('sizes'), link.getAttribute('href')])).toEqual([
      ['32x32', serverIcons.favicon_32],
      ['48x48', serverIcons.favicon_48],
    ]);

    expect(document.head.querySelector<HTMLMetaElement>('meta[name="theme-color"]')?.content).toBe('#214f44');
    expect(document.head.querySelector<HTMLMetaElement>('meta[name="apple-mobile-web-app-title"]')?.content).toBe('Harbor Pay');
    expect(document.head.querySelector<HTMLMetaElement>('meta[name="apple-mobile-web-app-capable"]')?.content).toBe('yes');
    expect(document.head.querySelector<HTMLMetaElement>('meta[name="mobile-web-app-capable"]')?.content).toBe('yes');
    expect(document.head.querySelector<HTMLMetaElement>('meta[name="apple-mobile-web-app-status-bar-style"]')?.content).toBe('default');

    unmount();
    expect(document.head.querySelector('link[rel="manifest"]')).toBeNull();
    expect(document.head.querySelector('link[rel="apple-touch-icon"]')).toBeNull();
  });

  it('keeps the monogram blob manifest fallback with tenant theme colors when the company has no uploaded logo', async () => {
    let manifestBlob: Blob | null = null;
    const createObjectURL = vi.spyOn(URL, 'createObjectURL').mockImplementation((obj) => {
      if (obj instanceof Blob) manifestBlob = obj;
      return 'blob:monogram-manifest';
    });
    const revokeObjectURL = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);
    const brand = brandFrom({
      name: 'Coral Cafe',
      app_name: null,
      logo_url: null,
      icons: null,
      primary_color: '#194baa',
      accent_color: null,
    });

    const { unmount } = render(<Harness brand={brand} enabled tenantSlug="coral-cafe" />);

    expect(createObjectURL).toHaveBeenCalledTimes(1);
    expect(document.head.querySelector<HTMLLinkElement>('link[rel="manifest"]')?.getAttribute('href')).toBe('blob:monogram-manifest');
    expect(document.head.querySelector<HTMLMetaElement>('meta[name="theme-color"]')?.content).toBe('#194baa');
    expect(document.head.querySelector<HTMLMetaElement>('meta[name="apple-mobile-web-app-title"]')?.content).toBe('Coral Cafe');
    expect(manifestBlob).not.toBeNull();
    const manifestJson = JSON.parse(await manifestBlob!.text());
    expect(manifestJson.theme_color).toBe('#194baa');
    expect(manifestJson.background_color).toBe(brand.actionTint);

    unmount();
    expect(revokeObjectURL).toHaveBeenCalledWith('blob:monogram-manifest');
  });

  it('attaches nothing when disabled (e.g. subdomain off or support view)', () => {
    const brand = brandFrom({
      name: 'Disabled Co',
      app_name: null,
      logo_url: null,
      icons: serverIcons,
      primary_color: null,
      accent_color: null,
    });

    render(<Harness brand={brand} enabled={false} tenantSlug="disabled-co" />);

    expect(document.head.querySelector('link[rel="manifest"]')).toBeNull();
    expect(document.head.querySelector('link[rel="apple-touch-icon"]')).toBeNull();
    expect(document.head.querySelector('meta[name="apple-mobile-web-app-title"]')).toBeNull();
  });
});
