// Plain-language helpers for the Website admin screens (#992). The site's
// platform address is <site_host_label>.sites.<configured domain>; the domain
// only ever comes from the API, never from code here.

import { portalHostLabelProblem } from '@/lib/tax-portal-host';
import { ApiError } from '@/services/api';
import type {
  WebsiteAdminPage, WebsiteAdminSite, WebsiteDnsStatus, WebsiteRelease, WebsiteSslStatus, WebsiteSubmissionStatus,
} from '@/services/website-admin';
import { CORE_PAGE_KEYS } from '@/website/types';
import { contrastRatio, siteColors } from '@/website/site-data';
import type {
  WebsiteBranding, WebsiteFormKind, WebsitePageKey, WebsiteSeoMetadata, WebsiteSiteData, WebsiteTemplateKey,
} from '@/website/types';

export const WEBSITE_TABS = ['address', 'content', 'media', 'publish', 'domains', 'leads'] as const;
export type WebsiteTab = (typeof WEBSITE_TABS)[number];
export const WEBSITE_TAB_LABELS: Record<WebsiteTab, string> = {
  address: 'Address & publishing',
  media: 'Media library',
  content: 'Pages & look',
  publish: 'Publish & history',
  domains: 'Your own domain',
  leads: 'Leads & inquiries',
};

export function websiteTab(value: string | null): WebsiteTab {
  return WEBSITE_TABS.includes(value as WebsiteTab) ? value as WebsiteTab : 'address';
}

export const TEMPLATE_LABELS: Record<WebsiteTemplateKey, string> = {
  accounting_tax_firm: 'Accounting & tax firm',
  employer_business: 'Small business employer',
};

export const PRESETS = { ...TEMPLATE_LABELS, training_and_tours: 'Training & tours (image-led)' };

export function analyticsProblem({ analytics_provider: provider, analytics_id: id }: WebsiteSeoMetadata) {
  if (!provider?.trim() && !id?.trim()) return;
  switch (provider) {
    case 'plausible':
      if (!/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(id ?? '')) return 'Enter a lowercase domain such as example.com.';
      break;
    case 'ga4':
      if (!/^G-[A-Z0-9]{6,14}$/.test(id ?? '')) return 'Enter G- followed by 6 to 14 uppercase letters or digits.';
      break;
    case 'cloudflare_web_analytics':
      if (!/^[0-9a-f]{32}$/.test(id ?? '')) return 'Enter the 32-character token using digits and lowercase a–f.';
      break;
    default: return 'Choose an analytics provider.';
  }
}

export const MAX_PAGES_PER_SITE = 12;
// Mirror WebsitePageSchema::RESERVED and the migration. The core Resources page also owns /resources.
const reserved = new Set('api admin app payroll tax clock kiosk supervisor employee assets static public auth login logout index 404 sitemap robots portal intake sign-in sign-out signup dashboard webhooks preview resources'.split(' '));

export function slugProblem(slug: string, pages: WebsiteEditorPage[], key: string): string | undefined {
  if (slug.length < 2 || slug.length > 60 || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(slug)) return 'Use 2–60 lowercase letters or numbers, separated by single hyphens.';
  if (reserved.has(slug) || PAGE_KEYS.includes(slug)) return 'This address is reserved.';
  if (pages.some((item) => item.page_key !== key && item.slug === slug)) return 'Another page already uses this address.';
}

export const PAGE_KEYS = CORE_PAGE_KEYS;
export const PAGE_LABELS: Record<WebsitePageKey, string> = {
  home: 'Home',
  about: 'About',
  services: 'Services',
  resource: 'Resources & forms',
  contact: 'Contact',
};

export const FORM_KIND_LABELS: Record<WebsiteFormKind, string> = {
  contact: 'Contact',
  interest: 'Interest',
  business_tax_inquiry: 'Business tax inquiry',
};

export const SUBMISSION_STATUS_LABELS: Record<WebsiteSubmissionStatus, string> = {
  new: 'New',
  in_progress: 'In progress',
  resolved: 'Resolved',
  spam: 'Spam',
};

/** Field names a visitor typed into, as staff see them. */
export const SUBMISSION_FIELD_LABELS: Record<string, string> = {
  name: 'Name',
  email: 'Email',
  phone: 'Phone',
  business_name: 'Business name',
  subject: 'Subject',
  message: 'Message',
  entity_type: 'Business type',
  tax_year: 'Tax year',
  preferred_contact: 'Preferred contact',
  source_path: 'Page address',
  services: 'Services',
};

/** A form's choice value (sole_proprietor) as words (Sole proprietor); free text passes through unchanged. */
export function choiceLabel(value: string): string {
  if (!/^[a-z0-9]+(?:_[a-z0-9]+)+$/.test(value) && !/^[a-z]+$/.test(value)) return value;
  const words = value.replace(/_/g, ' ');
  return words.charAt(0).toUpperCase() + words.slice(1);
}

