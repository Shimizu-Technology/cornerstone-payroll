// Structured public Website data (#988), the same shape the Website admin
// API stores in tenant_sites and tenant_site_pages. Every field is plain
// text or a checked link: templates render it as React text, never as HTML.

export type WebsiteTemplateKey = 'accounting_tax_firm' | 'employer_business';
export const CORE_PAGE_KEYS: readonly string[] = ['home', 'about', 'services', 'resource', 'contact'];
/** Stable across edits to a custom page's public slug. */
export type WebsitePageKey = string;
export type WebsiteFormKind = 'contact' | 'interest' | 'business_tax_inquiry';

export interface WebsiteBranding {
  display_name?: string;
  tagline?: string;
  logo_url?: string;
  primary_color?: string;
  accent_color?: string;
  contact_email?: string;
  contact_phone?: string;
  address?: string;
  business_hours?: string;
}

export interface WebsiteSeoMetadata {
  title_template?: string;
  default_description?: string;
  og_image_url?: string;
  robots_index?: boolean;
}

export interface WebsiteListItem {
  title?: string;
  description?: string;
  price?: string;
  duration?: string;
  badge?: string;
  cta_label?: string;
  cta_url?: string;
  url?: string;
  label?: string;
  question?: string;
  answer?: string;
}

interface SectionBase {
  id?: string;
}

export type WebsiteSection = SectionBase & (
  | {
    type: 'hero';
    heading: string;
    eyebrow?: string;
    subheading?: string;
    cta_label?: string;
    cta_url?: string;
    secondary_cta_label?: string;
    secondary_cta_url?: string;
    image_url?: string;
    image_alt?: string;
  }
  | { type: 'rich_text'; body: string; heading?: string }
  | { type: 'feature_list'; items: WebsiteListItem[]; heading?: string; intro?: string }
  | { type: 'jobs_list'; heading?: string; intro?: string; items: Array<{
    title: string; summary: string; department?: string; location?: string; employment_type?: string; apply_label?: string; apply_url?: string;
  }> }
  | { type: 'service_cards'; items: WebsiteListItem[]; heading?: string; intro?: string }
  | { type: 'resource_links'; items: WebsiteListItem[]; heading?: string; intro?: string }
  | { type: 'faq_list'; items: WebsiteListItem[]; heading?: string }
  | { type: 'contact_details'; heading?: string; phone?: string; email?: string; address?: string; hours?: string; note?: string }
  | { type: 'cta_banner'; heading: string; body?: string; cta_label?: string; cta_url?: string }
  | { type: 'form_embed'; form_kind: WebsiteFormKind; heading?: string; intro?: string; submit_label?: string }
);

export interface WebsitePage {
  page_key: WebsitePageKey;
  title: string;
  slug: string;
  seo_title?: string | null;
  seo_description?: string | null;
  sections: WebsiteSection[];
  position: number;
  visible: boolean;
  show_in_nav?: boolean;
}

export interface WebsiteSiteData {
  site: {
    site_host_label: string;
    template_key: WebsiteTemplateKey;
    branding: WebsiteBranding;
    seo_metadata: WebsiteSeoMetadata;
  };
  pages: WebsitePage[];
}
