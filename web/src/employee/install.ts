import { useEffect } from 'react';
import { isStaging } from '@/lib/staging';
import { accentPair, type EmployeeBrand } from './brand';

// Matches the white employee app header (.emp-header) and welcome screen (.emp-auth).
const HEADER_THEME_COLOR = '#ffffff';
const SAFE_TENANT_SLUG = /^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$/;

function initialIcon(brand: EmployeeBrand, size: number): string | null {
  if (typeof CanvasRenderingContext2D === 'undefined') return null;
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = size;
  const context = canvas.getContext('2d');
  if (!context) return null;
  const { accent, ink } = accentPair(brand.decoration);
  context.fillStyle = accent;
  context.fillRect(0, 0, size, size);
  context.fillStyle = ink;
  context.font = `bold ${size * 0.52}px system-ui, sans-serif`;
  context.textAlign = 'center';
  context.textBaseline = 'middle';
  context.fillText(brand.monogram, size / 2, size / 2, size * 0.78);
  return canvas.toDataURL('image/png');
}

function upsertMeta(name: string, content: string): () => void {
  const existing = document.head.querySelector<HTMLMetaElement>(`meta[name="${name}"]`);
  if (existing) {
    const previous = existing.content;
    existing.content = content;
    return () => { existing.content = previous; };
  }
  const meta = document.createElement('meta');
  meta.name = name;
  meta.content = content;
  document.head.append(meta);
  return () => { meta.remove(); };
}

export function useEmployeeInstallMetadata(
  brand: EmployeeBrand,
  enabled: boolean,
  tenantSlug?: string | null,
): void {
  useEffect(() => {
    if (!enabled) return;

    const shortName = brand.appName ?? brand.name;
    const validSlug = tenantSlug && SAFE_TENANT_SLUG.test(tenantSlug) ? tenantSlug : null;
    const cleanups: Array<() => void> = [
      upsertMeta('theme-color', HEADER_THEME_COLOR),
      upsertMeta('apple-mobile-web-app-title', shortName),
      upsertMeta('apple-mobile-web-app-capable', 'yes'),
      upsertMeta('mobile-web-app-capable', 'yes'),
      upsertMeta('apple-mobile-web-app-status-bar-style', 'default'),
    ];
    const elements: HTMLElement[] = [];

    let blobManifestUrl: string | null = null;
    let legacyLogoProbe: HTMLImageElement | null = null;

    if (brand.icons) {
      // Server-generated PNG variants: padded 180x180 apple-touch-icon,
      // 32x32/48x48 favicons, and a real same-origin per-company manifest.
      const touchIcon = document.createElement('link');
      touchIcon.rel = 'apple-touch-icon';
      touchIcon.setAttribute('sizes', '180x180');
      touchIcon.href = brand.icons.appleTouch180;
      elements.push(touchIcon);

      if (!isStaging) {
        const fav32 = document.createElement('link');
        fav32.rel = 'icon';
        fav32.type = 'image/png';
        fav32.setAttribute('sizes', '32x32');
        fav32.href = brand.icons.favicon32;

        const fav48 = document.createElement('link');
        fav48.rel = 'icon';
        fav48.type = 'image/png';
        fav48.setAttribute('sizes', '48x48');
        fav48.href = brand.icons.favicon48;

        elements.push(fav32, fav48);
      }

      if (validSlug) {
        const manifest = document.createElement('link');
        manifest.rel = 'manifest';
        manifest.href = `/manifest/${validSlug}.webmanifest`;
        elements.push(manifest);
      } else if (typeof URL.createObjectURL === 'function') {
        const root = `${window.location.origin}/`;
        blobManifestUrl = URL.createObjectURL(new Blob([JSON.stringify({
          id: root,
          name: brand.name,
          short_name: shortName,
          start_url: root,
          scope: root,
          display: 'standalone',
          theme_color: HEADER_THEME_COLOR,
          background_color: HEADER_THEME_COLOR,
          icons: [
            { src: brand.icons.icon192, sizes: '192x192', type: 'image/png', purpose: 'any' },
            { src: brand.icons.icon512, sizes: '512x512', type: 'image/png', purpose: 'any' },
            { src: brand.icons.maskable512, sizes: '512x512', type: 'image/png', purpose: 'maskable' },
          ],
        })], { type: 'application/manifest+json' }));
        const manifest = document.createElement('link');
        manifest.rel = 'manifest';
        manifest.href = blobManifestUrl;
        elements.push(manifest);
      }
    } else {
      // No uploaded logo variants yet: keep the monogram fallback so companies
      // without a logo (or on the shared host) still get a clean Home Screen tile.
      const icons = [192, 512].flatMap((size) => {
        const src = initialIcon(brand, size);
        return src ? [{ src, sizes: `${size}x${size}`, type: 'image/png', purpose: 'any' }] : [];
      });
      const faviconUrl = brand.logoUrl ?? icons[0]?.src;
      if (faviconUrl && !isStaging) {
        const favicon = document.createElement('link');
        favicon.rel = 'icon';
        favicon.href = faviconUrl;
        elements.push(favicon);
      }

      const touchIcon = document.createElement('link');
      touchIcon.rel = 'apple-touch-icon';
      const touchIconUrl = initialIcon(brand, 180);
      if (touchIconUrl) {
        touchIcon.href = touchIconUrl;
        touchIcon.setAttribute('sizes', '180x180');
      }
      if (touchIconUrl || brand.logoUrl) elements.push(touchIcon);

      if (typeof URL.createObjectURL === 'function') {
        // A blob has no directory for resolving relative URLs. Always launch
        // the employee host's root, including when installed from a deep link.
        const root = `${window.location.origin}/`;
        blobManifestUrl = URL.createObjectURL(new Blob([JSON.stringify({
          id: root,
          name: brand.name,
          short_name: shortName,
          start_url: root,
          scope: root,
          display: 'standalone',
          theme_color: HEADER_THEME_COLOR,
          background_color: HEADER_THEME_COLOR,
          icons,
        })], { type: 'application/manifest+json' }));
        const manifest = document.createElement('link');
        manifest.rel = 'manifest';
        manifest.href = blobManifestUrl;
        elements.push(manifest);
      }

      // Legacy external logo without server variants: use it for touch icon only when square.
      if (brand.logoUrl) {
        legacyLogoProbe = new Image();
        legacyLogoProbe.onload = () => {
          if (legacyLogoProbe && legacyLogoProbe.naturalWidth > 0 && legacyLogoProbe.naturalWidth === legacyLogoProbe.naturalHeight) {
            touchIcon.href = legacyLogoProbe.src;
            touchIcon.setAttribute('sizes', `${legacyLogoProbe.naturalWidth}x${legacyLogoProbe.naturalHeight}`);
          }
        };
        legacyLogoProbe.src = brand.logoUrl;
      }
    }

    document.head.append(...elements);

    return () => {
      if (legacyLogoProbe) legacyLogoProbe.onload = null;
      elements.forEach((element) => element.remove());
      cleanups.forEach((cleanup) => cleanup());
      if (blobManifestUrl) URL.revokeObjectURL(blobManifestUrl);
    };
  }, [brand, enabled, tenantSlug]);
}