export function submissionFieldLabel(field: string): string {
  return SUBMISSION_FIELD_LABELS[field] ?? field.replace(/_/g, ' ');
}

export function siteHostLabelProblem(label: string): string | null {
  return portalHostLabelProblem(label);
}

/** The site's platform address for a label, or null without a valid label and configured domain. */
export function siteHostFor(label: string, baseDomain: string | null | undefined): string | null {
  return baseDomain && !siteHostLabelProblem(label) ? `${label}.sites.${baseDomain}` : null;
}

/** The configured domain: from the API, or read back from a saved site's address. */
export function sitesBaseDomain(overviewDomain: string | null | undefined, site: Pick<WebsiteAdminSite, 'default_host' | 'site_host_label'> | null): string | null {
  if (overviewDomain) return overviewDomain;
  const prefix = site ? `${site.site_host_label}.sites.` : '';
  return site?.default_host?.startsWith(prefix) ? site.default_host.slice(prefix.length) : null;
}

export interface ReleaseDisplay {
  label: string;
  variant: 'success' | 'warning' | 'danger' | 'info' | 'default';
}

/** A release's state in plain words; a live release a newer one replaced shows as replaced. */
export function releaseDisplay(release: WebsiteRelease): ReleaseDisplay {
  switch (release.status) {
    case 'building': return { label: 'Publishing…', variant: 'info' };
    case 'failed': return { label: 'Failed', variant: 'danger' };
    case 'unpublished': return { label: 'Taken offline', variant: 'warning' };
    case 'rolled_back': return { label: 'Replaced', variant: 'default' };
    case 'live': return release.current ? { label: 'Live now', variant: 'success' } : { label: 'Replaced', variant: 'default' };
    default: return { label: release.status, variant: 'default' };
  }
}

export const DNS_STATUS_LABELS: Record<WebsiteDnsStatus, ReleaseDisplay> = {
  pending: { label: 'Waiting for DNS', variant: 'warning' },
  verified: { label: 'DNS confirmed', variant: 'success' },
  failed: { label: 'DNS not found', variant: 'danger' },
  expired: { label: 'Expired', variant: 'default' },
  removed: { label: 'Removed', variant: 'default' },
};

export const SSL_STATUS_LABELS: Record<WebsiteSslStatus, ReleaseDisplay> = {
  pending: { label: 'Secure connection pending', variant: 'warning' },
  active: { label: 'Secure (HTTPS)', variant: 'success' },
  failed: { label: 'Secure connection failed', variant: 'danger' },
  removed: { label: 'No secure connection', variant: 'default' },
};

/** A short, readable fingerprint of a release's files, so two releases can be told apart. */
export function shortHash(sha: string | null): string | null {
  return sha ? sha.slice(0, 12) : null;
}

const HEX_COLOR = /^#[0-9a-f]{6}$/i;
export function isHexColor(value: string | undefined): value is string {
  return Boolean(value && HEX_COLOR.test(value));
}

/** Server validation messages with array positions turned into words. */
function friendlyValidation(message: string): string {
  return message
    .replace(/^Sections\s+/i, '')
    .replace(/sections\[(\d+)\]\.items\[(\d+)\]\./g, (_match, section: string, item: string) => `Section ${Number(section) + 1}, entry ${Number(item) + 1}: `)
    .replace(/sections\[(\d+)\]\./g, (_match, section: string) => `Section ${Number(section) + 1}: `)
    .replace(/sections\[(\d+)\]/g, (_match, section: string) => `Section ${Number(section) + 1}`)
    .replace(/_/g, ' ');
}

/** A failed request in plain words, ending with what happened to the change. */
export function websiteErrorMessage(error: unknown, fallback: string): string {
  if (!(error instanceof ApiError)) return fallback;
  const data = error.data && typeof error.data === 'object' ? error.data as { errors?: unknown; code?: unknown } : {};
  if (data.code === 'website_view_as_prohibited') return 'Support views can’t change the website. Nothing was changed.';
  if (data.code === 'module_not_entitled') return 'Website isn’t part of this plan. Nothing was changed.';
  if (Array.isArray(data.errors) && data.errors.length > 0) {
    return `${data.errors.map((item) => friendlyValidation(String(item))).join(' ')} Nothing was saved.`;
  }
  const message = error.message || fallback;
  return /Nothing (was|changed)/i.test(message) ? message : `${message.replace(/\.?$/, '.')} Nothing was changed.`;
}

export function websiteErrorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return undefined;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

// ---- Unsaved editor drafts (UX-05) ----------------------------------------

export const WEBSITE_DRAFT_PREFIX = 'website-draft:';

export interface WebsiteEditorPage {
  page_key: WebsitePageKey;
  title: string;
  slug: string;
  seo_title: string;
  seo_description: string;
  sections: WebsiteAdminPage['sections'];
  position: number;
  visible: boolean;
  show_in_nav?: boolean;
}

