import type { WebsiteMedia } from '@/website/media';
import api from '@/services/api';
import type {
  WebsiteBranding, WebsiteFormKind, WebsitePageKey, WebsiteSection, WebsiteSeoMetadata, WebsiteTemplateKey,
} from '@/website/types';

// Website admin API (#986, #989): one site per organization (org.website) or
// per entitled company (company.website). The two scopes share every route
// under their own prefix, and the server keeps each scope's records apart.

export type WebsiteScope =
  | { kind: 'organization'; organizationId: number }
  | { kind: 'company'; companyId: number };

export type WebsiteSiteStatus = 'draft' | 'published' | 'unpublished';
export type WebsiteReleaseStatus = 'building' | 'live' | 'failed' | 'rolled_back' | 'unpublished';
export type WebsiteDnsStatus = 'pending' | 'verified' | 'failed' | 'expired' | 'removed';
export type WebsiteSslStatus = 'pending' | 'active' | 'failed' | 'removed';
export type WebsiteSubmissionStatus = 'new' | 'in_progress' | 'resolved' | 'spam';

export interface NotificationSettings { alert_emails?: string[]; include_details_in_email?: boolean }
export interface WebsiteAdminSite {
  notification_settings?: NotificationSettings;
  id: number;
  organization_id: number;
  company_id: number | null;
  site_host_label: string;
  /** Once the site has been published its address can never change. */
  site_host_label_locked: boolean;
  default_host: string | null;
  template_key: WebsiteTemplateKey;
  status: WebsiteSiteStatus;
  branding: WebsiteBranding;
  seo_metadata: WebsiteSeoMetadata;
  published_release_id: number | null;
  first_published_at: string | null;
  created_at: string | null;
  updated_at: string | null;
}

export interface WebsiteAdminPage {
  id: number;
  page_key: WebsitePageKey;
  title: string;
  slug: string;
  seo_title: string | null;
  seo_description: string | null;
  sections: WebsiteSection[];
  position: number;
  visible: boolean;
  show_in_nav?: boolean;
  updated_at: string | null;
}

export interface WebsiteDnsRecord {
  type: string;
  name: string;
  /** Null for the routing record until the platform's website domain is configured. */
  value: string | null;
  apex_note?: string;
}

export interface WebsiteDomain {
  id: number;
  hostname: string;
  dns_status: WebsiteDnsStatus;
  ssl_status: WebsiteSslStatus;
  verification_token: string;
  claim_expires_at: string | null;
  verified_at: string | null;
  dangling_dns_warning_at: string | null;
  is_primary: boolean;
  ownership_proven: boolean;
  serving: boolean;
  verification: { txt_record: WebsiteDnsRecord; routing_record: WebsiteDnsRecord } | null;
  dangling_dns_warning: string | null;
  created_at: string | null;
  updated_at: string | null;
}

export interface WebsiteOverview {
  scope: WebsiteScope['kind'];
  organization_id: number;
  company_id: number | null;
  entitled: boolean;
  permitted: boolean;
  publishing_on: boolean;
  custom_domain_limit: number;
  /** The configured platform domain; null until hosting is set up. */
  sites_base_domain?: string | null;
  site: WebsiteAdminSite | null;
  pages: WebsiteAdminPage[];
  domains: WebsiteDomain[];
  releases_count: number;
}

export interface WebsiteRelease {
  id: number;
  version_number: number;
  status: WebsiteReleaseStatus;
  /** The release visitors see now. */
  current: boolean;
  rollback_eligible: boolean;
  content_sha256: string | null;
  file_count: number | null;
  published_by_id: number | null;
  published_at: string | null;
  deploy_id: string | null;
  deploy_url: string | null;
  notes: string | null;
  created_at: string | null;
}

export interface WebsiteReadinessCheck {
  key: string;
  label: string;
  status: 'passed' | 'failed';
}

export interface WebsiteDanglingDnsWarning {
  domain_id: number;
  hostname: string;
  since: string;
  message: string;
}

export interface WebsitePublishingStatus {
  publishing_on: boolean;
  publisher_configured: boolean;
  publisher_unavailable_reason: string | null;
  site_status: WebsiteSiteStatus | null;
  default_host: string | null;
  portal_redirect_url: string | null;
  live_release: WebsiteRelease | null;
  building_release: WebsiteRelease | null;
  readiness_checks: WebsiteReadinessCheck[];
  dangling_dns_warnings: WebsiteDanglingDnsWarning[];
}

export interface WebsiteDomainCheck {
  txt_record_found: boolean;
  cname_target: string | null;
  cname_ok: boolean;
  lookup_failed: boolean;
  ownership_proven: boolean;
}

export interface WebsiteSubmission {
  id: number;
  reference_uuid: string;
  form_kind: WebsiteFormKind;
  status: WebsiteSubmissionStatus;
  submitter_name: string | null;
  submitter_email: string | null;
  submitter_phone: string | null;
  payload: {
    business_name?: string;
    topic?: string;
    subject?: string;
    message?: string;
    entity_type?: string;
    tax_year?: string;
    preferred_contact?: string;
    source_path?: string;
    services?: string[];
    /** The fields whose SSN- or bank-number-like text was removed on arrival. */
    redacted_fields?: string[];
  };
  redacted_sensitive_patterns: boolean;
  source_hostname: string | null;
  submitted_at: string | null;
  purged_at: string | null;
}

export interface WebsiteSiteInput {
  notification_settings?: NotificationSettings;
  template_key?: WebsiteTemplateKey;
  site_host_label?: string;
  branding?: WebsiteBranding;
  seo_metadata?: WebsiteSeoMetadata;
}

