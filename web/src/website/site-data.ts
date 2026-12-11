import type { WebsitePage, WebsiteSiteData, WebsiteTemplateKey } from './types';

export const TEMPLATE_KEYS: readonly WebsiteTemplateKey[] = ['accounting_tax_firm', 'employer_business'];
export const BUSINESS_INQUIRY_PATH = 'intake/business';
const EMBEDDED_DATA_ID = 'tenant-site-data';
const HEX_COLOR = /^#[0-9a-f]{6}$/i;
const RELATIVE_URL = /^\/(?!\/)[A-Za-z0-9\-._~/?#=&%]*$/;

export function isTemplateKey(value: string | undefined): value is WebsiteTemplateKey {
  return TEMPLATE_KEYS.includes(value as WebsiteTemplateKey);
}

/**
 * Site data a published static bundle embeds as
 * <script type="application/json" id="tenant-site-data">. Reading it is the
 * only data load: a marketing page never calls the API.
 */
export function readEmbeddedSiteData(doc: Document = document): WebsiteSiteData | null {
  const element = doc.getElementById(EMBEDDED_DATA_ID);
  if (!element || element.getAttribute('type') !== 'application/json') return null;
  try {
    const data = JSON.parse(element.textContent ?? '') as Partial<WebsiteSiteData>;
    if (!data.site || !isTemplateKey(data.site.template_key) || !Array.isArray(data.pages)) return null;
    return {
      site: { ...data.site, branding: data.site.branding ?? {}, seo_metadata: data.site.seo_metadata ?? {} },
      pages: data.pages,
    };
  } catch {
    return null;
  }
}

export function visiblePages(data: WebsiteSiteData): WebsitePage[] {
  return data.pages.filter((page) => page.visible).sort((a, b) => a.position - b.position);
}

/** The page at a path below the site root ("" or "/" is the home page). */
export function findPage(data: WebsiteSiteData, path: string): WebsitePage | undefined {
  const slug = path.replace(/^\/+|\/+$/g, '').toLowerCase();
  return visiblePages(data).find((page) => (page.slug === '/' ? '' : page.slug) === slug);
}

export function pagePath(basePath: string, page: Pick<WebsitePage, 'slug'>): string {
  return page.slug === '/' ? basePath || '/' : `${basePath}/${page.slug}`;
}

export type SafeLink = { kind: 'internal'; to: string } | { kind: 'external'; href: string };

/**
 * A section link the template can follow: a relative /path inside the site or
 * an https:// URL. Anything else (javascript:, data:, protocol-relative) is dropped.
 */
export function safeLink(url: string | undefined, basePath: string): SafeLink | null {
  if (!url) return null;
  const trimmed = url.trim();
  if (RELATIVE_URL.test(trimmed)) return { kind: 'internal', to: trimmed === '/' ? basePath || '/' : `${basePath}${trimmed}` };
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol === 'https:' && !parsed.username && !parsed.password) return { kind: 'external', href: parsed.toString() };
  } catch {
    return null;
  }
  return null;
}

function channel(value: number): number {
  const scaled = value / 255;
  return scaled <= 0.03928 ? scaled / 12.92 : ((scaled + 0.055) / 1.055) ** 2.4;
}

function luminance(hex: string): number {
  const [r, g, b] = [1, 3, 5].map((start) => parseInt(hex.slice(start, start + 2), 16));
  return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b);
}

export function contrastRatio(a: string, b: string): number {
  const [lighter, darker] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (lighter + 0.05) / (darker + 0.05);
}

export interface SiteColors {
  primary: string;
  onPrimary: string;
  /** Brand color for text and links on white: the primary when it reads at 4.5:1. */
  ink: string;
  accent: string;
}

/**
 * Brand colors made safe to read: a brand color that can't carry white or
 * near-black text at 4.5:1 falls back to the template default.
 */
export function siteColors(primary: string | undefined, accent: string | undefined, fallback: { primary: string; accent: string }): SiteColors {
  const pick = (value: string | undefined, fallbackValue: string): string => (value && HEX_COLOR.test(value) ? value.toLowerCase() : fallbackValue);
  const brand = pick(primary, fallback.primary);
  const onPrimary = contrastRatio(brand, '#ffffff') >= 4.5 ? '#ffffff' : '#111827';
  const safePrimary = contrastRatio(brand, onPrimary) >= 4.5 ? brand : fallback.primary;
  // The accent draws thin rules and icons on white, so it needs 3:1 there.
  const accentCandidates = [pick(accent, fallback.accent), fallback.accent, safePrimary];
  const safeAccent = accentCandidates.find((color) => contrastRatio(color, '#ffffff') >= 3) ?? '#334155';
  const ink = contrastRatio(safePrimary, '#ffffff') >= 4.5 ? safePrimary : '#111827';
  return { primary: safePrimary, onPrimary: safePrimary === brand ? onPrimary : '#ffffff', ink, accent: safeAccent };
}

export function formatTitle(template: string | undefined, title: string, siteName: string): string {
  if (template && template.includes('%s')) return template.replace('%s', title);
  return title === siteName ? siteName : `${title} | ${siteName}`;
}
