import type { WebsiteBranding, WebsitePage, WebsiteSiteData, WebsiteTemplateKey } from './types';

export const SCHEMA_TYPES = {
  LocalBusiness: 'Local business', Organization: 'Organization', EducationalOrganization: 'Educational organization',
  SportsActivityLocation: 'Sports activity location', TouristAttraction: 'Tourist attraction', AccountingService: 'Accounting service',
};

const PALETTES = {
  accounting_tax_firm: { primary: '#1d3a5f', accent: '#a16207' },
  employer_business: { primary: '#7c2d12', accent: '#0f766e' },
  training_and_tours: { primary: '#0f2942', accent: '#c2410c' },
};

export function isTrainingLayout(template: WebsiteTemplateKey, layout?: WebsiteBranding['layout_style']) {
  return template === 'employer_business' && layout === 'training_and_tours';
}

export function websitePalette(template: WebsiteTemplateKey, layout?: WebsiteBranding['layout_style']) {
  return isTrainingLayout(template, layout) ? PALETTES.training_and_tours : PALETTES[template];
}

export const TEMPLATE_KEYS: readonly WebsiteTemplateKey[] = ['accounting_tax_firm', 'employer_business'];
export const BUSINESS_INQUIRY_PATH = 'intake/business';
/** Public Personal Tax Intake (#991): /intake and /intake/personal both open it. */
export const PERSONAL_INTAKE_PATHS = ['intake', 'intake/personal'];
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
      canonical_origin: data.canonical_origin,
      site: { ...data.site, branding: data.site.branding ?? {}, seo_metadata: data.site.seo_metadata ?? {} },
      pages: data.pages,
      media: data.media?.filter((item) => item.src && /^\/assets\/media\/[a-z0-9]+\.(webp|png|jpe?g|mp4|webm)$/.test(item.src)),
    };
  } catch {
    return null;
  }
}

export function navigationPages(data: WebsiteSiteData): WebsitePage[] {
  return visiblePages(data).filter((page) => page.show_in_nav !== false);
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
 * A relative /path resolved inside the site root. Dot segments (also when
 * percent-encoded, like %2e%2e) are applied, and a path that would climb above
 * the root, or hides a slash or backslash in a segment, is refused, so an
 * authored link can never leave the site for the signed-in app.
 */
function containedPath(relative: string, basePath: string): string | null {
  const suffixAt = relative.search(/[?#]/);
  const path = suffixAt === -1 ? relative : relative.slice(0, suffixAt);
  const suffix = suffixAt === -1 ? '' : relative.slice(suffixAt);
  const segments: string[] = [];
  for (const raw of path.split('/').slice(1)) {
    let segment: string;
    try {
      segment = decodeURIComponent(raw);
    } catch {
      return null;
    }
    if (segment.includes('/') || segment.includes('\\')) return null;
    if (segment === '' || segment === '.') continue;
    if (segment === '..') {
      if (segments.length === 0) return null;
      segments.pop();
      continue;
    }
    segments.push(raw);
  }
  const joined = segments.length > 0 ? `${basePath}/${segments.join('/')}` : basePath || '/';
  return `${joined}${suffix}`;
}

/**
 * A section link the template can follow: a relative /path kept inside the
 * site or an https:// URL. Anything else (javascript:, data:, protocol-relative) is dropped.
 */
export function safeLink(url: string | undefined, basePath: string): SafeLink | null {
  if (!url) return null;
  const trimmed = url.trim();
  if (RELATIVE_URL.test(trimmed)) {
    const to = containedPath(trimmed, basePath);
    return to ? { kind: 'internal', to } : null;
  }
  const href = safeHttpsUrl(trimmed);
  return href ? { kind: 'external', href } : null;
}

/** An https:// URL with a host and no credentials, or null. */
export function safeHttpsUrl(url: string | undefined): string | null {
  if (!url) return null;
  try {
    const parsed = new URL(url.trim());
    if (parsed.protocol !== 'https:' || !parsed.hostname || parsed.username || parsed.password) return null;
    return parsed.toString();
  } catch {
    return null;
  }
}

const EMAIL_ADDRESS = /^[^@\s<>?&#:/\\]{1,64}@[a-z0-9.-]{1,255}\.[a-z]{2,63}$/i;

/** Only job applications can open a single mailbox, without headers or escapes. */
export function safeApplicationLink(url: string | undefined, basePath: string): SafeLink | { kind: 'email'; href: string } | null {
  if (!url || url.length > 500 || /[\s\p{Cc}]/u.test(url)) return null;
  if (url.startsWith('mailto:')) {
    const address = url.slice(7);
    if (!EMAIL_ADDRESS.test(address) || !/^[a-z0-9_+'-]+(?:\.[a-z0-9_+'-]+)*@[a-z0-9-]+(?:\.[a-z0-9-]+)+$/i.test(address) || /[@.]-|-\./.test(address)) return null;
    return { kind: 'email', href: url };
  }
  if (!url.startsWith('/') && !/^https:\/\//i.test(url)) return null;
  try {
    for (const part of url.split(/[?#]/, 1)[0].split('/')) {
      const segment = decodeURIComponent(part);
      if (segment === '..' || /[/\\\p{Cc}]/u.test(segment)) return null;
    }
  } catch {
    return null;
  }
  return safeLink(url, basePath);
}

/** mailto: for a plain email address, or null (render the text without a link). */
export function safeEmailHref(email: string | undefined): string | null {
  const trimmed = email?.trim() ?? '';
  return EMAIL_ADDRESS.test(trimmed) ? `mailto:${trimmed}` : null;
}

/** tel: for a phone number with 7 to 15 digits, or null. */
export function safePhoneHref(phone: string | undefined): string | null {
  const trimmed = phone?.trim() ?? '';
  if (!/^\+?[0-9 ().-]+$/.test(trimmed)) return null;
  const dial = trimmed.replace(/[^0-9+]/g, '');
  return /^\+?\d{7,15}$/.test(dial) ? `tel:${dial}` : null;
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

/** Whether the site gives a phone number or email a visitor could use when a form can't be sent. */
export function hasDirectContact(branding: { contact_phone?: string; contact_email?: string }): boolean {
  return Boolean(branding.contact_phone?.trim() || branding.contact_email?.trim());
}

/** A name that starts a sentence: "the tax office" becomes "The tax office"; a firm's own name is unchanged. */
export function sentenceStart(name: string): string {
  return name ? name.charAt(0).toUpperCase() + name.slice(1) : name;
}

export function formatTitle(template: string | undefined, title: string, siteName: string): string {
  if (template && template.includes('%s')) return template.replace('%s', title);
  return title === siteName ? siteName : `${title} | ${siteName}`;
}