export interface WebsiteEditorState {
  template_key: WebsiteTemplateKey;
  notification_settings?: import('@/services/website-admin').NotificationSettings;
  branding: WebsiteBranding;
  seo_metadata: WebsiteSeoMetadata;
  pages: WebsiteEditorPage[];
}

export interface WebsiteDraft {
  /** The saved site and pages this draft started from (websiteDraftStamp), so a stale draft is noticed. */
  base_stamp: string;
  state: WebsiteEditorState;
}

/** When the site and each of its pages were last saved: any save by anyone changes it. */
export function websiteDraftStamp(site: Pick<WebsiteAdminSite, 'updated_at'>, pages: Pick<WebsiteAdminPage, 'page_key' | 'updated_at'>[]): string {
  return JSON.stringify([site.updated_at, ...[...pages].sort((a, b) => a.page_key.localeCompare(b.page_key)).map((page) => [page.page_key, page.updated_at])]);
}

/** A stored draft only when it has the shape the editor needs; anything else is ignored. */
export function usableDraft(value: unknown): WebsiteDraft | null {
  if (!value || typeof value !== 'object') return null;
  const draft = value as Partial<WebsiteDraft>;
  const state = draft.state as Partial<WebsiteEditorState> | undefined;
  if (typeof draft.base_stamp !== 'string' || !state || typeof state !== 'object') return null;
  if (!Array.isArray(state.pages) || !(typeof state.template_key === 'string' && state.template_key in TEMPLATE_LABELS)) return null;
  if (!state.branding || typeof state.branding !== 'object' || !state.seo_metadata || typeof state.seo_metadata !== 'object') return null;
  const pagesOk = state.pages.every((page) => page && typeof page === 'object' && typeof page.page_key === 'string' && /^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(page.page_key) && typeof page.slug === 'string' && typeof page.title === 'string' && Array.isArray(page.sections));
  return pagesOk ? draft as WebsiteDraft : null;
}

export function websiteDraftKey(scopeKey: string): string {
  return `${WEBSITE_DRAFT_PREFIX}${scopeKey}`;
}

export function editorStateFrom(site: WebsiteAdminSite, pages: WebsiteAdminPage[]): WebsiteEditorState {
  return {
    template_key: site.template_key,
    notification_settings: site.notification_settings,
    branding: { ...site.branding },
    seo_metadata: { ...site.seo_metadata },
    pages: [...pages].sort((a, b) => a.position - b.position).map((page) => ({
      page_key: page.page_key,
      title: page.title,
      slug: page.slug,
      seo_title: page.seo_title ?? '',
      seo_description: page.seo_description ?? '',
      sections: page.sections,
      position: page.position,
      visible: page.visible,
      show_in_nav: page.show_in_nav ?? true,
    })),
  };
}

/** Optional text left empty is left out, so the server stores nothing for it. */
export function compact<T extends object>(value: T): T {
  return Object.fromEntries(Object.entries(value).filter(([, entry]) => entry !== '' && entry !== undefined && entry !== null)) as T;
}

export function previewData(siteHostLabel: string, state: WebsiteEditorState): WebsiteSiteData {
  return {
    site: { site_host_label: siteHostLabel, template_key: state.template_key, branding: compact(state.branding), seo_metadata: compact(state.seo_metadata) },
    pages: state.pages.map((page) => ({ ...page, seo_title: page.seo_title || null, seo_description: page.seo_description || null })),
  };
}

export function sameJson(a: unknown, b: unknown): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

/** Each template's own colors (PublicWebsite's defaults), shown as the color fields' examples. */
export const TEMPLATE_COLOR_DEFAULTS: Record<WebsiteTemplateKey, { primary: string; accent: string }> = {
  accounting_tax_firm: { primary: '#1d3a5f', accent: '#a16207' },
  employer_business: { primary: '#7c2d12', accent: '#0f766e' },
};

/** How readable the brand color is on buttons, and what the site does about it. */
export function primaryColorFeedback(color: string, template: WebsiteTemplateKey): { tone: 'ok' | 'warn'; text: string } {
  if (!isHexColor(color)) return { tone: 'warn', text: `Enter a color like ${TEMPLATE_COLOR_DEFAULTS[template].primary}. Until then the template’s own color is used.` };
  const colors = siteColors(color, undefined, TEMPLATE_COLOR_DEFAULTS[template]);
  const white = contrastRatio(color, '#ffffff');
  if (colors.primary !== color.toLowerCase()) {
    return { tone: 'warn', text: `Text can’t be read clearly on this color (${white.toFixed(1)}:1), so the site uses the template’s color instead. Choose a darker or lighter color.` };
  }
  if (colors.onPrimary === '#ffffff') return { tone: 'ok', text: `Easy to read: white text on this color is ${white.toFixed(1)}:1 (4.5:1 needed).` };
  return { tone: 'ok', text: `Easy to read with dark text (${contrastRatio(color, '#111827').toFixed(1)}:1). Buttons use dark text on this color.` };
}