export type WebsitePageInput = Partial<Pick<WebsiteAdminPage, 'title' | 'slug' | 'seo_title' | 'seo_description' | 'sections' | 'position' | 'visible' | 'show_in_nav'>>;

export function websiteScopePath(scope: WebsiteScope): string {
  return scope.kind === 'organization'
    ? `/admin/organizations/${scope.organizationId}/website`
    : `/admin/companies/${scope.companyId}/website`;
}

/** A stable key for drafts and storage: one per site scope. */
export function websiteScopeKey(scope: WebsiteScope): string {
  return scope.kind === 'organization' ? `org-${scope.organizationId}` : `company-${scope.companyId}`;
}

/**
 * The company routes check X-Company-Id against the path, and the
 * organization routes never read it, so a company request always names its
 * own company and an organization request sends none.
 */
function companyOption(scope: WebsiteScope): { companyId: number | null } {
  return { companyId: scope.kind === 'company' ? scope.companyId : null };
}

export const websiteAdminApi = {
  media: (scope: WebsiteScope) => api.get<{ media: WebsiteMedia[] }>(`${websiteScopePath(scope)}/media`, undefined, companyOption(scope)),
  content: (scope: WebsiteScope, id: number) => api.getBlobWithParams(`${websiteScopePath(scope)}/media/${id}/content`, undefined, companyOption(scope)),
  uploadMedia: (scope: WebsiteScope, data: FormData) => api.postForm(`${websiteScopePath(scope)}/media`, data, companyOption(scope)),
  updateMedia: (scope: WebsiteScope, id: number, data: Partial<WebsiteMedia>) => api.patch(`${websiteScopePath(scope)}/media/${id}`, data, companyOption(scope)),
  deleteMedia: (scope: WebsiteScope, id: number) => api.delete(`${websiteScopePath(scope)}/media/${id}`, companyOption(scope)),
  overview: (scope: WebsiteScope, signal?: AbortSignal) =>
    api.get<WebsiteOverview>(websiteScopePath(scope), undefined, { ...companyOption(scope), signal }),
  saveSite: (scope: WebsiteScope, site: WebsiteSiteInput) =>
    api.put<{ site: WebsiteAdminSite; pages: WebsiteAdminPage[] }>(websiteScopePath(scope), { site }, companyOption(scope)),
  deletePage: (scope: WebsiteScope, pageKey: WebsitePageKey) =>
    api.patch<void>(`${websiteScopePath(scope)}/pages/${encodeURIComponent(pageKey)}`, { delete_page: true }, companyOption(scope)),
  savePage: (scope: WebsiteScope, pageKey: WebsitePageKey, page: WebsitePageInput) =>
    api.put<{ page: WebsiteAdminPage }>(`${websiteScopePath(scope)}/pages/${pageKey}`, { page }, companyOption(scope)),
  publishing: (scope: WebsiteScope, signal?: AbortSignal) =>
    api.get<WebsitePublishingStatus>(`${websiteScopePath(scope)}/publishing`, undefined, { ...companyOption(scope), signal }),
  releases: (scope: WebsiteScope, signal?: AbortSignal) =>
    api.get<{ releases: WebsiteRelease[] }>(`${websiteScopePath(scope)}/releases`, undefined, { ...companyOption(scope), signal }),
  publish: (scope: WebsiteScope, notes?: string) =>
    api.post<{ release: WebsiteRelease }>(`${websiteScopePath(scope)}/publish`, notes ? { notes } : {}, companyOption(scope)),
  rollback: (scope: WebsiteScope, releaseId: number) =>
    api.post<{ site: WebsiteAdminSite; release: WebsiteRelease }>(`${websiteScopePath(scope)}/releases/${releaseId}/rollback`, {}, companyOption(scope)),
  domains: (scope: WebsiteScope, signal?: AbortSignal) =>
    api.get<{ custom_domain_limit: number; active_claims_count: number; domains: WebsiteDomain[] }>(
      `${websiteScopePath(scope)}/domains`, undefined, { ...companyOption(scope), signal }),
  addDomain: (scope: WebsiteScope, hostname: string) =>
    api.post<{ domain: WebsiteDomain }>(`${websiteScopePath(scope)}/domains`, { hostname }, companyOption(scope)),
  verifyDomain: (scope: WebsiteScope, domainId: number) =>
    api.post<{ domain: WebsiteDomain; check: WebsiteDomainCheck; message: string }>(
      `${websiteScopePath(scope)}/domains/${domainId}/verify`, {}, companyOption(scope)),
  removeDomain: (scope: WebsiteScope, domainId: number) =>
    api.delete<{ domain: WebsiteDomain; dangling_dns_warning: string | null }>(`${websiteScopePath(scope)}/domains/${domainId}`, companyOption(scope)),
  submissions: (scope: WebsiteScope, filters: { status?: WebsiteSubmissionStatus; form_kind?: WebsiteFormKind }, signal?: AbortSignal) =>
    api.get<{ submissions: WebsiteSubmission[] }>(`${websiteScopePath(scope)}/submissions`, filters, { ...companyOption(scope), signal }),
  updateSubmission: (scope: WebsiteScope, id: number, status: WebsiteSubmissionStatus) =>
    api.patch<{ submission: WebsiteSubmission }>(`${websiteScopePath(scope)}/submissions/${id}`, { status }, companyOption(scope)),
  purgeSubmission: (scope: WebsiteScope, id: number) =>
    api.post<{ submission: WebsiteSubmission }>(`${websiteScopePath(scope)}/submissions/${id}/purge`, {}, companyOption(scope)),
};
